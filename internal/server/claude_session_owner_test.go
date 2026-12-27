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
	return newClaudePairNamed(t, false, firstArgs...)
}

// With node the first pane runs Claude the way npm installs it.
func newClaudePairNamed(t *testing.T, node bool, firstArgs ...string) *claudePair {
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
	script := filepath.Join(home, "claude")
	if err := os.WriteFile(script, []byte("read line\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	name := "claude"
	if node {
		name = "node"
	}
	program := filepath.Join(home, "bin", name) // the shell, under the name of the agent
	if err := os.MkdirAll(filepath.Dir(program), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("/bin/sh", program); err != nil {
		t.Fatal(err)
	}
	argv := append([]string{program, script}, firstArgs...)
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
	s.observedStart = map[int]time.Time{}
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
func TestClaudePanesStartedTogetherHaveNoSession(t *testing.T) {
	teststate.Lock(t)
	c := newClaudePair(t)
	c.conversation("either-session")
	for range 2 {
		c.s.observeAgentSessions()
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

	c.processRecord(c.second, "second-session")
	var log strings.Builder
	defer func(w io.Writer) { claudeSessionLog = w }(claudeSessionLog)
	claudeSessionLog = &log
	for range 3 {
		c.s.observeAgentSessions()
	}
	c.want("first-session", "second-session")
	if want := fmt.Sprintf("ikesu: %s: Claude session first-session -> second-session (observed:file)\n", fmtPaneID(c.second)); log.String() != want {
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
	t.Run("resumed the conversation that began just now", func(t *testing.T) {
		c := newClaudePair(t, "--resume", "new-session")
		c.conversation("new-session")
		for range 3 {
			c.s.observeAgentSessions()
			c.want("new-session", "")
		}
	})
	t.Run("read from its record, next to a half written one", func(t *testing.T) {
		c := newClaudePair(t)
		c.processRecord(c.first, "first-session")
		c.processRecord(c.second, "second-session")
		c.s.observeAgentSessions()
		if err := os.Remove(c.recordPath(c.first)); err != nil {
			t.Fatal(err)
		}
		c.write(c.recordPath(c.second), []byte(`{"pid":`))
		c.s.observeAgentSessions()
		c.want("first-session", "second-session")
	})
	t.Run("read from its record, then continued in the other pane too", func(t *testing.T) {
		c := newClaudePair(t)
		c.processRecord(c.first, "first-session")
		c.s.observeAgentSessions()
		if err := os.Remove(c.recordPath(c.first)); err != nil {
			t.Fatal(err)
		}
		c.processRecord(c.second, "first-session")
		for range 2 {
			c.s.observeAgentSessions()
			c.want("first-session", "first-session")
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

// The session of the process that ran in the pane before is not the one of the
// Claude started there now.
func TestClaudeStartedAgainInThePaneLosesTheOldSession(t *testing.T) {
	teststate.Lock(t)
	for _, test := range []struct {
		name string
		args []string
		node bool
		pid  func(*claudePair) int
		want string
	}{
		{name: "new", want: ""},
		{name: "resumed", args: []string{"--resume", "resumed-session"}, want: "resumed-session"},
		{name: "forked", args: []string{"--resume", "old-session", "--fork-session"}, want: ""},
		{name: "forked from the pane's own session", args: []string{"--resume", "near-session", "--fork-session"}, want: ""},
		{name: "through node", node: true, want: ""},
		{name: "resumed through node", node: true, args: []string{"--resume", "resumed-session"}, want: "resumed-session"},
		{name: "only a shell runs", pid: func(c *claudePair) int { return c.second }, want: "old-session"},
	} {
		t.Run(test.name, func(t *testing.T) {
			c := newClaudePairNamed(t, test.node, test.args...)
			c.conversation("near-session")
			pid := c.first
			if test.pid != nil {
				pid = test.pid(c)
			}
			old := tui.AgentRecord{Agent: "claude", Kind: "id", Value: "old-session", Source: "observed:file"}
			c.s.app.RecordSession(pid, old)
			c.s.ledgerPut(pid, old)
			c.s.observedStart[pid] = c.start(pid).Add(-time.Hour)
			for range 2 {
				c.s.observeAgentSessions()
				if got := c.value(pid); got != test.want {
					t.Fatalf("session = %q, want %q", got, test.want)
				}
			}
			if file, ledger := c.saved(pid); file != test.want || ledger != test.want {
				t.Fatalf("saved %q, %q, want %q", file, ledger, test.want)
			}
		})
	}
}

// A space closed right after the server was replaced: what the older server
// recorded is looked at once more while the process still runs.
func TestClosingASpaceAsksClaudeOnceMore(t *testing.T) {
	teststate.Lock(t)
	c := newClaudePair(t)
	c.s.app.RecordSession(c.first, tui.AgentRecord{Agent: "claude", Kind: "id", Value: "second-session", Source: "observed:file"})
	c.s.observedStart[c.first] = c.start(c.first)
	c.processRecord(c.first, "first-session")
	c.processRecord(c.second, "second-session") // nothing is recorded for this pane yet
	f := c.s.app.State().Snapshot()
	c.s.recordClosedSpace(f.Workspaces[0], "label", "closed")
	got := map[int]string{}
	for _, p := range c.s.closedSpaceEntries()[0].Workspace.Tabs[0].Panes {
		got[p.ID] = p.SessionID
	}
	if got[c.first] != "first-session" || got[c.second] != "second-session" {
		t.Fatalf("closed sessions = %v", got)
	}
}

// An older server may have given a closed pane the session of a pane that is
// still open. Nothing in the record tells, so it is kept, but not opened twice.
func TestReopenedSpaceDoesNotOpenALiveSessionAgain(t *testing.T) {
	teststate.Lock(t)
	for _, test := range []struct{ closed, want string }{{"first-session", ""}, {"before-clear", "before-clear"}, {"own-session", "own-session"}} {
		t.Run(test.closed, func(t *testing.T) {
			c := newClaudePair(t)
			c.processRecord(c.first, "before-clear")
			c.s.observeAgentSessions()
			c.processRecord(c.first, "first-session")
			cwd := c.cwd(c.first)
			f := c.s.app.State().Snapshot()
			ws := f.Workspaces[0]
			ws.ID, ws.Cwd = 91, cwd
			ws.Tabs = ws.Tabs[:1]
			ws.Tabs[0].ID = 91
			ws.Tabs[0].Layout = &session.Node{Leaf: 91}
			ws.Tabs[0].Order, ws.Tabs[0].Focused = []int{91}, 91
			ws.Tabs[0].Panes = []session.Pane{{ID: 91, Cwd: cwd, Agent: "claude", SessionKind: "id", SessionID: test.closed}}
			c.s.closedSpaces.loaded = true
			c.s.closedSpaces.entries = []closedSpaceEntry{{ID: "entry", ClosedAt: time.Now(), Reason: "closed", Workspace: ws}}
			index, err := c.s.reopenClosedSpace("entry")
			if err != nil {
				t.Fatal(err)
			}
			pid := c.s.app.State().Workspaces[index].Tabs[0].Layout.PaneIDs()[0]
			if got := c.value(pid); got != test.want {
				t.Fatalf("reopened session = %q, want %q", got, test.want)
			}
			if got := c.value(c.first); got != "first-session" {
				t.Fatalf("live session = %q", got)
			}
		})
	}
}

// The agent listings name the same session as the pane listing: "agent list"
// says so when a pane has none.
func TestAgentListingsNameTheSession(t *testing.T) {
	c := newClaudePair(t)
	c.s.app.RecordSession(c.first, tui.AgentRecord{Agent: "claude", Kind: "id", Value: "known", Source: "observed:file"})

	var list api.AgentListResult
	if err := json.Unmarshal(c.s.agentList("test").Result, &list); err != nil {
		t.Fatal(err)
	}
	if len(list.Agents) != 2 {
		t.Fatalf("listed %+v", list.Agents)
	}
	for _, listed := range list.Agents {
		var got api.AgentInfoResult
		if err := json.Unmarshal(c.s.agentGet("test", listed.PaneID).Result, &got); err != nil {
			t.Fatal(err)
		}
		for name, session := range map[string]*api.AgentSessionInfo{"agent.list": listed.AgentSession, "agent.get": got.Agent.AgentSession} {
			if listed.PaneID == fmtPaneID(c.first) {
				if session == nil || session.Agent != "claude" || session.Kind != "id" || session.Value != "known" || session.Source != "observed:file" {
					t.Errorf("%s: %s has session %+v", name, listed.PaneID, session)
				}
			} else if session != nil {
				t.Errorf("%s: %s has session %+v, want none", name, listed.PaneID, session)
			}
		}
	}
}
