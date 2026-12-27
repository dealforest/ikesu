package server

import (
	"fmt"
	"io"
	"os"
	"time"

	"github.com/kazuph/ikesu/internal/platform"
	"github.com/kazuph/ikesu/internal/session"
	"github.com/kazuph/ikesu/internal/tui"
)

// Two Claude panes in one folder must not end up with one session because the
// second was looked at before it had said which session it is in. A session is
// either in Claude's own record of the process, or a guess that nobody else
// claims; otherwise the pane has none.

const (
	claudeRecordSource = "observed:file"
	// claudeGuessSource: the only conversation in the folder near the start of
	// the process. Servers before 0.4.434 called this claudeRecordSource too.
	claudeGuessSource = "observed:file-guess"
	claudeNoneSource  = "observed:claude-undetermined"
)

// claudeGuessWindow is how far apart two processes can have started and still
// both be near the start of one conversation.
const claudeGuessWindow = 4 * time.Minute

// observeClaude looks at the pane's Claude off the app loop. It reports whether
// this settles the observation; otherwise the command line is the last resort.
// What is recorded for this process is looked at again each time: the process
// may write its own record later, and it moves to another session on /clear.
func (o *sessionObservation) observeClaude(job platform.ForegroundJob) bool {
	env := o.pane.SessionEnvironment()
	id, evidence := session.ObserveClaudeSession(o.snapshot.Cwd, o.start, job, env)
	rec := o.record
	same := o.hasRecord && rec.Agent == "claude" && rec.Value != "" && o.previousStart.Equal(o.start)
	switch evidence {
	case session.ClaudeRecorded:
		o.recorded = id
		_, o.resumed = session.ObserveCmdline(job)
		if same && rec.Value == id && rec.Source != claudeGuessSource {
			return true
		}
		o.result, o.found = observedSessionRecord("claude", id, rec.Title, job), true
		return true
	case session.ClaudeGuessed:
		if !same {
			o.result, o.found = observedSessionRecord("claude", id, rec.Title, job), true
			o.result.Source = claudeGuessSource
		}
		return true
	case session.ClaudeUnreadable:
		return same
	case session.ClaudeUndetermined:
	}
	if !same {
		return false
	}
	// What was read from the process's own record stays when that record is gone,
	// but then no other process can be in the session.
	guess := rec.Source == claudeGuessSource || rec.Source == claudeRecordSource
	if guess && rec.SessionStartSource != "resume" && session.ClaudeSessionRunsElsewhere(rec.Value, job, env) {
		o.result, o.found = undeterminedClaude(rec), true
	}
	return true
}

func undeterminedClaude(rec tui.AgentRecord) tui.AgentRecord {
	return tui.AgentRecord{Agent: "claude", Title: rec.Title, Source: claudeNoneSource}
}

// settleClaudeSession compares the found session with the other panes and
// reports whether to record it. Call on the app loop.
func (s *Server) settleClaudeSession(o sessionObservation) bool {
	guessed := o.result.Source == claudeGuessSource
	claimed := false
	for pid, other := range s.app.SessionRecords() {
		if pid == o.pid || other.Agent != "claude" || other.Value != o.result.Value || other.Value == "" {
			continue
		}
		claimed = true
		if other.Source == claudeGuessSource {
			s.withdrawClaudeSession(pid, other, "another pane may be in it")
		}
	}
	if guessed && (claimed || s.sessionIDTaken(o.pid, "claude", o.result.Value) || s.anotherClaudeMayBeIn(o)) {
		if o.hasRecord && o.record.Value != "" {
			s.withdrawClaudeSession(o.pid, o.record, "a new process runs in the pane")
		}
		return false
	}
	if o.hasRecord && o.record.Agent == "claude" && o.record.Value != "" && o.record.Value != o.result.Value && o.previousStart.Equal(o.start) {
		if o.result.Value == "" {
			logClaudeSession(o.pid, o.record.Value, "none", "another process is in it")
		} else {
			logClaudeSession(o.pid, o.record.Value, o.result.Value, "Claude's own record")
		}
	}
	return true
}

// anotherClaudeMayBeIn reports whether another pane runs a Claude in the same
// folder that started about when this one did and has not said its session.
func (s *Server) anotherClaudeMayBeIn(o sessionObservation) bool {
	for _, ws := range s.app.State().Workspaces {
		for _, tab := range ws.Tabs {
			for _, pid := range tab.Layout.Order() {
				pane := s.sup.Get(pid)
				if pid == o.pid || pane == nil {
					continue
				}
				snapshot := pane.Snapshot()
				if snapshot.Dead || snapshot.ScreenAgent() != "claude" || snapshot.Cwd != o.snapshot.Cwd {
					continue
				}
				if rec, ok := s.app.SessionRecord(pid); ok && rec.Value != "" && rec.Source != claudeGuessSource {
					continue
				}
				job := pane.ForegroundJob()
				start, ok := session.ProcessStart(job)
				if ok && start.Sub(o.start).Abs() > claudeGuessWindow {
					continue
				}
				if ok {
					if _, evidence := session.ObserveClaudeSession(snapshot.Cwd, start, job, pane.SessionEnvironment()); evidence == session.ClaudeRecorded {
						continue // its session is another one, or the guess had been refused
					}
				}
				return true
			}
		}
	}
	return false
}

func (s *Server) withdrawClaudeSession(pid int, rec tui.AgentRecord, why string) {
	logClaudeSession(pid, rec.Value, "none", why)
	s.app.RecordSession(pid, undeterminedClaude(rec))
	s.ledgerDel(pid)
}

// takeBackClosedClaudeSession removes, from the closed spaces, the session this
// pane's process was already in when the space was closed: a closed pane that
// had not resumed it can only have been given it by mistake. Only a server
// before 0.4.434 has written such an entry.
func (s *Server) takeBackClosedClaudeSession(o sessionObservation) {
	if o.recorded == "" || o.resumed || s.sup.Get(o.pid) != o.pane {
		return
	}
	changed := false
	for ei := range s.closedSpaceEntries() {
		entry := &s.closedSpaces.entries[ei]
		if entry.OwnSessions || !o.start.Before(entry.ClosedAt) {
			continue
		}
		for ti := range entry.Workspace.Tabs {
			panes := entry.Workspace.Tabs[ti].Panes
			for pi := range panes {
				p := &panes[pi]
				if p.Agent != "claude" || p.SessionKind != "id" || p.SessionID != o.recorded || p.SessionStartSource == "resume" {
					continue
				}
				logClaudeSession(p.ID, p.SessionID, "none", "closed space; "+fmtPaneID(o.pid)+" was in it")
				p.SessionID, p.SessionKind = "", ""
				changed = true
			}
		}
	}
	if changed {
		s.persistClosedSpaces()
	}
}

// claudeSessionLog is replaced only by tests.
var claudeSessionLog io.Writer = os.Stderr

func logClaudeSession(pid int, from, to, why string) {
	fmt.Fprintf(claudeSessionLog, "ikesu: %s: Claude session %s -> %s (%s)\n", fmtPaneID(pid), from, to, why)
}
