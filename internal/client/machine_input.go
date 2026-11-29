package client

import "github.com/kazuph/ikesu/internal/benchstage"

import (
	"context"
	"encoding/base64"
	"fmt"
	"github.com/kazuph/ikesu/internal/machine"
	"os"
	"sync"
	"sync/atomic"
	"time"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
	"golang.org/x/sys/unix"
)

type machineInputState struct {
	framer  input.Framer
	unsent  []input.Event
	pending atomic.Bool
}

func normalizeMachineInput(decoded []input.Event) []input.Event {
	filtered := decoded[:0]
	for _, event := range decoded {
		if event.Kind == input.KindUnknown && string(event.Raw) == "\x1b[200~" {
			continue
		}
		if event.Kind == input.KindKey && event.Key.Code == uv.KeyEscape && event.Key.Mod == 0 {
			// Forward an unambiguous Escape to avoid a second framing wait.
			event.Raw = []byte("\x1b[27u")
		}
		filtered = append(filtered, event)
	}
	return filtered
}

func readMachineInput(in *os.File, ctx context.Context, colorPending bool) (<-chan input.Event, func(), error) {
	return readMachineInputWithState(in, ctx, &machineInputState{framer: input.Framer{EscapeWaitMs: input.EndpointEscapeFlushMs, ColorReportPending: colorPending}})
}

func readMachineInputWithState(in *os.File, ctx context.Context, state *machineInputState) (<-chan input.Event, func(), error) {
	fd, err := unix.Dup(int(in.Fd()))
	if err != nil {
		return nil, nil, err
	}
	unix.CloseOnExec(fd)
	reader := os.NewFile(uintptr(fd), "machine-terminal-input")
	wake, finish, err := os.Pipe()
	if err != nil {
		reader.Close()
		return nil, nil, err
	}
	wakeFD := int32(wake.Fd())
	// Make already decoded input visible to the bounded pre-paint drain.
	events := make(chan input.Event, queuedInputBatchLimit)
	stopped := make(chan struct{})
	done := make(chan struct{})
	var once sync.Once
	stop := func() {
		once.Do(func() { close(stopped); finish.Close(); <-done; reader.Close(); wake.Close() })
	}
	go func() {
		defer close(done)
		defer close(events)
		framer := &state.framer
		buf := make([]byte, 64*1024)
		for {
			timeout := -1
			if framer.Pending() {
				timeout = framer.TimeoutMs()
			}
			fds := []unix.PollFd{{Fd: int32(fd), Events: unix.POLLIN}, {Fd: wakeFD, Events: unix.POLLIN}}
			ready, err := unix.Poll(fds, timeout)
			if err == unix.EINTR {
				continue
			}
			if err != nil || fds[1].Revents != 0 {
				return
			}
			var decoded []input.Event
			if ready == 0 {
				decoded = framer.FlushTimeout()
			} else {
				n, err := unix.Read(fd, buf)
				if err == unix.EINTR {
					continue
				}
				if err != nil || n == 0 {
					return
				}
				state.pending.Store(true)
				decoded = framer.Push(buf[:n])
			}
			filtered := normalizeMachineInput(decoded)
			for index, event := range filtered {
				select {
				case events <- event:
				case <-ctx.Done():
					return
				case <-stopped:
					state.unsent = append(state.unsent, filtered[index:]...)
					return
				}
			}
			state.pending.Store(framer.Pending())
		}
	}()
	return events, stop, nil
}

func eventBytes(event input.Event) []byte {
	if event.Kind == input.KindPaste {
		return []byte("\x1b[200~" + event.Text + "\x1b[201~")
	}
	return event.Raw
}

