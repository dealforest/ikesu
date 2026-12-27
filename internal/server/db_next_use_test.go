package server

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/dispatch"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/session"
	"github.com/kazuph/ikesu/internal/teststate"
	"github.com/kazuph/ikesu/internal/tui"
)

// startWithClosedDatabase starts a server with its pane 1 from before. The
// database has a job and the sessions of pane 1 and of a pane 4 that is gone,
// and cannot be opened: a folder is in its place.
func startWithClosedDatabase(t *testing.T) (dir string, done chan int, path string, repair func()) {
	t.Helper()
	dir, done = startTestEndpointWithSetup(t, endpoint.Current(), wallReceiptClock{}, func() {
		if err := os.MkdirAll(api.SessionDir("test"), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := session.Save(session.Path(api.SessionDir("test")), model.New("/", 120, 40).Snapshot()); err != nil {
			t.Fatal(err)
		}
		path = dispatch.DBPath("test")
		store, err := dispatch.Open(path)
		if err != nil {
			t.Fatal(err)
		}
		if err := store.InsertCommand("j0007", "old", "true", "/", "", "", "none", ""); err != nil {
			t.Fatal(err)
		}
		for _, pane := range []int{1, 4} {
			if err := store.PutPaneSession(dispatch.PaneSession{Session: "test", PaneID: pane, Agent: "codex", SessionKind: "id", SessionID: "old-session"}); err != nil {
				t.Fatal(err)
			}
		}
		if err := store.Close(); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(path, path+".good"); err != nil {
			t.Fatal(err)
		}
		if err := os.Mkdir(path, 0o755); err != nil {
			t.Fatal(err)
		}
	})
	return dir, done, path, func() {
		t.Helper()
		if err := os.Remove(path); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(path+".good", path); err != nil {
			t.Fatal(err)
		}
	}
}

func startJob(t *testing.T, dir string) api.Response {
	t.Helper()
	return apiReq(t, dir, api.MethodRunStart, api.RunStartParams{Argv: []string{"/usr/bin/true"}, Label: "new", Completion: "none", Cwd: "/"})
}

func startJobOnceOpen(t *testing.T, dir string) string {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(20 * time.Millisecond) {
		res := startJob(t, dir)
		if res.Err == nil {
			var started api.RunStartedResult
			if err := json.Unmarshal(res.Result, &started); err != nil {
				t.Fatal(err)
			}
			return started.Job
		}
		if time.Now().After(deadline) {
			t.Fatalf("still closed: %+v", res.Err)
		}
	}
}

func sendMail(t *testing.T, dir, to, body string) api.Response {
	t.Helper()
	return apiReq(t, dir, api.MethodMsgSend, api.MsgSendParams{Room: "room", FromAgent: "someone", To: to, Body: body})
}

func reportSession(t *testing.T, dir, pane, id string) {
	t.Helper()
	apiOK(t, dir, api.MethodPaneReportAgent, api.PaneReportAgentParams{PaneID: pane, Source: "test", Agent: "codex", State: "idle", AgentSessionID: &id}, nil)
}

// The server started while the database did not open. Once it opens again, jobs,
// sessions and mail work without a restart, and nothing is there twice. It takes
// over a second: the server does not try again earlier.
func TestDatabaseWorksAgainWithoutARestart(t *testing.T) {
	teststate.Lock(t)
	dir, done, path, repair := startWithClosedDatabase(t)
	defer stopServer(t, dir, done)
	pane := firstPaneID(t, dir)
	workspace := "s1"
	newPane := func() string {
		var created api.TabCreatedResult
		apiOK(t, dir, api.MethodTabCreate, api.TabCreateParams{WorkspaceID: &workspace}, &created)
		return created.RootPane.PaneID
	}
	// Nobody can know now that p4 is taken by a saved session.
	if first, second, third := newPane(), newPane(), newPane(); first != "p2" || second != "p3" || third != "p4" {
		t.Fatalf("new panes %s %s %s", first, second, third)
	}
	screen := dialClient(t, dir)
	defer screen.conn.Close()
	screen.send(t, clientMsg{Type: "hello", Cols: 120, Rows: 30})
	screen.readUntil(t, 5*time.Second, func(m clientMsg) bool { return m.Type == "output" })
	// Nothing written now may look written: each one fails for whoever asked,
	// and the session, which nobody asked for, on the screen.
	reportSession(t, dir, pane, "while-closed")
	told := func(m clientMsg) bool { return strings.Contains(ansi.Strip(outputs([]clientMsg{m})), "session ledger") }
	if got := screen.readUntil(t, 5*time.Second, told); !slices.ContainsFunc(got, told) {
		t.Fatal("the screen does not tell that the session is not kept")
	}
	if res := startJob(t, dir); res.Err == nil {
		t.Fatal("a job started that nobody can find again")
	}
	if res := sendMail(t, dir, pane, "lost"); res.Err == nil {
		t.Fatal("a message was accepted that nobody gets")
	}
	repair()
	// The new p4 must not get what is kept for the old one: not until it is gone.
	missing := filepath.Join(t.TempDir(), "missing")
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(20 * time.Millisecond) {
		res := startJob(t, dir)
		if res.Err == nil {
			t.Fatal("two panes share the records of p4")
		}
		if strings.Contains(res.Err.Message, "close the new p4") {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("not told what to do: %+v", res.Err)
		}
	}
	reportSession(t, dir, "p4", "other")
	if res := apiReq(t, dir, api.MethodServerLiveHandoff, api.ServerLiveHandoffParams{ImportExe: &missing}); res.Err == nil || !strings.Contains(res.Err.Message, "close the new p4") {
		t.Fatalf("handed over: %+v", res.Err)
	}
	// Closing it may open the database at once, and must not delete the old row.
	time.Sleep(1100 * time.Millisecond) // the server does not try again earlier
	apiOK(t, dir, api.MethodPaneClose, api.PaneTarget{PaneID: "p4"}, nil)
	if job := startJobOnceOpen(t, dir); job != "j0008" {
		t.Fatalf("the job after j0007 is %s", job)
	}
	store, err := dispatch.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	sessions := func() string {
		rows, err := store.PaneSessions("test")
		if err != nil {
			t.Fatal(err)
		}
		var out []string
		for _, row := range rows {
			out = append(out, fmt.Sprintf("p%d=%s", row.PaneID, row.SessionID))
		}
		slices.Sort(out)
		return strings.Join(out, " ")
	}
	if got := sessions(); got != "p1=old-session p4=old-session" {
		t.Fatalf("the sessions from before are now %s", got)
	}
	// The panes made meanwhile keep their own sessions, beside the older ones.
	// The writes are done in order: the last one shows that the others are done.
	reportSession(t, dir, "p2", "closed")
	apiOK(t, dir, api.MethodPaneClose, api.PaneTarget{PaneID: "p2"}, nil)
	reportSession(t, dir, "p3", "fresh")
	reportSession(t, dir, pane, "after-repair")
	waitPromptCondition(t, func() bool { return strings.Contains(sessions(), "p1=after-repair") })
	if got := sessions(); got != "p1=after-repair p3=fresh p4=old-session" {
		t.Fatalf("the sessions are %s", got)
	}
	if res := sendMail(t, dir, pane, "hello"); res.Err != nil {
		t.Fatalf("%+v", res.Err)
	}
	if messages, err := store.MessagesForInboxRecipients("room", []string{pane}, nil, nil); err != nil || len(messages) != 1 || messages[0].Body != "hello" {
		t.Fatalf("mail %+v, %v", messages, err)
	}
	if first, second := newPane(), newPane(); first != "p2" || second != "p5" {
		t.Fatalf("the next panes are %s %s", first, second)
	}
	jobs, err := store.CommandRows(0)
	if err != nil || len(jobs) != 2 {
		t.Fatalf("jobs %+v, %v", jobs, err)
	}
}

// An upgrade is refused while the database does not open, with a way out: the
// damaged file is moved away and the panes stay.
func TestHandoffIsRefusedWhileTheDatabaseDoesNotOpen(t *testing.T) {
	teststate.Lock(t)
	dir, done, path, _ := startWithClosedDatabase(t)
	logs := dispatch.JobLogDir("test")
	if err := os.MkdirAll(logs, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(logs, "j0012-running.log.runner"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	defer stopServer(t, dir, done)
	missing := filepath.Join(t.TempDir(), "missing")
	try := func() string {
		res := apiReq(t, dir, api.MethodServerLiveHandoff, api.ServerLiveHandoffParams{ImportExe: &missing})
		if res.Err == nil {
			t.Fatal("handed off to a missing program")
		}
		return res.Err.Message
	}
	if got := try(); !strings.Contains(got, "the database does not open") || !strings.Contains(got, path) {
		t.Fatalf("refused with %q", got)
	}
	if err := os.Rename(path, path+".damaged"); err != nil {
		t.Fatal(err)
	}
	for deadline := time.Now().Add(5 * time.Second); strings.Contains(try(), "database"); time.Sleep(20 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("still refused with a new file")
		}
	}
	if firstPaneID(t, dir) == "" {
		t.Fatal("the pane is gone")
	}
	// A job of an earlier server may run on, without a row in the new file.
	if job := startJobOnceOpen(t, dir); job != "j0013" {
		t.Fatalf("the job after j0012 is %s", job)
	}
}

// The connection of the running server outlives the permission to open the
// file, which the next server needs.
func TestHandoffIsRefusedWhenOnlyTheRunningServerHasTheDatabase(t *testing.T) {
	teststate.Lock(t)
	dir, done := startTestServer(t)
	defer stopServer(t, dir, done)
	startJobOnceOpen(t, dir)
	path, missing := dispatch.DBPath("test"), filepath.Join(t.TempDir(), "missing")
	for _, mode := range []os.FileMode{0, 0o600} {
		if err := os.Chmod(path, mode); err != nil {
			t.Fatal(err)
		}
		res := apiReq(t, dir, api.MethodServerLiveHandoff, api.ServerLiveHandoffParams{ImportExe: &missing})
		if res.Err == nil || strings.Contains(res.Err.Message, "the database does not open") != (mode == 0) {
			t.Fatalf("mode %o: %+v", mode, res.Err)
		}
	}
}

// Without the list of job files, a number could be of a job that still runs.
func TestJobDoesNotStartWhileTheJobFilesCannotBeListed(t *testing.T) {
	teststate.Lock(t)
	logs := ""
	dir, done := startTestEndpointWithSetup(t, endpoint.Current(), wallReceiptClock{}, func() {
		logs = dispatch.JobLogDir("test")
		if err := os.MkdirAll(logs, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(logs, "j0001-running.log.runner"), nil, 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(logs, 0o300); err != nil {
			t.Fatal(err)
		}
	})
	defer stopServer(t, dir, done)
	res := startJob(t, dir)
	if err := os.Chmod(logs, 0o755); err != nil {
		t.Fatal(err)
	}
	if res.Err == nil {
		t.Fatal("a job started with a number that may be in use")
	}
	if job := startJobOnceOpen(t, dir); job != "j0002" {
		t.Fatalf("the job after j0001 is %s", job)
	}
}

// Also the panes of a reopened space and of an import are numbered without it.
func TestPanesAddedWithoutTheDatabaseAreMarked(t *testing.T) {
	teststate.Lock(t)
	s := newTestServer(t, "unchecked")
	if err := os.MkdirAll(dispatch.DBPath(s.session), 0o755); err != nil {
		t.Fatal(err)
	}
	go s.app.Run()
	defer func() {
		s.app.Stop()
		<-s.app.Done()
	}()
	s.app.Do(func() {
		if _, err := s.reservedPaneIDs(); err == nil || s.uncheckedFrom.Load() != 2 {
			t.Errorf("the panes from p%d on are marked, %v", s.uncheckedFrom.Load(), err)
		}
	})
}

// Another use may open the database after a pane got its number and before it runs.
func TestDatabaseStaysClosedWhileANumberedPaneStarts(t *testing.T) {
	teststate.Lock(t)
	s := newTestServer(t, "starting")
	path := dispatch.DBPath(s.session)
	if err := os.MkdirAll(path, 0o755); err != nil {
		t.Fatal(err)
	}
	go s.app.Run()
	defer func() {
		s.app.Stop()
		<-s.app.Done()
	}()
	s.app.Do(func() {
		if _, err := s.reservedPaneIDs(); err == nil {
			t.Error("numbered with a folder for a database")
		}
		// p2 now has its number, which an older pane had too, and is not in s.sup.
		if err := os.Remove(path); err != nil {
			t.Error(err)
			return
		}
		store, err := dispatch.Open(path)
		if err != nil {
			t.Error(err)
			return
		}
		defer store.Close()
		if err := store.PutPaneSession(dispatch.PaneSession{Session: s.session, PaneID: 2, SessionID: "old"}); err != nil {
			t.Error(err)
		}
		time.Sleep(1100 * time.Millisecond) // the server does not try again earlier
		other := make(chan error)
		go func() {
			_, err := s.db()
			other <- err
		}()
		if err := <-other; err == nil || !strings.Contains(err.Error(), "being started") {
			t.Errorf("opened while p2 starts: %v", err)
		}
	})
	waitPromptCondition(t, func() bool { _, err := s.db(); return err == nil }) // p2 did not start
	if err := s.store.Close(); err != nil {
		t.Fatal(err)
	}
}

// The shell of a pane that is kept for its session is replaced under the same number.
func TestDatabaseStaysClosedWhileAShellIsReplaced(t *testing.T) {
	teststate.Lock(t)
	t.Setenv("SHELL", "/bin/sh")
	s := newTestServer(t, "replaced")
	store, err := dispatch.Open(dispatch.DBPath(s.session))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	if err := store.PutPaneSession(dispatch.PaneSession{Session: s.session, PaneID: 1, SessionID: "old"}); err != nil {
		t.Fatal(err)
	}
	if err := s.app.StartInitialPane(); err != nil {
		t.Fatal(err)
	}
	defer s.sup.KillAll()
	s.uncheckedFrom.Store(1) // p1 got its number while the database did not open
	s.app.SetExitedHook(s.onPaneExited)
	s.app.RecordSession(1, tui.AgentRecord{Agent: "codex", Kind: "id", Value: "new"})
	s.app.SetReported(1, "codex", "idle")
	opened := make(chan error, 1)
	s.sup.Env = func(int) []string { // the old shell is gone, the new one is not there yet
		other := make(chan error)
		go func() {
			_, err := s.db()
			other <- err
		}()
		opened <- <-other
		return nil
	}
	go s.app.Run()
	defer func() {
		s.app.Stop()
		<-s.app.Done()
	}()
	s.sup.Input(1, []byte("exit\n"))
	select {
	case err := <-opened:
		if err == nil || !strings.Contains(err.Error(), "being started") {
			t.Fatalf("opened while the shell of p1 is replaced: %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the shell was not replaced")
	}
	// Refused for a moment only: the next use looks at once, and finds the old p1.
	waitPromptCondition(t, func() bool { return !s.isPaneStarting() })
	if _, err := s.db(); err == nil || !strings.Contains(err.Error(), "close the new p1") {
		t.Fatalf("the use after the start: %v", err)
	}
}

// Another use may open the database between the end of a pane and its deletion.
func TestPaneClosedAsTheDatabaseOpensKeepsTheOlderSession(t *testing.T) {
	teststate.Lock(t)
	s := newTestServer(t, "closing")
	path := dispatch.DBPath(s.session)
	store, err := dispatch.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	if err := store.PutPaneSession(dispatch.PaneSession{Session: s.session, PaneID: 4, SessionID: "old"}); err != nil {
		t.Fatal(err)
	}
	s.uncheckedFrom.Store(2)
	if _, err := s.db(); err != nil { // p4 has ended: nothing is in the way
		t.Fatal(err)
	}
	s.ledgerDel(4)
	s.ledgerDel(3)
	s.ledgerWG.Wait()
	if rows, err := store.PaneSessions(s.session); err != nil || len(rows) != 1 {
		t.Fatalf("rows %+v, %v", rows, err)
	}
	if err := s.store.Close(); err != nil {
		t.Fatal(err)
	}
}
