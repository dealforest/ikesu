package tui

import (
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
					// Claude may write the record of its process later, and
					// moves to another session on /clear.
					id, evidence := session.ObserveClaudeSession(snap.Cwd, start, job, rp.SessionEnvironment())
					if evidence == session.ClaudeRecorded && (!same || rec.Value != id) || evidence == session.ClaudeGuessed && !same && !a.sessionInOtherPane(pid, "claude", id) {
						a.RecordSession(pid, AgentRecord{Agent: agent, Kind: "id", Value: id, Title: rec.Title, Source: "observed:file"})
						a.localObservedStart[pid] = start
						continue
					}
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
				if hasStart && agent != "claude" {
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

func (a *App) codexSessionInOtherPane(pid int, id string) bool {
	return a.sessionInOtherPane(pid, "codex", id)
}

func (a *App) sessionInOtherPane(pid int, agent, id string) bool {
	for otherPID, rec := range a.SessionRecords() {
		if otherPID != pid && rec.Agent == agent && rec.Kind == "id" && rec.Value == id {
			return true
		}
	}
	return false
}
