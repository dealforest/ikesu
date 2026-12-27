package server

import (
	"os"
	"strings"
	"testing"
	"time"

	sqlite3 "github.com/ncruces/go-sqlite3"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/dispatch"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/session"
	"github.com/kazuph/ikesu/internal/teststate"
)

func paneSessionIn(t *testing.T, path, pane string) string {
	t.Helper()
	store, err := dispatch.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	rows, err := store.PaneSessions("test")
	if err != nil {
		t.Fatal(err)
	}
	for _, row := range rows {
		if fmtPaneID(row.PaneID) == pane {
			return row.SessionID
		}
	}
	return ""
}

func newTab(t *testing.T, dir string) string {
	t.Helper()
	workspace := "s1"
	var created api.TabCreatedResult
	apiOK(t, dir, api.MethodTabCreate, api.TabCreateParams{WorkspaceID: &workspace}, &created)
	return created.RootPane.PaneID
}

func startServerAgain(t *testing.T, dir string) chan int {
	t.Helper()
	done := make(chan int, 1)
	go func() {
		code, err := runEndpointWithClock("test", "test-version", endpoint.Current(), wallReceiptClock{})
		if err != nil {
			t.Errorf("server.Run: %v", err)
		}
		done <- code
	}()
	waitAPISocket(t, dir)
	return done
}

func savedUncheckedFrom(t *testing.T, dir string) int {
	t.Helper()
	f, err := session.Load(session.Path(dir))
	if err != nil || f == nil {
		t.Fatalf("session %v, %v", f, err)
	}
	return f.UncheckedPanesFrom
}

// The next server still knows that the number of a saved pane was not checked.
func TestUncheckedPaneIsStillUncheckedAfterARestart(t *testing.T) {
	teststate.Lock(t)
	dir, done, path, repair := startWithClosedDatabase(t)
	newTab(t, dir)
	newTab(t, dir)
	if pane := newTab(t, dir); pane != "p4" {
		t.Fatalf("made %s", pane)
	}
	stopServer(t, dir, done)
	repair()
	next := startServerAgain(t, dir)
	defer stopServer(t, dir, next)
	reportSession(t, dir, "p4", "other")
	time.Sleep(time.Second)
	if got := paneSessionIn(t, path, "p4"); got != "old-session" {
		t.Fatalf("the older session of p4 is now %q", got)
	}
	if res := startJob(t, dir); res.Err == nil || !strings.Contains(res.Err.Message, "close the new p4") {
		t.Fatalf("not told what to do: %+v", res.Err)
	}
	apiOK(t, dir, api.MethodPaneClose, api.PaneTarget{PaneID: "p4"}, nil)
	startJobOnceOpen(t, dir)
	if got := paneSessionIn(t, path, "p4"); got != "old-session" {
		t.Fatalf("after closing the new p4, the older session is %q", got)
	}
}

// Without an older pane in the way, the next server uses the database from the start.
func TestUncheckedPanesAreCheckedByTheNextServer(t *testing.T) {
	teststate.Lock(t)
	dir, done, _, repair := startWithClosedDatabase(t)
	if pane := newTab(t, dir); pane != "p2" {
		t.Fatalf("made %s", pane)
	}
	stopServer(t, dir, done)
	if from := savedUncheckedFrom(t, dir); from != 2 {
		t.Fatalf("saved as unchecked from p%d", from)
	}
	repair()
	next := startServerAgain(t, dir)
	defer stopServer(t, dir, next)
	if res := startJob(t, dir); res.Err != nil {
		t.Fatalf("%+v", res.Err)
	}
	waitPromptCondition(t, func() bool { return savedUncheckedFrom(t, dir) == 0 })
}

