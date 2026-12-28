package server

import (
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/teststate"
)

// handoffImportFaultEnv selects a fault for the test binary when it runs as
// the importer ("<kind>:<directory>").
const handoffImportFaultEnv = "IKESU_TEST_HANDOFF_IMPORT_FAULT"

// rollbackMarker is produced by the pane's shell; the typed command line
// itself does not contain it.
const rollbackMarker = "ROLLBACK-KEEPS"

func installHandoffImportFault(spec string) {
	kind, dir, _ := strings.Cut(spec, ":")
	switch kind {
	case "running-fails":
		// The importer misses its own deadline when sending "running"
		// (docs/formal/live-handoff, ChildSendRunning with childExpired).
		// Before that it gives its PTY pumps the chance to read the output
		// the retiring server provoked after "commit".
		handoffTestBeforeRunning = func(s *Server, in *handoffImport) {
			deadline := time.Now().Add(1500 * time.Millisecond)
			for time.Now().Before(deadline) {
				if p := s.sup.Get(in.State.Panes[0].ID); p != nil && strings.Contains(strings.Join(p.ScreenLines(), "\n"), rollbackMarker) {
					break
				}
				time.Sleep(10 * time.Millisecond)
			}
			_ = in.Control.SetWriteDeadline(time.Now().Add(-time.Second))
		}
		handoffTestServing = func() {
			_ = os.WriteFile(filepath.Join(dir, "importer-served"), nil, 0600)
		}
	case "compact-version":
		if ver, err := strconv.Atoi(dir); err == nil {
			handoffTestCompactHistoryVersion = func() int { return ver }
		}
	case "corrupt-compact":
		handoffTestServing = func() {
			_ = os.WriteFile(filepath.Join(dir, "importer-served"), nil, 0600)
		}
	}
}

// LiveHandoff fixed.cfg (AtMostOneAcceptor, RollbackKeepsOutput): when the
// importer cannot send "running", the retiring server rolls back. The
// importer must never accept connections, and pane output produced after
// "commit" must reach the retiring server's screen.
func TestLiveHandoffImporterRunningFailureRollsBack(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	teststate.Lock(t)
	useTestShellPrompt(t)
	faultDir := teststate.TempDir(t)
	teststate.Setenv(t, handoffImportFaultEnv, "running-fails:"+faultDir)
	dir, done := startTestServer(t)
	defer stopServer(t, dir, done)
	pane := firstPaneID(t, dir)
	waitRead(t, dir, pane, "ikesu-test-ready")
	var original api.PongResult
	apiOK(t, dir, api.MethodPing, api.EmptyParams{}, &original)

	handoffTestAfterCommit = func(ptys []*os.File) {
		_, _ = ptys[0].Write([]byte("printf 'ROLLBACK-%s\\n' KEEPS\n"))
	}
	defer func() { handoffTestAfterCommit = nil }()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	resp := apiReq(t, dir, api.MethodServerLiveHandoff, api.ServerLiveHandoffParams{ImportExe: &exe})
	if resp.Err == nil {
		t.Fatal("live handoff succeeded although the importer could not send running")
	}
	var after api.PongResult
	apiOK(t, dir, api.MethodPing, api.EmptyParams{}, &after)
	if after.Generation != original.Generation {
		t.Fatalf("API served by another process after rollback: %+v, want %+v", after, original)
	}
	if _, err := os.Stat(filepath.Join(faultDir, "importer-served")); err == nil {
		t.Fatal("importer started accepting connections after it failed to send running")
	} else if !os.IsNotExist(err) {
		t.Fatal(err)
	}
	waitRead(t, dir, pane, rollbackMarker)
	if times := readHandoffTimes(t, dir, 1); times[0].Error == "" || times[0].Panes != 1 {
		t.Errorf("times of the failed handoff: %+v", times)
	}
}

