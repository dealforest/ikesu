package server

import (
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/teststate"
)

// recordingPane runs a program that writes what it reads to a file, with the
// given terminal modes set. The shell shows the command first, so its text must
// not contain the marker.
func recordingPane(t *testing.T, dir, pane, modes string) func() string {
	t.Helper()
	file := filepath.Join(teststate.TempDir(t), "typed")
	apiOK(t, dir, api.MethodPaneSendInput, api.PaneSendInputParams{PaneID: pane, Text: "stty raw -echo; printf '" + modes + "REC%s' READY; cat > '" + file + "'\r"}, nil)
	waitRead(t, dir, pane, "RECREADY")
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(5 * time.Millisecond) {
		if _, err := os.Stat(file); err == nil {
			break
		} else if time.Now().After(deadline) {
			t.Fatal(err)
		}
	}
	return func() string {
		data, err := os.ReadFile(file)
		if err != nil {
			t.Fatal(err)
		}
		return string(data)
	}
}

func waitTyped(t *testing.T, typed func() string, want string) {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); typed() != want; time.Sleep(5 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("pane got %q, want %q", typed(), want)
		}
	}
}

func holdDisplay(t *testing.T, dir string) (*testConn, func(string, int)) {
	t.Helper()
	c := dialClient(t, dir)
	t.Cleanup(func() { c.conn.Close() })
	c.send(t, clientMsg{Type: "hello", Cols: 80, Rows: 24})
	c.readUntil(t, 5*time.Second, func(m clientMsg) bool { return m.Type == "output" })
	return c, func(text string, pane int) {
		t.Helper()
		c.send(t, clientMsg{Type: "input", Data: encode64([]byte(text)), TargetPane: pane})
	}
}

func failingHandoff(t *testing.T, dir string) <-chan bool {
	t.Helper()
	missing := filepath.Join(t.TempDir(), "missing")
	failed := make(chan bool, 1)
	go func() {
		failed <- apiReq(t, dir, api.MethodServerLiveHandoff, api.ServerLiveHandoffParams{ImportExe: &missing}).Err != nil
	}()
	return failed
}

// The keys before the answer are in the pane before the handoff, also those
// waiting for a focus frame. A failed handoff lets the display go on.
func TestFailedHandoffResumesDisplayInput(t *testing.T) {
	teststate.Lock(t)
	useTestShellPrompt(t)
	dir, done := startTestServer(t)
	defer stopServer(t, dir, done)
	pane := firstPaneID(t, dir)
	waitRead(t, dir, pane, "ikesu-test-ready")
	typed := recordingPane(t, dir, pane, "")
	c, key := holdDisplay(t, dir)
	failed := failingHandoff(t, dir)
	c.readUntil(t, 5*time.Second, func(m clientMsg) bool { return m.Type == "input_hold" })
	key("\x1b[I", 0) // no frame is acknowledged: the next key waits
	key("a", 0)
	c.send(t, clientMsg{Type: endpoint.InputHeldMessage})
	got := c.readUntil(t, 5*time.Second, func(m clientMsg) bool { return m.Type == "input_resume" })
	if !got[len(got)-1].InputHeld {
		t.Fatal("the answer came in time but the display is told otherwise")
	}
	if !<-failed {
		t.Fatal("the handoff to a missing program succeeded")
	}
	key("b", 1)
	key("c", 0)
	waitTyped(t, typed, "abc")
}

// A display that does not answer is not waited for, and its late answer does
// not count for the next handoff.
func TestHandoffDoesNotWaitForASilentDisplay(t *testing.T) {
	teststate.Lock(t)
	dir, done := startTestServer(t)
	defer stopServer(t, dir, done)
	c, _ := holdDisplay(t, dir)
	resume := func(m clientMsg) bool { return m.Type == "input_resume" }
	hold := func(m clientMsg) bool { return m.Type == "input_hold" }
	start, failed := time.Now(), failingHandoff(t, dir)
	got := c.readUntil(t, 5*time.Second, resume)
	if took := time.Since(start); got[len(got)-1].InputHeld || took < 900*time.Millisecond || took > 3*time.Second {
		t.Fatalf("resumed after %v: %+v", took, got[len(got)-1])
	}
	<-failed
	failed = failingHandoff(t, dir)
	c.readUntil(t, 5*time.Second, hold)
	c.send(t, clientMsg{Type: endpoint.InputHeldMessage}) // the answer to the first one
	got = c.readUntil(t, 5*time.Second, resume)
	if got[len(got)-1].InputHeld {
		t.Fatal("an old answer counted")
	}
	<-failed
	failed = failingHandoff(t, dir)
	c.readUntil(t, 5*time.Second, hold)
	c.send(t, clientMsg{Type: endpoint.InputHeldMessage})
	c.send(t, clientMsg{Type: endpoint.InputHeldMessage})
	got = c.readUntil(t, 5*time.Second, resume)
	if !got[len(got)-1].InputHeld {
		t.Fatal("the answer in time does not count")
	}
	<-failed
}

