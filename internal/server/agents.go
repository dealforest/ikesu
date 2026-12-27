package server

import (
	"context"
	"errors"
	"fmt"
	"time"

	uv "github.com/charmbracelet/ultraviolet"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/runtime"
	"github.com/kazuph/ikesu/internal/tui"
)

// agentInfoAt builds the AgentInfo view for a pane. Name is the manual
// label (pane rename / agent rename); Agent is the detected or reported
// agent kind (claude, codex, ...). ikesu has no global/short pane id split:
// all id fields carry the public pN id.
func (s *Server) agentInfoAt(pid, wsIdx, tabIdx int) api.AgentInfo {
	st := s.app.State()
	ws := st.Workspaces[wsIdx]
	tab := ws.Tabs[tabIdx]

	// Explicit reads observe processes before entering the loop
	// (pollRequestProcesses); here the published observation is used.
	var sn runtime.Snapshot
	if p := s.sup.Get(pid); p != nil {
		sn = p.Snapshot()
	}
	agent := sn.AgentID
	if rep, _, ok := s.app.Reported(pid); ok && rep != "" {
		agent = rep
	}
	name := st.PaneLabels[pid]
	display := name
	if display == "" {
		display = agent
	}
	cwd := sn.Cwd
	if cwd == "" {
		cwd = ws.Cwd
	}
	status := s.app.PaneStatusKey(pid)
	pending, ready := s.agentReadiness(pid, agent, api.AgentStatus(status), sn.Dead)
	paneID := fmtPaneID(pid)
	return api.AgentInfo{
		TerminalID:     paneID,
		AgentSession:   s.agentSessionInfo(pid),
		AgentStatus:    api.AgentStatus(status),
		WorkspaceID:    fmtWorkspaceID(ws.ID),
		TabID:          fmtTabID(ws.ID, tab.ID),
		ShortPaneID:    paneID,
		GlobalPaneID:   paneID,
		GlobalPaneNum:  pid,
		PaneID:         paneID,
		Focused:        wsIdx == st.Active && ws.ActiveTab == tabIdx && tab.Layout.Focused() == pid,
		Revision:       sn.Revision,
		StateChangeSeq: s.app.AgentStateChangeSeq(pid),
		Name:           optString(name),
		Agent:          optString(agent),
		DisplayAgent:   optString(display),
		Cwd:            optString(cwd),
		ForegroundCwd:  optString(sn.Cwd),
		TerminalTitle:  optString(sn.OSCTitle),
		InteractiveRdy: ready,
		LaunchPending:  pending,
	}
}

// agentList returns infos for panes that host an agent.
func (s *Server) agentList(id string) api.Response {
	out := api.AgentListResult{Type: "agent_list", Agents: []api.AgentInfo{}}
	s.eachPane(func(pid, wsIdx, tabIdx int) {
		if s.isAgentPane(pid) {
			out.Agents = append(out.Agents, s.agentInfoAt(pid, wsIdx, tabIdx))
		}
	})
	return api.Success(id, out)
}

// agentGet resolves a target (pane id or agent name) to its info.
func (s *Server) agentGet(id, target string) api.Response {
	t, err := s.resolveTarget(target, true)
	if err != nil {
		return api.Failure(id, err.Code, err.Message)
	}
	return api.Success(id, api.AgentInfoResult{
		Type:  "agent_info",
		Agent: s.agentInfoAt(t.pid, t.wsIdx, t.tabIdx),
	})
}

// agentFocus moves focus to the resolved agent pane.
func (s *Server) agentFocus(id, target string) api.Response {
	t, err := s.resolveTarget(target, true)
	if err != nil {
		return api.Failure(id, err.Code, err.Message)
	}
	st := s.app.State()
	if t.wsIdx != st.Active {
		_ = s.app.ExecCmd(model.CmdSelectWorkspace{Index: t.wsIdx})
	}
	ws := st.Workspaces[t.wsIdx]
	if ws.ActiveTab != t.tabIdx {
		_ = s.app.ExecCmd(model.CmdSelectTab{Workspace: t.wsIdx, Tab: t.tabIdx})
	}
	_ = s.app.ExecCmd(model.CmdFocusPane{Pane: t.pid})
	return api.Success(id, api.AgentInfoResult{
		Type:  "agent_info",
		Agent: s.agentInfoAt(t.pid, t.wsIdx, t.tabIdx),
	})
}