func (m *machineClient) input(event input.Event) error {
	defer benchstage.Span("client.input")()
	beforeW, beforeH := m.mouse.cellW, m.mouse.cellH
	if pixelSize, ok := event.Report.(uv.PixelSizeEvent); ok {
		if pixelSize.Width > 0 {
			m.size.Xpixel = pixelSize.Width
		}
		if pixelSize.Height > 0 {
			m.size.Ypixel = pixelSize.Height
		}
	}
	m.mouse.Report(event.Report, m.size)
	if m.mouse.cellW != beforeW || m.mouse.cellH != beforeH {
		m.koiInput.KoiCellW, m.koiInput.KoiCellH = m.mouse.cellW, m.mouse.cellH
	}
	if isClientMouseEvent(event.Kind) {
		if _, ok := m.mouse.CellEvent(event, m.size); !ok {
			return nil
		}
	}
	if m.idle != nil && event.Kind != input.KindTerminalReport && m.idleInput(event) {
		return m.paint()
	}
	if consumed, err := m.graphicsFileReply(event.Raw); consumed || err != nil {
		return err
	}
	if m.outputFence.Accept(event.Raw) {
		m.traceProbeReply()
		if m.paintQueued {
			return m.paint()
		}
		return nil
	}
	if e := m.endpoints[m.active]; e != nil && e.snapshot != nil && e.snapshot.State != nil && (event.Kind == input.KindKey || event.Kind == input.KindPaste) {
		if e.approvalInput == nil {
			e.approvalInput = make(map[string]time.Time)
		}
		e.approvalInput[fmt.Sprintf("p%d", e.snapshot.State.FocusedPane())] = time.Now()
	}
	switch event.Kind {
	case input.KindMouseClick, input.KindMouseRelease, input.KindMouseMotion, input.KindMouseWheel:
		cellEv, ok := m.mouse.CellEvent(event, m.size)
		if !ok {
			return nil
		}
		cell := cellEv.Mouse
		if event.Mouse.X < 0 || event.Mouse.Y < 0 || cell.X >= m.size.Cols || cell.Y >= m.size.Rows {
			if event.Kind == input.KindMouseRelease && m.drag != nil && !m.drag.divider && m.drag.started && !m.drag.released {
				m.drag = nil
				m.suppressRelease = false
				return m.paint()
			}
			return nil
		}
	}
	if event.Kind == input.KindBlur {
		m.blurred = true
		m.focusKnown = true
		m.reportClientFocus()
	} else if event.Kind == input.KindFocus {
		m.blurred = false
		m.focusKnown = true
		m.reportClientFocus()
	}
	cellEvent, ok := m.mouse.CellEvent(event, m.size)
	if !ok {
		return nil
	}
	if handled, err := m.approvalInputEvent(cellEvent); handled || err != nil {
		return err
	}
	if m.runawayInput(cellEvent) {
		return m.paint()
	}
	if m.prune != nil {
		m.pruneInput(event)
		return m.paint()
	}
	phoneSpaceKey := m.settings != nil && m.settings.config != nil && m.settings.config.UI.NativeMenus &&
		(event.Kind == input.KindKey || event.Kind == input.KindKeyRelease) && event.Key.Mod == 0 &&
		(event.Key.Code == uv.KeyF9 || event.Key.Code == uv.KeyF10)
	if phoneSpaceKey {
		active := m.endpoints[m.active]
		if event.Kind == input.KindKeyRelease || active == nil || active.snapshot == nil || active.snapshot.State == nil {
			return nil
		}
		s := active.snapshot.State
		if s.Mobile() && !active.snapshot.MobileSwitcher || !s.Mobile() && !s.SidebarVisible {
			return nil
		}
	} else {
		if m.workspaceSearchInput(event) {
			return m.paint()
		}
		if m.workspaceCycleInput(event) {
			return nil
		}
	}
	if m.holdPendingInput(event, time.Now()) {
		return nil
	}
	if m.regions == nil {
		if m.legacyLocal() {
			return m.sendInput("local", eventBytes(event))
		}
		m.held = append(m.held, event)
		return nil
	}
	activeView := m.endpoints[m.active]
	if event.Kind == input.KindPaste && modalClipboardView(activeView.snapshot) {
		if err := m.sendModalPaste(m.active, event.Text); err != nil {
			m.notify(err.Error())
		}
		return m.paint()
	}
	if modalClipboardView(activeView.snapshot) && (event.Kind == input.KindKey || event.Kind == input.KindKeyRelease) && event.Key.Code == 'v' && (event.Key.Mod == uv.ModCtrl || event.Key.Mod == uv.ModSuper) {
		if event.Kind == input.KindKeyRelease {
			return nil
		}
		return m.pasteClipboard()
	}
	event, ok = m.mouse.CellEvent(event, m.size)
	if !ok {
		return nil
	}
	if m.active != "local" && (event.Kind == input.KindKey || event.Kind == input.KindKeyRelease) && activeView.snapshot != nil && remoteImagePasteKey(activeView.snapshot.SidebarConfig, event.Key, activeView.snapshot.Prefix) {
		if event.Kind == input.KindKeyRelease {
			return nil
		}
		if activeView.snapshot.Prefix {
			if activeView.connection == nil || activeView.connection.writer.available < endpoint.NotificationGeneration {
				return fmt.Errorf("endpoint_action_unsupported: prefix remote image paste requires endpoint generation %d", endpoint.NotificationGeneration)
			}
			if err := activeView.connection.enqueue(msg{Type: "input", EndPrefix: true}); err != nil {
				return err
			}
		}
		return m.pasteClipboard()
	}
	if m.active != "local" && (event.Kind == input.KindKey || event.Kind == input.KindUnknown || event.Kind == input.KindKeyRelease) && event.Key.Code == 'v' && event.Key.Mod == uv.ModSuper {
		if event.Kind != input.KindKey {
			return nil
		}
		return m.pasteClipboard()
	}
	if m.forms != nil && m.forms.Input(event, activeView.snapshot.State) {
		return m.paint()
	}
	if handled, err := m.tabDragInput(event); handled || err != nil {
		return err
	}
	if m.drag != nil && (event.Kind == input.KindMouseMotion || event.Kind == input.KindMouseRelease) {
		if err := m.dragInput(event); err != nil {
			return err
		}
		return m.setMouseMode(m.endpoints[m.active].mouse.pixel)
	}
	if event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseLeft {
		left, right := activeView.snapshot.State.SidebarArea(), activeView.snapshot.State.RightSidebarArea()
		x, y := event.Mouse.X, event.Mouse.Y
		actionBar := activeView.snapshot.State.ActionBarArea()
		paneEdge := x == left.X+left.W && !contains(actionBar.X, actionBar.Y, actionBar.W, actionBar.H, x, y)
		leftEdge := left.W > 0 && (x == left.X+left.W-1 || paneEdge) && y >= left.Y && y < left.Y+left.H
		rightEdge := right.W > 0 && x == right.X && y >= right.Y && y < right.Y+right.H
		if leftEdge || rightEdge {
			// Keep the original endpoint for the entire divider gesture;
			// composed cards crossed by its motion are not new targets.
			m.drag = &machineDrag{id: m.active, divider: true}
			return m.sendInput(m.active, eventBytes(event))
		}
	}
	if event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseLeft && !m.koiRetained && m.koiClock.Click(m.koiScene, m.koiInput.Koi, event.Mouse.X, event.Mouse.Y, time.Now()) {
		m.suppressRelease = true
		return m.paint()
	}
	if activeView.connection == nil && event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseLeft {
		r := render.SidebarMenuRect(activeView.snapshot.State, true)
		if contains(r.X, r.Y, r.W, r.H, event.Mouse.X, event.Mouse.Y) {
			if err := m.forms.Open("menu", activeView.snapshot.State); err != nil {
				return err
			}
			return m.paint()
		}
	}
	if event.Kind == input.KindMouseRelease && m.suppressRelease {
		m.suppressRelease = false
		return nil
	}
	if event.Kind == input.KindMouseClick || event.Kind == input.KindMouseWheel || event.Kind == input.KindMouseMotion || event.Kind == input.KindMouseRelease {
		active := m.endpoints[m.active]
		// Overlay hit areas belong to the selected server and take precedence.
		if active.snapshot != nil && active.snapshot.Menu == nil && active.snapshot.Dialog == nil && active.snapshot.Help == nil {
			right := active.snapshot.State.RightSidebarArea()
			list := render.RightSidebarListRect(active.snapshot.State, active.snapshot.RightSidebarPanel)
			if event.Kind == input.KindMouseWheel && len(m.sidebar.Groups) > 1 && contains(right.X, right.Y, right.W, list.Y+list.H-right.Y, event.Mouse.X, event.Mouse.Y) {
				switch event.Mouse.Button {
				case uv.MouseWheelUp:
					m.sidebar.RightScroll--
				case uv.MouseWheelDown:
					m.sidebar.RightScroll++
				default:
					return nil
				}
				m.sidebar.RightScroll = max(0, min(m.sidebar.RightScroll, m.sidebar.RightMaxScroll))
				return m.paint()
			}
			if event.Kind == input.KindMouseWheel && (len(m.sidebar.Groups) > 1 || m.sidebar.Oyagoi != nil) {
				left := active.snapshot.State.SidebarArea()
				if left.W > 0 && contains(left.X, left.Y, left.W, left.H, event.Mouse.X, event.Mouse.Y) {
					step := 3
					if active.snapshot.SidebarConfig.UI.Sidebar.Spaces.Rows == nil {
						step = render.WorkspaceCardHeight(active.snapshot.State.WorkspaceDensity)
					}
					switch event.Mouse.Button {
					case uv.MouseWheelUp:
						m.sidebar.Scroll -= step
					case uv.MouseWheelDown:
						m.sidebar.Scroll += step
					default:
						return nil
					}
					m.sidebar.Scroll = max(0, min(m.sidebar.Scroll, m.sidebar.MaxScroll))
					return m.paint()
				}
			}
			for _, hit := range m.sidebar.Hits {
				if !contains(hit.Rect.X, hit.Rect.Y, hit.Rect.W, hit.Rect.H, event.Mouse.X, event.Mouse.Y) {
					continue
				}
				if hit.OfflineOyagoi {
					if event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseRight && m.oyagoi != nil && m.oyagoi.Machine == hit.Machine && m.oyagoi.Workspace == hit.Workspace {
						selected := *m.oyagoi
						m.forms.OpenOyagoiUnset(active.snapshot.State, event.Mouse.X, event.Mouse.Y, func() {
							if _, err := m.oyagoiStore.clearIf(selected); err != nil {
								m.notify("HQ settings: " + err.Error())
								return
							}
							if err := m.refreshOyagoi(); err != nil {
								m.notify(err.Error())
							}
						})
						return m.paint()
					}
					if e := m.endpoints[hit.Machine]; hit.Machine != "local" && e != nil && e.connection == nil && event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseLeft {
						return m.rejectOfflineSwitch(e)
					}
					return nil
				}
				if hit.Rule {
					// A press on a rule does nothing (the row under it on the server is
					// another one). A release or motion of a gesture that started
					// elsewhere still goes to the server, so a pane gets its release.
					if event.Kind == input.KindMouseClick {
						m.suppressRelease = true
						return nil
					}
					break
				}
				if hit.Machine != "" && m.endpoints[hit.Machine] == nil {
					return nil
				}
				if hit.Right && !hit.Header {
					return m.rightMachineInput(hit, event)
				}
				if event.Kind == input.KindMouseWheel {
					return nil
				}
				if (hit.Header || hit.IsHeaderButton()) && hit.Machine != "local" && event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseRight {
					m.forms.OpenMachine(m.endpoints[hit.Machine].profile, active.snapshot.State, event.Mouse.X, event.Mouse.Y)
					return m.paint()
				}
				if (hit.Connect || hit.Disconnect) && event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseLeft {
					m.suppressRelease = true
					profile := m.endpoints[hit.Machine].profile
					catalog := machine.Catalog{Path: m.catalogPath()}
					action := "enable"
					if hit.Disconnect {
						action = "disable"
					}
					if _, err := catalog.Change(profile.ID, action, "", &profile); err != nil {
						return err
					}
					return m.refreshMachineCatalog()
				}
				if hit.New && event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseLeft {
					m.suppressRelease = true
					if hit.Machine != "local" && m.endpoints[hit.Machine].connection == nil {
						return m.paint()
					}
					return m.createWorkspace(hit.Machine)
				}
				if hit.Header && event.Kind == input.KindMouseClick {
					// A ▾/▸ header folds that machine's rows: space rows on the left,
					// agent or job rows on the right.
					toggled := (!hit.Right || hit.Fold) && event.Mouse.Button == uv.MouseLeft
					if toggled {
						folded := &m.sidebar.Collapsed
						if hit.Right {
							folded = &m.sidebar.RightCollapsed
						}
						if *folded == nil {
							*folded = map[string]bool{}
						}
						(*folded)[hit.Machine] = !(*folded)[hit.Machine]
					}
					if e := m.endpoints[hit.Machine]; !e.profile.Enabled || e.autoDisconnected {
						m.suppressRelease = true
						if toggled {
							return m.paint()
						}
						return nil
					}
					if e := m.endpoints[hit.Machine]; e.connection == nil {
						if e.approval != "" || e.status == "awaiting approval" || e.status == machine.ApprovalStopped {
							if err := machine.ClearApproval(e.profile.ID); err != nil {
								return err
							}
							e.approval = ""
						}
						e.retry.retryNow(time.Now())
						m.advance(time.Now())
					}
					m.suppressRelease = true
					return m.paint()
				}
				if hit.OyagoiHeading && event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseLeft {
					m.suppressRelease = true
					if err := m.oyagoiStore.toggleCollapsed(); err != nil {
						return err
					}
					if err := m.refreshOyagoi(); err != nil {
						return err
					}
					return m.paint()
				}
				if hit.Row.Kind == render.RowSection {
					if event.Kind != input.KindMouseClick {
						return nil
					}
					if event.Mouse.Button == uv.MouseLeft {
						e := m.endpoints[hit.Machine]
						if e.connection != nil {
							newRect := render.SectionNewRect(hit.Rect.X, hit.Rect.Y, hit.Rect.W)
							if newRect.W > 0 && contains(newRect.X, newRect.Y, newRect.W, newRect.H, event.Mouse.X, event.Mouse.Y) {
								m.suppressRelease = true
								return m.createSectionWorkspace(hit.Machine, hit.Row.Section)
							}
							if endpoint.Allows(e.connection.writer.available, endpoint.MachineGeneration, e.connection.writer.methods, "section_toggle") {
								m.suppressRelease = true
								sec := string(hit.Row.Section)
								return e.connection.enqueue(msg{Type: "section_toggle", Section: &sec})
							}
						}
					}
				}
				if hit.Workspace != 0 && event.Kind == input.KindMouseClick && (event.Mouse.Button == uv.MouseLeft || event.Mouse.Button == uv.MouseRight) {
					if e := m.endpoints[hit.Machine]; hit.Machine != "local" && e.connection == nil {
						return m.rejectOfflineSwitch(e)
					}
				}
				if hit.Workspace != 0 && hit.Machine != m.active && event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseRight {
					e := m.endpoints[hit.Machine]
					if e.snapshot == nil {
						return fmt.Errorf("endpoint_action_unsupported: workspace sidebar target unavailable")
					}
					m.suppressRelease = true
					m.pending = &pendingMachine{id: hit.Machine, workspace: hit.Workspace, deadline: time.Now().Add(machineSwitchWait), sidebar: &machineSidebarAction{hit: hit, event: event}}
					m.requestPending()
					return nil
				}
				if hit.Workspace != 0 && event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseLeft {
					m.suppressRelease = true
					e := m.endpoints[hit.Machine]
					selected := hit.Machine == m.active && e.snapshot.State.ActiveWorkspace().ID == hit.Workspace
					if hit.Oyagoi {
						if selected {
							return m.openOyagoiMenu(hit.Machine, event.Mouse.X, event.Mouse.Y)
						}
						return m.selectOyagoi()
					}
					m.drag = &machineDrag{id: hit.Machine, workspace: hit.Workspace, source: hit.Row.Ws, pressHit: hit, pressEvent: event, selected: selected, x: event.Mouse.X, y: event.Mouse.Y, drop: -1, section: e.snapshot.State.Workspaces[hit.Row.Ws].SidebarSection()}
					if !selected {
						m.pending = &pendingMachine{id: hit.Machine, workspace: hit.Workspace, deadline: time.Now().Add(machineSwitchWait)}
						if e.connection == nil && hit.Machine == "local" {
							m.start(hit.Machine, nil)
						}
						m.requestPending()
					}
					return nil
				}
				return m.sidebarInput(hit, event)
			}
			// The machine list composes several servers, so its empty rows (under
			// folded or short machines) are not the server's own rows there.
			if event.Kind == input.KindMouseClick && len(m.sidebar.Groups) > 1 {
				if contains(list.X, list.Y, list.W, list.H, event.Mouse.X, event.Mouse.Y) {
					m.suppressRelease = true
					return nil
				}
			}
		}
	}
	return m.sendInput(m.active, eventBytes(event))
}

