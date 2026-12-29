package server

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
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

func readSessionsSummary(t *testing.T, path string) string {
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
	var out []string
	for _, row := range rows {
		out = append(out, fmt.Sprintf("p%d=%s", row.PaneID, row.SessionID))
	}
	return strings.Join(out, " ")
}

func parsePaneNum(t *testing.T, id string) int {
	t.Helper()
	n, err := strconv.Atoi(strings.TrimPrefix(id, "p"))
	if err != nil || !strings.HasPrefix(id, "p") {
		t.Fatalf("invalid pane id %q: %v", id, err)
	}
	return n
}

// The server started while the database did not open. Panes created meanwhile
// take numbers far above the current maximum, increasing by 1 each time; once
// the database opens again, jobs, sessions and mail work without closing any
// pane, older rows stay untouched, and later panes reuse free low numbers.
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
	// While the DB is closed, panes start from max(maxID, unixSeconds) + 1 and advance by 1.
	before := int(time.Now().Unix())
	first, second, third := newPane(), newPane(), newPane()
	after := int(time.Now().Unix())
	n1, n2, n3 := parsePaneNum(t, first), parsePaneNum(t, second), parsePaneNum(t, third)
	if n1 < before+1 || n1 > after+1 || n2 != n1+1 || n3 != n1+2 {
		t.Fatalf("new panes while DB closed: %s %s %s (expected first in [%d,%d])", first, second, third, before+1, after+1)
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
	// After repair, DB opens cleanly without closing any fallback pane.
	if job := startJobOnceOpen(t, dir); job != "j0008" {
		t.Fatalf("the job after j0007 is %s", job)
	}
	if got := readSessionsSummary(t, path); got != "p1=old-session p4=old-session" {
		t.Fatalf("the sessions from before are now %s", got)
	}
	// Fallback panes write under their separated IDs without touching older p4.
	reportSession(t, dir, first, "closed")
	apiOK(t, dir, api.MethodPaneClose, api.PaneTarget{PaneID: first}, nil)
	reportSession(t, dir, second, "fresh")
	reportSession(t, dir, pane, "after-repair")
	waitPromptCondition(t, func() bool { return strings.Contains(readSessionsSummary(t, path), "p1=after-repair") })
	wantSummary := fmt.Sprintf("p1=after-repair p4=old-session %s=fresh", second)
	if got := readSessionsSummary(t, path); got != wantSummary {
		t.Fatalf("the sessions are %s, want %s", got, wantSummary)
	}
	if res := sendMail(t, dir, pane, "hello"); res.Err != nil {
		t.Fatalf("%+v", res.Err)
	}
	store, err := dispatch.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	if messages, err := store.MessagesForInboxRecipients("room", []string{pane}, nil, nil); err != nil || len(messages) != 1 || messages[0].Body != "hello" {
		t.Fatalf("mail %+v, %v", messages, err)
	}
	// Once reopened, new panes reuse free low numbers while skipping DB-reserved p4.
	if a, b, c := newPane(), newPane(), newPane(); a != "p2" || b != "p3" || c != "p5" {
		t.Fatalf("the next panes after reopen are %s %s %s", a, b, c)
	}
	jobs, err := store.CommandRows(0)
	if err != nil || len(jobs) != 2 {
		t.Fatalf("jobs %+v, %v", jobs, err)
	}
}