// A display that cannot stop typing is told that keys may be missing.
func TestOlderDisplayIsToldAboutTheReplacement(t *testing.T) {
	teststate.Lock(t)
	dir, done := startTestServer(t)
	defer func() { <-done }()
	c := dialClient(t, dir)
	defer c.conn.Close()
	peer := endpoint.Current()
	peer.Methods = slices.DeleteFunc(peer.Methods, func(method string) bool { return method == endpoint.InputHeldMessage })
	c.send(t, clientMsg{Type: "hello", Cols: 80, Rows: 24, Peer: peer})
	c.readUntil(t, 5*time.Second, func(m clientMsg) bool { return m.Type == "output" })
	// Read on meanwhile, like a real display: the socket holds less than a frame.
	read := make(chan []clientMsg, 1)
	go func() {
		got, err := c.readUntilResult(15*time.Second, func(m clientMsg) bool { return m.Type == "restart" })
		if err != nil {
			t.Error(err)
		}
		read <- got
	}()
	apiOK(t, dir, api.MethodServerLiveHandoff, api.ServerLiveHandoffParams{}, nil)
	defer func() {
		apiOK(t, dir, api.MethodServerStop, api.EmptyParams{}, nil)
		waitAPISocketGone(t, dir)
	}()
	told := false
	for _, m := range <-read {
		told = told || m.Type == "error" && m.Reason == endpoint.HeldInputLost
		if m.Type == "input_hold" {
			t.Fatal("an older display is asked to stop typing")
		}
	}
	if !told {
		t.Fatal("the display is not told")
	}
}

// A display that has just connected has no viewer yet.
func TestReplacementClosesAConnectionWithoutAViewer(t *testing.T) {
	ours, theirs := net.Pipe()
	defer theirs.Close()
	c := &clientConn{conn: ours}
	s := &Server{clients: map[*clientConn]bool{c: true}}
	s.closeClientsAsync("restart")
	for in := json.NewDecoder(theirs); ; {
		var message clientMsg
		if err := in.Decode(&message); err != nil {
			t.Fatal(err)
		}
		if message.Type == "restart" {
			return
		}
	}
}

// A held key is a normal key to its pane: cursor key mode and bracketed paste
// apply. With another pane focused neither pane gets it, nor any later one.
func TestHeldInputReachesItsPaneOrNothing(t *testing.T) {
	teststate.Lock(t)
	useTestShellPrompt(t)
	dir, done := startTestServer(t)
	defer stopServer(t, dir, done)
	pane := firstPaneID(t, dir)
	waitRead(t, dir, pane, "ikesu-test-ready")
	first := recordingPane(t, dir, pane, "\\033[?1h\\033[?2004h")
	c, key := holdDisplay(t, dir)
	key("\x1b[A", 1)
	key("\x1b[200~x\ry\x1b[201~", 1)
	key("\x1b", 1)
	key("z", 1)
	want := "\x1bOA\x1b[200~x\ry\x1b[201~\x1bz"
	waitTyped(t, first, want)

	var split api.PaneInfoResult
	apiOK(t, dir, api.MethodPaneSplit, api.PaneSplitParams{TargetPaneID: &pane, Direction: "right", Focus: true}, &split)
	waitRead(t, dir, split.Pane.PaneID, "ikesu-test-ready")
	second := recordingPane(t, dir, split.Pane.PaneID, "")
	key("s", 0)
	waitTyped(t, second, "s")
	key("n", 1)
	key("o", 2)
	got := c.readUntil(t, 5*time.Second, func(m clientMsg) bool { return m.Type == "error" })
	if got[len(got)-1].Reason != endpoint.HeldInputLost || strings.Contains(got[len(got)-1].Reason, "n") {
		t.Fatalf("notice %q", got[len(got)-1].Reason)
	}
	key("t", 0)
	waitTyped(t, second, "st")
	if first() != want {
		t.Fatalf("the first pane got %q", first())
	}
}