func (m *machineClient) createWorkspace(id string) error {
	return m.createWorkspaceInSection(id, nil)
}

func (m *machineClient) createSectionWorkspace(id string, section model.Section) error {
	sec := string(section)
	return m.createWorkspaceInSection(id, &sec)
}

func (m *machineClient) createWorkspaceInSection(id string, section *string) error {
	e := m.endpoints[id]
	if e.connection == nil || e.snapshot == nil {
		return fmt.Errorf("machine %s is not connected", e.profile.Label)
	}
	modern := endpoint.Allows(e.connection.writer.available, endpoint.MachineGeneration, e.connection.writer.methods, "workspace_new")
	if section != nil && (!modern || !endpoint.Allows(e.connection.writer.available, endpoint.MachineGeneration, e.connection.writer.methods, "section_toggle")) {
		m.notify("endpoint_action_unsupported: workspace_new (section unsupported)")
		return m.paint()
	}
	var data []byte
	if !modern {
		// Legacy servers draw [new] in the old footer, three rows from the bottom.
		state := *e.snapshot.State
		if id != m.active {
			state.Cols, state.Rows = m.size.Cols, m.size.Rows
		}
		area := state.SidebarArea()
		if !state.SidebarVisible || area.W < model.SidebarMinDefault || area.H < 4 {
			m.notify("endpoint_action_unsupported: workspace_new (legacy sidebar unavailable)")
			return m.paint()
		}
		rect := render.LegacySidebarNewRect(&state)
		data = []byte(fmt.Sprintf("\x1b[<0;%d;%dM\x1b[<0;%d;%dm", rect.X+1, rect.Y+1, rect.X+1, rect.Y+1))
	}
	if id != m.active {
		previous := map[int]bool{}
		for _, ws := range e.snapshot.State.Workspaces {
			previous[ws.ID] = true
		}
		m.pending = &pendingMachine{id: id, deadline: time.Now().Add(machineSwitchWait), create: true, previousWorkspaces: previous, requested: true}
		if err := e.connection.enqueue(resizeMessage(m.size)); err != nil {
			return err
		}
	}
	if modern {
		return e.connection.enqueue(msg{Type: "workspace_new", Section: section})
	}
	return m.sendInput(id, data)
}