// Without session.json and with an unreadable DB at startup, the initial pane
// receives a separated number and never inherits an older p1 conversation after
// the database becomes readable again.
func TestFallbackPaneWithoutSessionDoesNotInheritOldConversation(t *testing.T) {
	teststate.Lock(t)
	var path string
	before := int(time.Now().Unix())
	dir, done := startTestEndpointWithSetup(t, endpoint.Current(), wallReceiptClock{}, func() {
		path = dispatch.DBPath("test")
		store, err := dispatch.Open(path)
		if err != nil {
			t.Fatal(err)
		}
		if err := store.PutPaneSession(dispatch.PaneSession{Session: "test", PaneID: 1, Agent: "codex", SessionKind: "id", SessionID: "old-p1"}); err != nil {
			t.Fatal(err)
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
	defer stopServer(t, dir, done)
	initial := firstPaneID(t, dir)
	after := int(time.Now().Unix())
	n1 := parsePaneNum(t, initial)
	if n1 < before+1 || n1 > after+1 {
		t.Fatalf("initial pane without session/DB = %s, want in [p%d, p%d]", initial, before+1, after+1)
	}
	// A second pane made while still closed advances by 1 only.
	workspace := "s1"
	var created api.TabCreatedResult
	apiOK(t, dir, api.MethodTabCreate, api.TabCreateParams{WorkspaceID: &workspace}, &created)
	wantSecond := fmt.Sprintf("p%d", n1+1)
	if created.RootPane.PaneID != wantSecond {
		t.Fatalf("second pane while DB closed = %s, want %s", created.RootPane.PaneID, wantSecond)
	}
	// Repair the DB and report on the initial pane: old p1 stays intact.
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(path+".good", path); err != nil {
		t.Fatal(err)
	}
	startJobOnceOpen(t, dir)
	reportSession(t, dir, initial, "new-session")
	waitPromptCondition(t, func() bool { return strings.Contains(readSessionsSummary(t, path), initial+"=new-session") })
	wantSummary := fmt.Sprintf("p1=old-p1 %s=new-session", initial)
	if got := readSessionsSummary(t, path); got != wantSummary {
		t.Fatalf("sessions after repair = %s, want %s", got, wantSummary)
	}
}

// Fallback pane numbers survive live-handoff without colliding with existing,
// DB-reserved, or newly allocated panes after handoff.
func TestFallbackPaneNumbersDoNotCollideAfterLiveHandoff(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	teststate.Lock(t)
	useTestShellPrompt(t)
	dir, done, path, repair := startWithClosedDatabase(t)
	transferred := false
	defer func() {
		if transferred {
			apiOK(t, dir, api.MethodServerStop, api.EmptyParams{}, nil)
			waitAPISocketGone(t, dir)
		} else {
			stopServer(t, dir, done)
		}
	}()
	workspace := "s1"
	newPane := func() string {
		var created api.TabCreatedResult
		apiOK(t, dir, api.MethodTabCreate, api.TabCreateParams{WorkspaceID: &workspace}, &created)
		return created.RootPane.PaneID
	}
	before := int(time.Now().Unix())
	fb := newPane()
	after := int(time.Now().Unix())
	n := parsePaneNum(t, fb)
	if n < before+1 || n > after+1 {
		t.Fatalf("fallback pane = %s, want in [p%d, p%d]", fb, before+1, after+1)
	}
	repair()
	startJobOnceOpen(t, dir)
	reportSession(t, dir, fb, "before-handoff")
	waitPromptCondition(t, func() bool { return strings.Contains(readSessionsSummary(t, path), fb+"=before-handoff") })

	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	if resp := apiReq(t, dir, api.MethodServerLiveHandoff, api.ServerLiveHandoffParams{ImportExe: &exe}); resp.Err != nil {
		t.Fatalf("live handoff failed: %+v", resp.Err)
	}
	transferred = true
	waitServerExit(t, done)

	// After handoff, panes allocate free low numbers (skipping p1 and DB-reserved p4)
	// and never collide with existing fallback pane.
	if a, b, c := newPane(), newPane(), newPane(); a != "p2" || b != "p3" || c != "p5" {
		t.Fatalf("panes after handoff = %s %s %s", a, b, c)
	}
	var panes api.PaneListResult
	apiOK(t, dir, api.MethodPaneList, api.EmptyParams{}, &panes)
	seen := map[string]bool{}
	for _, p := range panes.Panes {
		if seen[p.PaneID] {
			t.Fatalf("duplicate pane id %s", p.PaneID)
		}
		seen[p.PaneID] = true
	}
	if !seen[fb] || !seen["p1"] || !seen["p2"] || !seen["p3"] || !seen["p5"] {
		t.Fatalf("unexpected pane set after handoff: %v", seen)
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
