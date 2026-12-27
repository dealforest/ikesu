package server

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/session"
	"github.com/kazuph/ikesu/internal/teststate"
	"github.com/kazuph/ikesu/internal/tui"
)

// claudePair is a server with two panes in one folder, both seen as Claude. The
// panes run real processes; the files Claude would write are made by the test.
type claudePair struct {
	t             *testing.T
	s             *Server
	root          string
	first, second int
}

func newClaudePair(t *testing.T, firstArgs ...string) *claudePair {
	t.Helper()
	home, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	teststate.Setenv(t, "HOME", home)
	teststate.Setenv(t, "CLAUDE_CONFIG_DIR", "")
	teststate.Setenv(t, "SHELL", "/bin/sh")
	s := newTestServer(t, "claude-owner")
	if err := os.MkdirAll(s.dir, 0o700); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.ledgerWG.Wait)
	t.Cleanup(s.flushClosedSpaces)
	cwd := s.app.State().Workspaces[0].Cwd
	argv := append([]string{"/bin/sh", "-c", "read line", "claude"}, firstArgs...)
	if _, err := s.sup.SpawnWith(1, cwd, 80, 24, []string{"HOME=" + home}, argv); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.sup.KillAll)
	if resp := s.paneSplit(&api.Request{ID: "test", CallerPaneID: fmtPaneID(1)}, api.PaneSplitParams{Direction: "right"}); resp.Err != nil {
		t.Fatal(resp.Err)
	}
	ids := s.app.State().Workspaces[0].Tabs[0].Layout.PaneIDs()
	if len(ids) != 2 || s.sup.Get(ids[1]) == nil {
		t.Fatal("second pane was not started", ids)
	}
	c := &claudePair{t: t, s: s, root: filepath.Join(home, ".claude"), first: ids[0], second: ids[1]}
	for _, pid := range ids {
		s.sup.Get(pid).SetAgent("claude")
	}
	if a, b := c.cwd(c.first), c.cwd(c.second); a != b {
		t.Fatalf("panes are not in one folder: %q %q", a, b)
	}
	return c
}

func (c *claudePair) cwd(pid int) string { return c.s.sup.Get(pid).Snapshot().Cwd }

func (c *claudePair) start(pid int) time.Time {
	c.t.Helper()
	start, ok := session.ProcessStart(c.s.sup.Get(pid).LiveForegroundJob())
	if !ok {
		c.t.Fatalf("pane %d has no process", pid)
	}
	return start
}

func (c *claudePair) recordPath(pid int) string {
	return filepath.Join(c.root, "sessions", fmt.Sprint(c.s.sup.Get(pid).LiveForegroundJob().ProcessGroupID)+".json")
}

// processRecord writes the file Claude keeps about its own process.
func (c *claudePair) processRecord(pid int, id string) {
	c.t.Helper()
	data, err := json.Marshal(map[string]any{"pid": c.s.sup.Get(pid).LiveForegroundJob().ProcessGroupID, "sessionId": id, "cwd": c.cwd(pid), "startedAt": c.start(pid).UnixMilli()})
	if err != nil {
		c.t.Fatal(err)
	}
	c.write(c.recordPath(pid), data)
}

// conversation writes the first line of a conversation that began in the folder now.
func (c *claudePair) conversation(id string) {
	c.t.Helper()
	data, err := json.Marshal(map[string]string{"type": "user", "sessionId": id, "cwd": c.cwd(c.first), "timestamp": c.start(c.first).Format(time.RFC3339Nano)})
	if err != nil {
		c.t.Fatal(err)
	}
	c.write(filepath.Join(c.root, "projects", "project", id+".jsonl"), append(data, '\n'))
}

func (c *claudePair) write(path string, data []byte) {
	c.t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		c.t.Fatal(err)
	}
	if err := os.WriteFile(path, data, 0o600); err != nil {
		c.t.Fatal(err)
	}
}

func (c *claudePair) value(pid int) string {
	rec, _ := c.s.app.SessionRecord(pid)
	return rec.Value
}

func (c *claudePair) want(first, second string) {
	c.t.Helper()
	if a, b := c.value(c.first), c.value(c.second); a != first || b != second {
		c.t.Fatalf("session ids = %q, %q; want %q, %q", a, b, first, second)
	}
}