func contains(x, y, w, h, px, py int) bool { return px >= x && py >= y && px < x+w && py < y+h }

func (m *machineClient) sendInput(id string, data []byte) error {
	e := m.endpoints[id]
	if id == "local" && e.restarting {
		e.restartInput = append(e.restartInput, data...)
		return nil
	}
	if e.paste != nil {
		e.paste.held = append(e.paste.held, clipboardItem{data: append([]byte(nil), data...)})
		return nil
	}
	if e.connection == nil {
		return nil
	}
	return e.connection.enqueue(msg{Type: "input", Data: base64.StdEncoding.EncodeToString(data)})
}

func (m *machineClient) sidebarInput(hit render.MachineHit, event input.Event) error {
	if hit.Oyagoi && event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseRight {
		return m.openOyagoiMenu(hit.Machine, event.Mouse.X, event.Mouse.Y)
	}
	data, err := m.sidebarBytes(hit, event)
	if err != nil {
		return err
	}
	e := m.endpoints[hit.Machine]
	if hit.Right && endpoint.Allows(e.connection.writer.available, 1, e.connection.writer.methods, "sidebar_panel") {
		jobs := hit.Row.Kind == render.RowJob
		return e.connection.enqueue(msg{Type: "input", Data: base64.StdEncoding.EncodeToString(data), SidebarJobs: &jobs})
	}
	return m.sendInput(hit.Machine, data)
}