// agentRename sets (or clears, when name is null) the pane label — the
// pane's mailbox name, mirroring herdr's agent_name/manual_label pair.
func (s *Server) agentRename(id string, p api.AgentRenameParams) api.Response {
	t, err := s.resolveTarget(p.Target, true)
	if err != nil {
		return api.Failure(id, err.Code, err.Message)
	}
	name := ""
	if p.Name != nil {
		name = *p.Name
	}
	if err := model.ValidatePaneLabel(name); err != nil {
		return api.Failure(id, api.ErrInvalidRequest, err.Error())
	}
	if name != "" {
		var dup []string
		s.eachPane(func(pid, _, _ int) {
			if pid != t.pid && s.agentNameOf(pid) == name {
				dup = append(dup, fmtPaneID(pid))
			}
		})
		if len(dup) > 0 {
			return api.Failure(id, api.ErrAmbiguous,
				fmt.Sprintf("agent name %q is already used by %s", name, dup[0]))
		}
	}
	_ = s.app.ExecCmd(model.CmdRenamePane{Pane: t.pid, Label: name})
	return api.Success(id, api.AgentInfoResult{
		Type:  "agent_info",
		Agent: s.agentInfoAt(t.pid, t.wsIdx, t.tabIdx),
	})
}

// agentRead delegates to pane.read on the resolved agent pane.
func (s *Server) agentRead(id string, p api.AgentReadParams) api.Response {
	t, err := s.resolveTarget(p.Target, true)
	if err != nil {
		return api.Failure(id, err.Code, err.Message)
	}
	return s.paneRead(id, api.PaneReadParams{
		PaneID: fmtPaneID(t.pid), Source: p.Source, Lines: p.Lines,
		Format: p.Format, StripANSI: p.StripANSI,
	})
}

// agentSend submits text to an agent pane: text, 500 ms settle, Enter.
func (s *Server) agentSend(id string, p api.AgentSendParams) api.Response {
	if s.inputHandoffFrozen {
		return api.Failure(id, "handoff_in_progress", "pane input is unavailable during handoff")
	}
	t, err := s.resolveTarget(p.Target, true)
	if err != nil {
		return api.Failure(id, err.Code, err.Message)
	}
	pane := s.sup.Get(t.pid)
	if pane == nil {
		return s.paneNotFound(id, p.Target)
	}
	if err := s.sendInputToPane(pane, p.Text, []uv.KeyEvent{uv.KeyPressEvent{Code: uv.KeyEnter}}); err != nil {
		return api.Failure(id, "pane_input_failed", err.Error())
	}
	return api.Success(id, api.OkResult{Type: "ok"})
}

// typedAgentStart is an agent start whose command is still to be typed into
// the new pane's shell (runtime.AgentTypedIntoShell), off the app loop.
type typedAgentStart struct {
	pid      int
	pane     *runtime.Pane
	argv     []string
	sequence uint64
}