// LiveHandoff fixed.cfg (PendingInputsHandedOver): "running" arrives just
// before the transfer deadline. Input the retiring server accepted but has
// not written must still reach the importer, which writes it first.
func TestLiveHandoffPendingInputsSurviveExpiredDeadline(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	teststate.Lock(t)
	useTestShellPrompt(t)
	dir, done := startTestServer(t)
	transferred := false
	defer func() {
		if transferred {
			apiOK(t, dir, api.MethodServerStop, api.EmptyParams{}, nil)
			waitAPISocketGone(t, dir)
		} else {
			stopServer(t, dir, done)
		}
	}()
	pane := firstPaneID(t, dir)
	waitRead(t, dir, pane, "ikesu-test-ready")
	accepted := make(chan error, 1)
	handoffTestAfterRunning = func(s *Server, control net.Conn) {
		p := s.sup.Get(1)
		if p == nil {
			accepted <- fmt.Errorf("pane 1 missing")
		} else {
			// The writer is paused for the handoff, so this stays pending.
			_, err := p.WriteToPTY([]byte("printf 'PENDING-%s\\n' INPUT\n"))
			accepted <- err
		}
		_ = control.SetDeadline(time.Now().Add(-time.Second))
	}
	defer func() { handoffTestAfterRunning = nil }()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	resp := apiReq(t, dir, api.MethodServerLiveHandoff, api.ServerLiveHandoffParams{ImportExe: &exe})
	if resp.Err != nil {
		t.Fatalf("live handoff: %+v", resp.Err)
	}
	transferred = true
	if err := <-accepted; err != nil {
		t.Fatal(err)
	}
	waitServerExit(t, done)
	times := readHandoffTimes(t, dir, 1)
	if times[0].Error != "" || times[0].Panes != 1 || times[0].TerminalBytes == 0 {
		t.Fatalf("times of the handoff: %+v", times)
	}
	var stages []string
	var sum int64
	for _, stage := range times[0].Stages {
		stages, sum = append(stages, stage.Name), sum+stage.MS
	}
	if want := []string{"finish saves", "pause panes", "start new server", "pack panes", "send state", "restore panes in new server", "run new server"}; !slices.Equal(stages, want) {
		t.Errorf("stages %q, want %q", stages, want)
	}
	if sum > times[0].TotalMS {
		t.Errorf("the stages took %dms of %dms", sum, times[0].TotalMS)
	}
	var pong api.PongResult
	apiOK(t, dir, api.MethodPing, api.EmptyParams{}, &pong)
	if pong.Version != "test-importer" {
		t.Fatalf("expected the importer to own the API, got %+v", pong)
	}
	waitRead(t, dir, pane, "PENDING-INPUT")
}

// When the final message cannot be sent, the importer never got its go:
// the retiring server kills it, keeps serving, and writes the pending input.
func TestLiveHandoffFinalSendFailureKeepsInput(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	teststate.Lock(t)
	useTestShellPrompt(t)
	dir, done := startTestServer(t)
	defer stopServer(t, dir, done)
	pane := firstPaneID(t, dir)
	waitRead(t, dir, pane, "ikesu-test-ready")
	var original api.PongResult
	apiOK(t, dir, api.MethodPing, api.EmptyParams{}, &original)
	accepted := make(chan error, 1)
	handoffTestAfterRunning = func(s *Server, control net.Conn) {
		p := s.sup.Get(1)
		if p == nil {
			accepted <- fmt.Errorf("pane 1 missing")
			return
		}
		_, err := p.WriteToPTY([]byte("printf 'KEPT-%s\\n' INPUT\n"))
		accepted <- err
	}
	handoffTestBeforeFinal = func(control net.Conn) {
		_ = control.SetWriteDeadline(time.Now().Add(-time.Second))
	}
	defer func() { handoffTestAfterRunning, handoffTestBeforeFinal = nil, nil }()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	resp := apiReq(t, dir, api.MethodServerLiveHandoff, api.ServerLiveHandoffParams{ImportExe: &exe})
	if resp.Err == nil {
		t.Fatal("live handoff succeeded although the final message was not sent")
	}
	if err := <-accepted; err != nil {
		t.Fatal(err)
	}
	var after api.PongResult
	apiOK(t, dir, api.MethodPing, api.EmptyParams{}, &after)
	if after.Generation != original.Generation {
		t.Fatalf("API served by another process after rollback: %+v, want %+v", after, original)
	}
	waitRead(t, dir, pane, "KEPT-INPUT")
}

// LiveHandoff fixed.cfg (OkReplyDelivered, BUG-S6b): the retiring server
// writes the ok reply before it exits, even when the reply takes longer than
// the 500 ms it gives other API responses.
func TestLiveHandoffOkReplyBeforeExit(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	teststate.Lock(t)
	dir, done := startTestServer(t)
	transferred := false
	defer func() {
		if transferred {
			apiOK(t, dir, api.MethodServerStop, api.EmptyParams{}, nil)
			waitAPISocketGone(t, dir)
		} else {
			stopServer(t, dir, done)
		}
	}()
	apiOK(t, dir, api.MethodPing, api.EmptyParams{}, nil)
	exited := make(chan struct{})
	exitCode := make(chan int, 1)
	exitedFirst := make(chan bool, 1)
	handoffTestBeforeReply = func() {
		go func() { exitCode <- <-done; close(exited) }()
		select {
		case <-exited:
			exitedFirst <- true
		case <-time.After(1500 * time.Millisecond):
			exitedFirst <- false
		}
	}
	defer func() { handoffTestBeforeReply = nil }()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	conn, rd := decisionStream(t, dir, api.MethodServerLiveHandoff, api.ServerLiveHandoffParams{ImportExe: &exe})
	defer conn.Close()
	var response api.Response
	if err := json.NewDecoder(rd).Decode(&response); err != nil || response.Err != nil {
		t.Fatalf("live-handoff reply: %+v %v", response.Err, err)
	}
	transferred = true
	if <-exitedFirst {
		t.Fatal("the retiring server exited before it wrote the ok reply")
	}
	select {
	case code := <-exitCode:
		if code != 0 {
			t.Fatalf("retiring server exited with code %d", code)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("retiring server did not exit after the reply")
	}
}