// saved reads what a restart would restore: session.json and the ledger.
func (c *claudePair) saved(pid int) (file, ledger string) {
	c.t.Helper()
	c.s.saveSession()
	c.s.ledgerWG.Wait()
	f, err := session.Load(session.Path(c.s.dir))
	if err != nil || f == nil {
		c.t.Fatal(f, err)
	}
	f.EachPane(func(_ *session.Workspace, _ *session.Tab, p *session.Pane) {
		if p.ID == pid {
			file = p.SessionID
		}
	})
	return file, c.s.ledgerEntries()[pid].SessionID
}

// The second Claude has not written its record yet, and the only conversation
// near its start is the one the first pane is in.
func TestClaudePaneDoesNotTakeTheSessionOfItsNeighbour(t *testing.T) {
	teststate.Lock(t)
	c := newClaudePair(t)
	c.processRecord(c.first, "first-session")
	c.conversation("first-session")
	c.s.observeAgentSessions()
	c.want("first-session", "")
	if file, ledger := c.saved(c.second); file != "" || ledger != "" {
		t.Fatalf("saved an undetermined session: %q %q", file, ledger)
	}
	if plan := c.s.resolvePaneSession(c.second); plan.safe {
		t.Fatalf("an undetermined session would be restored: %+v", plan)
	}

	c.processRecord(c.second, "second-session")
	c.s.observeAgentSessions()
	c.want("first-session", "second-session")
}

// Neither Claude has written its record: the conversation can be of either pane.
func TestClaudePanesStartedTogetherDoNotGuess(t *testing.T) {
	teststate.Lock(t)
	c := newClaudePair(t)
	c.conversation("either-session")
	for range 3 { // stays so, whichever pane is looked at first
		c.s.observePaneSession(c.second)
		c.want("", "")
		c.s.observePaneSession(c.first)
		c.want("", "")
	}
	c.processRecord(c.second, "either-session")
	c.processRecord(c.first, "other-session")
	c.s.observeAgentSessions()
	c.want("other-session", "either-session")
}

// An older server recorded the neighbour's id and never looked again.
func TestClaudeSessionIsCorrectedWhenItsOwnRecordAppears(t *testing.T) {
	teststate.Lock(t)
	c := newClaudePair(t)
	c.processRecord(c.first, "first-session")
	c.conversation("first-session")
	c.s.observeAgentSessions()
	wrong := tui.AgentRecord{Agent: "claude", Kind: "id", Value: "first-session", Title: "task", Source: "observed:file"}
	c.s.app.RecordSession(c.second, wrong)
	c.s.ledgerPut(c.second, wrong)
	c.s.observedStart[c.second] = c.start(c.second)

	c.s.observeAgentSessions() // no record of its own yet: only known to be wrong
	c.want("first-session", "")
	if file, ledger := c.saved(c.second); file != "" || ledger != "" {
		t.Fatalf("the neighbour's session is still saved: %q %q", file, ledger)
	}

	c.s.app.RecordSession(c.second, wrong)
	c.s.ledgerPut(c.second, wrong)
	c.s.observedStart[c.second] = c.start(c.second)
	c.processRecord(c.second, "second-session")
	var log strings.Builder
	defer func(w io.Writer) { claudeSessionLog = w }(claudeSessionLog)
	claudeSessionLog = &log
	for range 3 {
		c.s.observeAgentSessions()
	}
	c.want("first-session", "second-session")
	if want := fmt.Sprintf("ikesu: %s: Claude session first-session -> second-session (Claude's own record)\n", fmtPaneID(c.second)); log.String() != want {
		t.Fatalf("log = %q, want %q", log.String(), want)
	}
	if file, ledger := c.saved(c.second); file != "second-session" || ledger != "second-session" {
		t.Fatalf("saved session = %q, %q", file, ledger)
	}
	if rec, _ := c.s.app.SessionRecord(c.second); rec.Title != "task" {
		t.Fatalf("title lost: %+v", rec)
	}
}

