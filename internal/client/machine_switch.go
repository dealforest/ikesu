package client

import (
	"cmp"
	"fmt"
	"strings"
	"time"

	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/machine"
	"github.com/kazuph/ikesu/internal/render"
)

func (m *machineClient) rejectOfflineSwitch(e *managedEndpoint) error {
	m.suppressRelease = true
	m.pending = nil
	m.drag = nil
	m.notifySwitchFailure(e, cmp.Or(e.status, "machine is not connected"))
	return m.paint()
}

func (m *machineClient) notifySwitchFailure(e *managedEndpoint, fallback string) {
	m.showMachineFailure(e, fallback)
}

func machineDisplayReason(e *managedEndpoint) string {
	if e.status == "awaiting approval" {
		return e.approval
	}
	if c := e.connection; c != nil && c.inputStalled() {
		c.queueMu.Lock()
		queued := len(c.queue)
		c.queueMu.Unlock()
		return fmt.Sprintf("remote ikesu is not reading input (%d queued)", queued)
	}
	return e.reason
}

func (m *machineClient) showMachineFailure(e *managedEndpoint, fallback string) {
	reason := ansi.Strip(cmp.Or(machineDisplayReason(e), fallback))
	m.machineToast = &render.Toast{Title: e.profile.Label, Body: strings.Join(strings.Fields(reason), " ")}
	m.noticeUntil = time.Now().Add(connectionNotice)
}

func (m *machineClient) requestPending() {
	if m.pending == nil {
		return
	}
	e := m.endpoints[m.pending.id]
	if e.connection == nil {
		return
	}
	if m.pending.requested {
		return
	}
	if m.pending.generation != "" && (e.snapshot == nil || e.snapshotAttempt != e.attempt || m.oyagoi == nil || m.oyagoi.Machine != m.pending.id || m.oyagoi.Workspace != m.pending.workspace || m.oyagoi.Generation != m.pending.generation || m.selectionSession(m.pending.id) != m.oyagoi.Session) {
		m.notify("HQ workspace is offline or changed")
		m.pending = nil
		return
	}
	if m.pending.generation != "" && !endpoint.Allows(e.connection.writer.available, endpoint.MachineGeneration, e.connection.writer.methods, "workspace_select_generation") {
		m.notify("endpoint_action_unsupported: workspace_select_generation")
		m.pending = nil
		return
	}
	if err := e.connection.enqueue(resizeMessage(m.size)); err != nil {
		m.fail(m.pending.id, err)
		return
	}
	if !endpoint.Allows(e.connection.writer.available, endpoint.MachineGeneration, e.connection.writer.methods, "workspace_select") {
		if e.snapshot == nil {
			return
		}
		if ws := e.snapshot.State.ActiveWorkspace(); ws != nil && ws.ID == m.pending.workspace {
			m.finishSwitch()
			return
		}
		for _, position := range render.SidebarViewForInput(*e.snapshot).Rows {
			row := position.Row
			if row.Kind == render.RowWorkspace && e.snapshot.State.Workspaces[row.Ws].ID == m.pending.workspace {
				_ = m.sendInput(m.pending.id, []byte(fmt.Sprintf("\x1b[<0;2;%dM\x1b[<0;2;%dm", position.Y+1, position.Y+1)))
				m.pending.requested = true
				return
			}
		}
		m.fail(m.pending.id, fmt.Errorf("endpoint_action_unsupported: workspace outside %s viewport", machine.LocalLabel))
		return
	}
	if err := e.connection.enqueue(msg{Type: "workspace_select", Workspace: m.pending.workspace, WorkspaceGeneration: m.pending.generation}); err != nil {
		m.fail(m.pending.id, err)
	} else {
		m.pending.requested = true
		m.pending.inputSequence = e.connection.lastSentInput()
	}
}

func (m *machineClient) finishSwitch() {
	p := m.pending
	if p == nil {
		return
	}
	e := m.endpoints[p.id]
	if e.connection == nil || e.snapshot == nil || e.processedInput < p.inputSequence {
		return
	}
	s := e.snapshot.State
	ws := s.ActiveWorkspace()
	if ws == nil || (p.pane != 0 && s.FocusedManagedPane() != p.pane) || (!p.create && ws.ID != p.workspace) || (p.generation != "" && (e.snapshotAttempt != e.attempt || ws.Generation != p.generation)) || (p.create && p.previousWorkspaces[ws.ID]) || s.Cols != m.size.Cols || s.Rows != m.size.Rows {
		return
	}
	old := m.endpoints[m.active]
	oldID := m.active
	visible := false
	if old.connection != nil {
		if endpoint.Allows(old.connection.writer.available, endpoint.MachineGeneration, old.connection.writer.methods, "visibility") {
			_ = old.connection.enqueue(msg{Type: "visibility", Visible: &visible})
		} else {
			// Local's existing generation-one focus input remains supported.
			_ = m.sendInput(m.active, []byte("\x1b[O"))
		}
	}
	m.active = p.id
	if err := m.setMouseMode(e.mouse.pixel); err != nil {
		m.notify(err.Error())
	}
	if old.removed {
		delete(m.endpoints, oldID)
	}
	if time.Now().Before(p.inputDeadline()) {
		m.held = append(m.held, p.keys...)
	}
	p.keys = nil
	m.pending = nil
	m.regions = nil
	m.showMachineViewer(e)
	if p.sidebar != nil {
		if err := m.sidebarInput(p.sidebar.hit, p.sidebar.event); err != nil {
			m.notify(err.Error())
		}
	}
	if err := m.flushDrag(); err != nil {
		m.fail(m.active, err)
	}
}

func (m *machineClient) showMachineViewer(e *managedEndpoint) {
	visible := !m.blurred
	if endpoint.Allows(e.connection.writer.available, endpoint.MachineGeneration, e.connection.writer.methods, "visibility") {
		_ = e.connection.enqueue(msg{Type: "visibility", Visible: &visible})
	} else if visible {
		_ = m.sendInput(m.active, []byte("\x1b[I"))
	}
}
