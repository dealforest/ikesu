package server

import (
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
func TestPaneIsCheckedAfterOnlyTheListOfNumbersFailed(t *testing.T) {
	teststate.Lock(t)
	dir, done := startTestServer(t)
	defer stopServer(t, dir, done)
	startJobOnceOpen(t, dir)
	path := dispatch.DBPath("test")
	store, err := dispatch.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := store.PutPaneSession(dispatch.PaneSession{Session: "test", PaneID: 2, Agent: "codex", SessionKind: "id", SessionID: "old-session"}); err != nil {
		t.Fatal(err)
	}
	store.Close()
	other, err := sqlite3.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	if err := other.Exec("PRAGMA busy_timeout=5000; ALTER TABLE pane_sessions RENAME TO away"); err != nil {
		t.Fatal(err)
	}
	pane := newTab(t, dir)
	if err := other.Exec("ALTER TABLE away RENAME TO pane_sessions"); err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(pane, "p") {
		t.Fatalf("made %q", pane)
	}
	reportSession(t, dir, pane, "other")
	time.Sleep(time.Second)
	if got := paneSessionIn(t, path, "p2"); got != "old-session" {
		t.Fatalf("new pane %s: the older session of p2 is now %q", pane, got)
	}
}