// Sessions that are known stay as they are while nothing says otherwise.
func TestClaudeKnownSessionIsKept(t *testing.T) {
	teststate.Lock(t)
	t.Run("resumed", func(t *testing.T) {
		c := newClaudePair(t, "--resume", "resumed-session")
		c.conversation("second-session")
		c.processRecord(c.second, "second-session")
		for range 3 {
			c.s.observeAgentSessions()
			c.want("resumed-session", "second-session")
		}
		c.processRecord(c.first, "resumed-session")
		c.s.observeAgentSessions()
		c.want("resumed-session", "second-session")
	})
	t.Run("the same conversation resumed twice", func(t *testing.T) {
		c := newClaudePair(t, "--resume", "second-session")
		c.processRecord(c.second, "second-session")
		for range 3 {
			c.s.observeAgentSessions()
			c.want("second-session", "second-session")
		}
	})
	t.Run("resumed next to an unidentified neighbour", func(t *testing.T) {
		c := newClaudePair(t, "--resume", "resumed-session")
		c.conversation("new-session")
		c.s.observeAgentSessions()
		if got := c.value(c.first); got != "resumed-session" {
			t.Fatalf("resumed pane took %q", got)
		}
	})
	t.Run("cleared, by its process record", func(t *testing.T) {
		c := newClaudePair(t)
		c.processRecord(c.first, "before-clear")
		c.processRecord(c.second, "second-session")
		c.s.observeAgentSessions()
		c.want("before-clear", "second-session")
		c.processRecord(c.first, "after-clear")
		c.conversation("after-clear")
		for range 3 {
			c.s.observeAgentSessions()
			c.want("after-clear", "second-session")
		}
		// Claude is replacing the file, or it is gone for a moment.
		c.write(c.recordPath(c.first), []byte(`{"pid":`))
		c.s.observeAgentSessions()
		c.want("after-clear", "second-session")
		if err := os.Remove(c.recordPath(c.first)); err != nil {
			t.Fatal(err)
		}
		c.s.observeAgentSessions()
		c.want("after-clear", "second-session")
	})
	t.Run("cleared, by a report", func(t *testing.T) {
		c := newClaudePair(t)
		c.processRecord(c.first, "before-clear")
		c.s.observeAgentSessions()
		id := "after-clear"
		if resp := c.s.paneReportAgent("test", api.PaneReportAgentParams{PaneID: fmtPaneID(c.first), Agent: "claude", Source: "test", SessionID: &id}); resp.Err != nil {
			t.Fatal(resp.Err)
		}
		c.conversation("before-clear")
		for range 3 {
			c.s.observeAgentSessions()
			if got := c.value(c.first); got != "after-clear" {
				t.Fatalf("reported session became %q", got)
			}
		}
	})
}

// A pane alone in its folder still finds its session without a process record.
func TestClaudeGuessStillWorksForASinglePane(t *testing.T) {
	teststate.Lock(t)
	c := newClaudePair(t)
	c.processRecord(c.second, "second-session")
	c.conversation("first-session")
	c.s.observeAgentSessions()
	c.want("first-session", "second-session")
}

// A space closed by an older server holds the neighbour's id.
func TestClosedSpaceGivesBackTheSessionOfALivePane(t *testing.T) {
	teststate.Lock(t)
	c := newClaudePair(t)
	c.processRecord(c.first, "first-session")
	c.processRecord(c.second, "second-session")
	closed := func(pane int, id, how string, at time.Time) closedSpaceEntry {
		return closedSpaceEntry{ID: fmt.Sprint("entry-", pane), ClosedAt: at, Reason: "closed", Workspace: session.Workspace{Cwd: "/", Tabs: []session.Tab{{Panes: []session.Pane{
			{ID: pane, Agent: "claude", SessionKind: "id", SessionID: id, SessionStartSource: how},
		}}}}}
	}
	now := time.Now().Add(time.Second)
	c.s.closedSpaces.loaded = true
	c.s.closedSpaces.entries = []closedSpaceEntry{
		closed(91, "first-session", "", now),
		closed(92, "own-session", "", now),
		closed(93, "first-session", "resume", now),              // opened on purpose
		closed(94, "first-session", "", now.Add(-24*time.Hour)), // its own, continued in the live pane later
		closed(95, "first-session", "", now),
	}
	c.s.closedSpaces.entries[4].OwnSessions = true // written by this version
	c.s.observeAgentSessions()
	c.s.flushClosedSpaces()
	data, err := os.ReadFile(closedSpacesPath(c.s.dir))
	if err != nil {
		t.Fatal(err)
	}
	var kept []closedSpaceEntry
	if err := json.Unmarshal(data, &kept); err != nil {
		t.Fatal(err)
	}
	var got []string
	for _, e := range kept {
		got = append(got, e.Workspace.Tabs[0].Panes[0].SessionID)
	}
	if want := ",own-session,first-session,first-session,first-session"; strings.Join(got, ",") != want {
		t.Fatalf("closed sessions = %q, want %q", strings.Join(got, ","), want)
	}
}
