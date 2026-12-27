package server

import (
	"cmp"
	"fmt"
	"io"
	"os"

	"github.com/kazuph/ikesu/internal/platform"
	"github.com/kazuph/ikesu/internal/session"
	"github.com/kazuph/ikesu/internal/tui"
)

// observeClaude looks at the pane's Claude; see session.SelectClaudeSession.
func (o *sessionObservation) observeClaude(job platform.ForegroundJob) {
	previous := ""
	if o.hasRecord && o.record.Agent == "claude" {
		previous = o.record.Value
	}
	id, source, update := session.SelectClaudeSession(o.start, job, o.pane.SessionEnvironment(), previous, o.previousStart.Equal(o.start))
	if !update {
		return
	}
	o.found = true
	if id == "" {
		o.result = tui.AgentRecord{Agent: "claude", Title: o.record.Title, Source: source}
		return
	}
	o.result = observedSessionRecord("claude", id, o.record.Title, job)
	o.result.Source = source
}

// observeClaudeSessions is observeAgentSessions for the Claude panes only, which
// are cheap to ask. Call on the app loop.
func (s *Server) observeClaudeSessions() {
	for _, ws := range s.app.State().Workspaces {
		for _, tab := range ws.Tabs {
			for _, pid := range tab.Layout.Order() {
				if pane := s.sup.Get(pid); pane != nil && pane.Snapshot().ScreenAgent() == "claude" {
					s.observePaneSession(pid)
				}
			}
		}
	}
}

// claudeSessionIsLive reports whether a pane is in the session now, so that a
// closed space does not open it a second time: a server before 0.4.433 may have
// given it to the closed pane by mistake. Call after
// observeClaudeSessions.
func (s *Server) claudeSessionIsLive(id string) bool {
	for pid, rec := range s.app.SessionRecords() {
		if rec.Agent != "claude" || rec.Value != id {
			continue
		}
		if pane := s.sup.Get(pid); pane != nil && pane.Snapshot().ScreenAgent() == "claude" {
			return true
		}
	}
	return false
}

// claudeSessionLog is replaced only by tests.
var claudeSessionLog io.Writer = os.Stderr

func logClaudeSession(pid int, from string, to tui.AgentRecord) {
	fmt.Fprintf(claudeSessionLog, "ikesu: %s: Claude session %s -> %s (%s)\n", fmtPaneID(pid), from, cmp.Or(to.Value, "none"), to.Source)
}