// Only the list of the used numbers fails, for a moment, in an open database.
func TestPaneGetsANewNumberWhenOnlyTheListOfNumbersFails(t *testing.T) {
	teststate.Lock(t)
	path := ""
	dir, done := startTestEndpointWithSetup(t, endpoint.Current(), wallReceiptClock{}, func() {
		path = dispatch.DBPath("test")
		store, err := dispatch.Open(path)
		if err != nil {
			t.Fatal(err)
		}
		defer store.Close()
		if err := store.PutPaneSession(dispatch.PaneSession{Session: "test", PaneID: 2, Agent: "codex", SessionKind: "id", SessionID: "old-session"}); err != nil {
			t.Fatal(err)
		}
	})
	defer stopServer(t, dir, done)
	other, err := sqlite3.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	if err := other.Exec("PRAGMA busy_timeout=5000; ALTER TABLE pane_sessions RENAME COLUMN session TO away"); err != nil {
		t.Fatal(err)
	}
	pane := newTab(t, dir)
	if err := other.Exec("ALTER TABLE pane_sessions RENAME COLUMN away TO session"); err != nil {
		t.Fatal(err)
	}
	if pane != "p3" {
		t.Fatalf("the new pane is %s, beside an older p2", pane)
	}
	// The database was not closed: this is written at once.
	reportSession(t, dir, pane, "new")
	waitPromptCondition(t, func() bool { return paneSessionIn(t, path, "p3") == "new" })
	if got := paneSessionIn(t, path, "p2"); got != "old-session" {
		t.Fatalf("the older session of p2 is now %q", got)
	}
}

// savedUnchecked is a server before it restores one pane, with this leaf and record.
func savedUnchecked(t *testing.T, leaf, record, from int) *Server {
	t.Helper()
	s := newTestServer(t, "test")
	f := s.app.State().Snapshot()
	tab := &f.Workspaces[0].Tabs[0]
	tab.Layout, tab.Order, tab.Focused = &session.Node{Leaf: leaf}, []int{leaf}, leaf
	tab.Panes = []session.Pane{{ID: record, Cwd: "/"}}
	f.UncheckedPanesFrom = from
	if err := os.MkdirAll(s.dir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := session.Save(session.Path(s.dir), f); err != nil {
		t.Fatal(err)
	}
	s.expectSavedPanes(s.loadSession())
	return s
}

// The panes write to the database as soon as it is open. After a crash then, the
// next server must not take these records for those of older panes.
func TestCheckIsSavedBeforeTheDatabaseIsUsed(t *testing.T) {
	teststate.Lock(t)
	s := savedUnchecked(t, 1, 1, 1)
	store, err := s.db()
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	if from := savedUncheckedFrom(t, s.dir); from != 0 {
		t.Fatalf("in use, and still saved as unchecked from p%d", from)
	}
}

func TestDatabaseStaysClosedWhenTheCheckCannotBeSaved(t *testing.T) {
	teststate.Lock(t)
	s := savedUnchecked(t, 1, 1, 1)
	file := session.Path(s.dir)
	for _, c := range []struct { // it cannot be written, or not even be read
		path       string
		mode, back os.FileMode
	}{{s.dir, 0o500, 0o700}, {file, 0, 0o600}} {
		if err := os.Chmod(c.path, c.mode); err != nil {
			t.Fatal(err)
		}
		time.Sleep(1100 * time.Millisecond) // the server does not try again earlier
		_, err := s.db()
		if err := os.Chmod(c.path, c.back); err != nil {
			t.Fatal(err)
		}
		if err == nil || !strings.Contains(err.Error(), "permission denied") || s.uncheckedFrom.Load() != 1 {
			t.Fatalf("%s: unchecked from p%d, %v", c.path, s.uncheckedFrom.Load(), err)
		}
	}
}

// A damaged file is repaired when it is restored. The check needs the numbers after that.
func TestCheckUsesTheNumbersOfTheRepairedFile(t *testing.T) {
	teststate.Lock(t)
	s := savedUnchecked(t, 9, 8, 8) // becomes p1
	store, err := dispatch.Open(dispatch.DBPath(s.session))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	if err := store.PutPaneSession(dispatch.PaneSession{Session: s.session, PaneID: 1, SessionID: "old"}); err != nil {
		t.Fatal(err)
	}
	if _, err := s.db(); err == nil || !strings.Contains(err.Error(), "close the new p1") {
		t.Fatalf("the restored p1 is not checked: %v", err)
	}
}