// agentStart opens a pane in the requested workspace/tab or a split. It
// runs argv directly (a real agent process, not a shell wrapper), except an
// agent typed into the user's shell: then the pane runs the shell and the
// returned typedAgentStart must be finished with finishTypedAgentStart.
func (s *Server) agentStart(req *api.Request, p api.AgentStartParams) (api.Response, *typedAgentStart) {
	id := req.ID
	if len(p.Argv) == 0 {
		return api.Failure(id, api.ErrInvalidRequest, "argv must not be empty"), nil
	}
	if err := model.ValidatePaneLabel(p.Name); err != nil {
		return api.Failure(id, api.ErrInvalidRequest, err.Error()), nil
	}
	st := s.app.State()
	var wsIdx int
	defaultTab := -1
	hasExplicitWS := p.WorkspaceID != nil && *p.WorkspaceID != ""
	hasSplitTab := p.Split != nil && *p.Split != "" && p.TabID != nil && *p.TabID != ""
	if hasExplicitWS {
		wsIdx = s.findWorkspace(*p.WorkspaceID)
		if wsIdx < 0 {
			return s.wsNotFound(id, *p.WorkspaceID), nil
		}
	} else if !hasSplitTab {
		_, wi, ti, scopeErr := s.callerScope(req)
		if scopeErr != nil {
			return api.Failure(id, scopeErr.Code, scopeErr.Message), nil
		}
		wsIdx = wi
		defaultTab = ti
	}
	if hasSplitTab {
		wi, ti := s.findTab(*p.TabID)
		if wi < 0 {
			return s.tabNotFound(id, *p.TabID), nil
		}
		if !hasExplicitWS {
			wsIdx = wi
		}
		defaultTab = ti
	}
	cwd := ""
	if p.Cwd != nil {
		cwd = *p.Cwd
	}
	if cwd == "" {
		cwd = st.Workspaces[wsIdx].Cwd
	}
	if _, _, err := s.sup.ResolveCommand(p.Argv, cwd); err != nil {
		return api.Failure(id, api.ErrInvalidRequest, err.Error()), nil
	}
	env := p.Env
	// agy runs from the user's shell (runtime.AgentTypedIntoShell): the pane
	// starts the shell, and the command is typed once the shell reads one.
	typed := runtime.AgentTypedIntoShell("", p.Argv)
	argv, agentCommand := p.Argv, true
	if typed {
		argv, agentCommand = nil, false
	}
	var pid, tabIdx int
	if p.Split != nil && *p.Split != "" {
		var dir layout.Direction
		switch *p.Split {
		case "right", "vertical":
			dir = layout.Vertical
		case "down", "horizontal":
			dir = layout.Horizontal
		default:
			return api.Failure(id, api.ErrInvalidRequest,
				fmt.Sprintf("invalid split direction %q", *p.Split)), nil
		}
		if hasSplitTab {
			wi, ti := s.findTab(*p.TabID)
			wsIdx, tabIdx = wi, ti
		} else if defaultTab >= 0 {
			tabIdx = defaultTab
		} else {
			tabIdx = st.Workspaces[wsIdx].ActiveTab
		}
		ws := st.Workspaces[wsIdx]
		// Implicit pane add: split the traversal-last leaf, appended to
		// logical order (SPEC G1).
		if err := s.app.ExecCmdStarted(model.CmdSplitImplicit{
			Workspace: wsIdx, Tab: tabIdx, Dir: dir,
			Ratio: 0.5, Focus: p.Focus, Cwd: cwd, Env: env, Argv: argv, AgentCommand: agentCommand,
		}); err != nil {
			return agentStartFailure(id, err), nil
		}
		pids := ws.Tabs[tabIdx].Layout.PaneIDs()
		if len(pids) == 0 {
			return api.Failure(id, api.ErrInvalidRequest, "split failed"), nil
		}
		pid = pids[len(pids)-1]
	} else {
		if p.TabID != nil && *p.TabID != "" {
			return api.Failure(id, api.ErrInvalidRequest,
				"--tab requires --split (a tab holds panes; a new pane without --split opens a new tab)"), nil
		}
		if err := s.app.ExecCmdStarted(model.CmdNewTab{
			Workspace: wsIdx, Cwd: cwd, Env: env, NoFocus: !p.Focus, Argv: argv, AgentCommand: agentCommand,
		}); err != nil {
			return agentStartFailure(id, err), nil
		}
		ws := st.Workspaces[wsIdx]
		tabIdx = len(ws.Tabs) - 1
		pid = ws.Tabs[tabIdx].Layout.Focused()
	}
	pane := s.sup.Get(pid)
	if pane == nil {
		_ = s.app.ExecCmd(model.CmdClosePane{Pane: model.PaneID(pid)})
		return api.Failure(id, api.ErrInvalidRequest, "agent process could not start"), nil
	}
	if p.Name != "" {
		_ = s.app.ExecCmd(model.CmdRenamePane{Pane: model.PaneID(pid), Label: p.Name})
	}
	if s.agentLaunches == nil {
		s.agentLaunches = map[int]*agentLaunch{}
	}
	s.agentLaunches[pid] = &agentLaunch{started: time.Now()}
	// The reply reports the program just started; observe it once.
	pane.PollProcess()
	resp := api.Success(id, api.AgentStartedResult{
		Type: "agent_started", Argv: append([]string(nil), p.Argv...),
		Agent: s.agentInfoAt(pid, wsIdx, tabIdx),
	})
	if !typed {
		return resp, nil
	}
	return resp, &typedAgentStart{pid: pid, pane: pane, argv: append([]string(nil), p.Argv...), sequence: pane.ManualInputSequence()}
}

