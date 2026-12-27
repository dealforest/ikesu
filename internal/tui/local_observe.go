package tui

import (
	"github.com/kazuph/ikesu/internal/platform"
	"github.com/kazuph/ikesu/internal/session"
	"strings"
	"time"
)

func (a *App) observeLocalSessions() {
	a.applyLocalAgyObservations()
	if a.localObservedStart == nil {
		a.localObservedStart = map[int]time.Time{}
	}
	for _, ws := range a.st.Workspaces {
		for _, tab := range ws.Tabs {
			for _, pid := range tab.Layout.Order() {
				rp := a.sup.Get(pid)
				if rp == nil {
					continue
				}
				snap := rp.Snapshot()
				agent := snap.ScreenAgent()
				if agent == "" {
					continue
				}
				rec, hasRec := a.SessionRecord(pid)
				if agent != "agy" && hasRec && rec.Value != "" && strings.HasPrefix(rec.Source, "report:") {
					continue
				}
				if hasRec && rec.Agent == "codex" && rec.Kind == "id" && a.codexSessionInOtherPane(pid, rec.Value) {
					delete(a.localObservedStart, pid)
				}
				if agent == "agy" {
					a.queueLocalAgyObservation(pid, rp, snap, rec, hasRec)
					continue
				}
				job := rp.ForegroundJob()
				start, hasStart := session.ProcessStart(job)
				same := hasStart && hasRec && rec.Value != "" && a.localObservedStart[pid].Equal(start)
				if agent == "claude" && hasStart {
					a.observeLocalClaude(pid, rec, same, start, job)
					continue
				}
				if same {
					continue
				}
				if agent == "codex" {
					if id, found := session.ObserveCmdline(job); found {
						if !a.codexSessionInOtherPane(pid, id) {
							a.RecordSession(pid, AgentRecord{Agent: agent, Kind: "id", Value: id, Title: rec.Title, Source: "observed:cmdline"})
							if hasStart {
								a.localObservedStart[pid] = start
							}
						}
						continue
					}
				}
				if hasStart {
					if id, found := session.ObserveProcessSession(agent, snap.Cwd, start, job, rp.SessionEnvironment()); found {
						if agent == "codex" && a.codexSessionInOtherPane(pid, id) {
							continue
						}
						a.RecordSession(pid, AgentRecord{Agent: agent, Kind: "id", Value: id, Title: rec.Title, Source: "observed:file"})
						a.localObservedStart[pid] = start
						continue
					}
				}
				if hasRec && rec.Value != "" {
					continue
				}
				if id, found := session.ObserveCmdline(job); found {
					a.RecordSession(pid, AgentRecord{Agent: agent, Kind: "id", Value: id, Title: rec.Title, Source: "observed:cmdline"})
					if hasStart {
						a.localObservedStart[pid] = start
					}
				}
			}
		}
	}
}

// observeLocalClaude follows the rules of the server (claude_session_owner.go
// there) for the few panes of a client without one: a guess needs the pane to
// be the only Claude in its folder.
func (a *App) observeLocalClaude(pid int, rec AgentRecord, same bool, start time.Time, job platform.ForegroundJob) {
	const guess = "observed:file-guess"
	pane := a.sup.Get(pid)
	cwd, env := pane.Snapshot().Cwd, pane.SessionEnvironment()
	known := rec.Agent == "claude" && rec.Value != ""
	id, evidence := session.RecordedClaudeSession(cwd, start, job, env)
	source := "observed:process-record"
	switch {
	case evidence == session.ClaudeRecorded:
	case same && (rec.Source != guess || evidence == session.ClaudeUnreadable), known && !same && !session.ClaudeRuns(job):
		return
	case evidence == session.ClaudeUndetermined:
		if resumed, ok := session.ObserveCmdline(job); ok {
			id, source = resumed, "observed:cmdline"
		} else if !a.anotherClaudeIn(pid, cwd) {
			id, _ = session.ObserveClaudeSession(cwd, start, job, env)
			source = guess
		}
	}
	switch {
	case id == "" && known:
		a.RecordSession(pid, AgentRecord{Agent: "claude", Title: rec.Title, Source: "observed:claude-undetermined"})
	case id != "" && (!same || rec.Value != id || rec.Source != source):
		a.RecordSession(pid, AgentRecord{Agent: "claude", Kind: "id", Value: id, Title: rec.Title, Source: source})
		a.localObservedStart[pid] = start
	}
}

func (a *App) anotherClaudeIn(pid int, cwd string) bool {
	for _, ws := range a.st.Workspaces {
		for _, tab := range ws.Tabs {
			for _, other := range tab.Layout.Order() {
				if pane := a.sup.Get(other); other != pid && pane != nil {
					if snap := pane.Snapshot(); !snap.Dead && snap.ScreenAgent() == "claude" && snap.Cwd == cwd {
						return true
					}
				}
			}
		}
	}
	return false
}

func (a *App) codexSessionInOtherPane(pid int, id string) bool {
	for otherPID, rec := range a.SessionRecords() {
		if otherPID != pid && rec.Agent == "codex" && rec.Kind == "id" && rec.Value == id {
			return true
		}
	}
	return false
}
