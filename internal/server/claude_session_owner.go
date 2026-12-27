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
	// claudeRecordSource: Claude's own record of the process.
	claudeRecordSource = "observed:process-record"
	// claudeGuessSource: the only conversation in the folder near the start of
	// the process.
	claudeGuessSource = "observed:file-guess"
	// claudeOldSource is either of the two, recorded by a server before 0.4.434.
	claudeOldSource  = "observed:file"
	claudeNoneSource = "observed:claude-undetermined"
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
	rec := o.record
	known := o.hasRecord && rec.Agent == "claude" && rec.Value != ""
	same := known && o.previousStart.Equal(o.start)
	id, evidence := session.RecordedClaudeSession(o.snapshot.Cwd, o.start, job, env)
	if evidence == session.ClaudeRecorded {
		if !same || rec.Value != id || rec.Source == claudeGuessSource || rec.Source == claudeOldSource {
			o.setClaude(id, claudeRecordSource, job)
		}
		return true
	}
	if same {
		if evidence == session.ClaudeUndetermined && o.claudeGuessIsWrong(job, env) {
			o.result, o.found = undeterminedClaude(rec), true
		}
		return true
	}
	runs := session.ClaudeRuns(job)
	if evidence == session.ClaudeUndetermined && (runs || !known) {
		if resumed, ok := session.ObserveCmdline(job); ok {
			o.setClaude(resumed, "observed:cmdline", job)
			return true
		}
		if id, evidence = session.ObserveClaudeSession(o.snapshot.Cwd, o.start, job, env); evidence == session.ClaudeGuessed {
			o.setClaude(id, claudeGuessSource, job)
			return true
		}
	}
	// What is recorded is of an earlier process in the pane. It stays while only
	// a shell runs there, so that it can be resumed.
	if known && runs {
		if resumed, ok := session.ObserveCmdline(job); ok {
			o.setClaude(resumed, "observed:cmdline", job)
		} else {
			o.result, o.found = undeterminedClaude(rec), true
		}
		return true
	}
	return false
}

func (o *sessionObservation) setClaude(id, source string, job platform.ForegroundJob) {
	o.result, o.found = observedSessionRecord("claude", id, o.record.Title, job), true
	o.result.Source = source
}

// claudeGuessIsWrong looks once more at a session that was not read from
// Claude's own record. A guess has to stay the only candidate. What an older
// server found may have been read from that record: it is only wrong when
// another process says that it is in the session.
func (o *sessionObservation) claudeGuessIsWrong(job platform.ForegroundJob, env []string) bool {
	switch {
	case o.record.Source == claudeGuessSource:
		id, evidence := session.ObserveClaudeSession(o.snapshot.Cwd, o.start, job, env)
		return evidence == session.ClaudeUndetermined || evidence == session.ClaudeGuessed && id != o.record.Value
	case o.record.Source == claudeOldSource && o.record.SessionStartSource != "resume":
		return session.ClaudeSessionRunsElsewhere(o.record.Value, job, env)
	}
	return false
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
	if o.hasRecord && o.record.Agent == "claude" && o.record.Value != "" && o.record.Value != o.result.Value {
		if !o.previousStart.Equal(o.start) {
			if o.result.Value == "" {
				logClaudeSession(o.pid, o.record.Value, "none", "a new process runs in the pane")
			}
		} else if o.result.Value == "" {
			logClaudeSession(o.pid, o.record.Value, "none", "it was a guess, and others may be in it")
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
					if _, evidence := session.RecordedClaudeSession(snapshot.Cwd, start, job, pane.SessionEnvironment()); evidence == session.ClaudeRecorded {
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

// claudeSessionIsLive reports whether a pane is in the session now, so that a
// closed space does not open it a second time: a server before 0.4.434 may have
// given it to the closed pane by mistake.
func (s *Server) claudeSessionIsLive(id string) bool {
	for pid, rec := range s.app.SessionRecords() {
		if rec.Agent != "claude" || rec.Value != id {
			continue
		}
		if pane := s.sup.Get(pid); pane != nil && pane.AgentRunningForRestore("claude") {
			return true
		}
	}
	return false
}

// claudeSessionLog is replaced only by tests.
var claudeSessionLog io.Writer = os.Stderr

func logClaudeSession(pid int, from, to, why string) {
	fmt.Fprintf(claudeSessionLog, "ikesu: %s: Claude session %s -> %s (%s)\n", fmtPaneID(pid), from, to, why)
}