// typedAgentIdentifyLimit bounds the wait, after agy was typed, for the
// pane's foreground detection to name it, so the result reports the agent as
// it did when agy was the pane's own process. A slower start is not an
// error: the result then carries launch_pending.
const typedAgentIdentifyLimit = 3 * time.Second

// waitAgentIdentified returns once foreground detection names an agent in
// the pane, the pane exits, ctx ends, or typedAgentIdentifyLimit passes.
func waitAgentIdentified(ctx context.Context, pane *runtime.Pane) {
	limit := time.NewTimer(typedAgentIdentifyLimit)
	defer limit.Stop()
	tick := time.NewTicker(20 * time.Millisecond)
	defer tick.Stop()
	for {
		pane.PollProcess()
		if pane.Snapshot().AgentID != "" {
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-pane.Exited():
			return
		case <-limit.C:
			return
		case <-tick.C:
		}
	}
}

// finishTypedAgentStart types the agent command into the pane's shell once
// the shell reads one, off the app loop. A failure closes the pane and fails
// the request like an agent that could not start, unless someone typed into
// the pane meanwhile: then the pane is theirs and stays open.
func (s *Server) finishTypedAgentStart(ctx context.Context, id string, t *typedAgentStart, started api.Response) api.Response {
	if err := t.pane.TypeShellCommand(ctx, t.sequence, runtime.ShellCommandLine(t.argv)); err != nil {
		// A canceled request still closes the shell pane it opened.
		s.app.DoContext(context.WithoutCancel(ctx), func() {
			if s.sup.Get(t.pid) == t.pane && t.pane.ManualInputSequence() == t.sequence {
				_ = s.app.ExecCmd(model.CmdClosePane{Pane: model.PaneID(t.pid)})
			}
		})
		return api.Failure(id, api.ErrInvalidRequest, "agent process could not start: "+err.Error())
	}
	waitAgentIdentified(ctx, t.pane)
	resp := started
	s.app.DoContext(ctx, func() {
		if s.sup.Get(t.pid) != t.pane {
			return
		}
		if wi, ti := s.app.State().FindPane(t.pid); wi >= 0 {
			resp = api.Success(id, api.AgentStartedResult{
				Type: "agent_started", Argv: append([]string(nil), t.argv...),
				Agent: s.agentInfoAt(t.pid, wi, ti),
			})
		}
	})
	return resp
}

// agentStartFailure answers an agent start whose pane did not start; the
// pane was already closed by ExecCmdStarted, so no id of it is returned.
func agentStartFailure(id string, err error) api.Response {
	var spawn *tui.SpawnError
	if errors.As(err, &spawn) {
		return api.Failure(id, api.ErrInvalidRequest, "agent process could not start: "+spawn.Err.Error())
	}
	return api.Failure(id, api.ErrInvalidRequest, err.Error())
}