func (m *machineClient) sidebarBytes(hit render.MachineHit, event input.Event) ([]byte, error) {
	e := m.endpoints[hit.Machine]
	if hit.Right {
		return m.rightSidebarBytes(hit, event)
	}
	if e.connection == nil || e.snapshot == nil {
		return nil, nil
	}
	view := render.SidebarViewForInput(*e.snapshot)
	for _, position := range view.Rows {
		if position.Row != hit.Row {
			continue
		}
		var button, x, y int
		var final byte
		if _, err := fmt.Sscanf(string(event.Raw), "\x1b[<%d;%d;%d%c", &button, &x, &y, &final); err != nil {
			return nil, fmt.Errorf("unsupported sidebar mouse encoding")
		}
		x, y, err := m.sidebarMousePosition(e, event, position.Y)
		if err != nil {
			return nil, err
		}
		return []byte(fmt.Sprintf("\x1b[<%d;%d;%d%c", button, x, y, final)), nil
	}
	return nil, fmt.Errorf("unsupported sidebar row outside endpoint viewport")
}

func remoteImagePasteKey(c config.Config, key uv.Key, prefix bool) bool {
	for _, binding := range c.ActionBindings("remote_image_paste") {
		chord, err := config.ParseChord(binding)
		if err == nil && chord.Match(key, prefix) {
			return true
		}
	}
	return false
}
