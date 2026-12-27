package client

import "github.com/kazuph/ikesu/internal/benchstage"

import (
	"cmp"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"github.com/kazuph/ikesu/internal/machine"
	"os"
	"sync"
	"sync/atomic"
	"time"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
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
	stuckAt atomic.Int64 // when the last byte came, while that is part of a character
}

func (s *machineInputState) noteStuck(read bool) {
	if !s.framer.Stuck() {
		s.stuckAt.Store(0)
	} else if read || s.stuckAt.Load() == 0 {
		s.stuckAt.Store(time.Now().UnixNano())
	}
}

func normalizeMachineInput(decoded []input.Event) []input.Event {
	filtered := decoded[:0]
	for _, event := range decoded {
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
		var idle idleWait
		for {
			timeout := -1
			if framer.Pending() {
				timeout = framer.TimeoutMs()
			}
			fds := []unix.PollFd{{Fd: int32(fd), Events: unix.POLLIN}, {Fd: wakeFD, Events: unix.POLLIN}}
			ready, err := idle.poll(fds, timeout)
			if errors.Is(err, unix.EINTR) {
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
				if errors.Is(err, unix.EINTR) {
					continue
				}
				if err != nil || n == 0 {
					return
				}
				state.pending.Store(true)
				decoded = framer.Push(buf[:n])
			}
			state.noteStuck(ready != 0)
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
	if start := event.Kind == input.KindUnknown && string(event.Raw) == "\x1b[200~"; start || event.Kind == input.KindPaste {
		e := m.endpoints[m.active]
		began, at := m.pasteAt, [4]any{e, e.attempt, e.holds, e.hold != nil}
		if m.pasteAt = at; start {
			m.pastePane = cmp.Or(e.shownPane, -1)
			return nil
		}
		m.pasteAt[0] = nil // an event may come again after a switch
		if began[0] != nil && began != at {
			if began[0] != at[0] || m.pastePane < 0 {
				return m.missInput()
			}
			m.pasteTo = m.pastePane // its server was replaced: there or nowhere
			defer func() { m.pasteTo = 0 }()
		}
	}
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
	// ⌘ alone held shows the ⌘ keys in place; it is not typing either.
	if handled, err := m.commandKeyInput(event); handled || err != nil {
		return err
	}
	// Enter on a sidebar heading folds it; it is not typing in the pane.
	if handled, err := m.headingFocusInput(event); handled || err != nil {
		return err
	}
	// Every key counts as typing until the client itself is known to have
	// used it; undo restores the earlier time for a key the sidebar took.
	undoTyping := func() {}
	if e := m.endpoints[m.active]; e != nil && e.snapshot != nil && e.snapshot.State != nil && (event.Kind == input.KindKey || event.Kind == input.KindPaste) && !e.guardApproval.takesKeys() {
		if e.approvalInput == nil {
			e.approvalInput = make(map[string]time.Time)
		}
		pane := fmt.Sprintf("p%d", e.snapshot.State.FocusedPane())
		previous, had := e.approvalInput[pane]
		e.approvalInput[pane] = time.Now()
		undoTyping = func() {
			if had {
				e.approvalInput[pane] = previous
			} else {
				delete(e.approvalInput, pane)
			}
		}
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
	case input.KindKey, input.KindPaste, input.KindFocus, input.KindBlur, input.KindUnknown,
		input.KindTerminalReport, input.KindKeyRelease:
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
		if m.runawayToastKey(event) {
			undoTyping()
			return m.paint()
		}
		if m.workspaceCycleInput(event) {
			// The client moved along the sidebar; the pane saw nothing.
			undoTyping()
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
				case ansi.MouseNone, ansi.MouseButton1, ansi.MouseButton2, ansi.MouseButton3,
					ansi.MouseButton6, ansi.MouseButton7, ansi.MouseButton8, ansi.MouseButton9,
					ansi.MouseButton10, ansi.MouseButton11:
					fallthrough
				default:
					return nil
				}
				m.sidebar.RightScroll = max(0, min(m.sidebar.RightScroll, m.sidebar.RightMaxScroll))
				return m.paint()
			}
			if event.Kind == input.KindMouseWheel && (len(m.sidebar.Groups) > 1 || m.sidebar.Oyagoi != nil) {
				left := active.snapshot.State.SidebarArea()
				if switcherOpen(active.snapshot) {
					left = render.MobileSwitcherRect(active.snapshot.State)
				}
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
					case ansi.MouseNone, ansi.MouseButton1, ansi.MouseButton2, ansi.MouseButton3,
						ansi.MouseButton6, ansi.MouseButton7, ansi.MouseButton8, ansi.MouseButton9,
						ansi.MouseButton10, ansi.MouseButton11:
						fallthrough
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
					// A press on a separator must stay local. Forward a release or
					// motion from a gesture that started elsewhere to the endpoint.
					if event.Kind == input.KindMouseClick {
						m.suppressRelease = true
						return nil
					}
					break
				}
				if hit.Check {
					// "↑ check" / "↓ check" scrolls the composed list to the
					// first hidden space that waits for the human.
					if event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseLeft {
						m.suppressRelease = true
						m.sidebar.Scroll = max(0, min(hit.Scroll, m.sidebar.MaxScroll))
						return m.paint()
					}
					return nil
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
				if (hit.Header || hit.Resources || hit.IsHeaderButton()) && hit.Machine != "local" && event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseRight {
					e := m.endpoints[hit.Machine]
					open := m.forms.OpenMachine
					if e.connection == nil {
						open = m.forms.OpenOfflineMachine
					}
					open(e.profile, active.snapshot.State, event.Mouse.X, event.Mouse.Y)
					return m.paint()
				}
				if (hit.Connect || hit.Disconnect) && event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseLeft {
					m.suppressRelease = true
					endpoint := m.endpoints[hit.Machine]
					profile := endpoint.profile
					catalog := machine.Catalog{Path: m.catalogPath()}
					action := "enable"
					if hit.Disconnect {
						action = "disable"
						endpoint.recoverOnConnect = false
						endpoint.connectFailed = false
					} else {
						endpoint.recoverOnConnect = true
						endpoint.connectFailed = false
					}
					if _, err := catalog.Change(profile.ID, action, "", &profile); err != nil {
						endpoint.recoverOnConnect = false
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
				if (hit.Header || hit.Resources) && event.Kind == input.KindMouseClick {
					// A ▾/▸ header folds that machine's rows: space rows on the left,
					// agent or job rows on the right.
					toggled := (!hit.Right || hit.Fold) && event.Mouse.Button == uv.MouseLeft
					m.suppressRelease = true
					return m.toggleMachineHeading(hit.Machine, hit.Right, toggled)
				}
				if hit.Header || hit.Resources || hit.IsHeaderButton() {
					if event.Kind == input.KindMouseClick {
						m.suppressRelease = true
						return nil
					}
					break
				}
				if hit.OyagoiHeading {
					if event.Kind == input.KindMouseClick {
						m.suppressRelease = true
						if event.Mouse.Button == uv.MouseLeft {
							return m.toggleOyagoiHeading()
						}
						return nil
					}
					break
				}
				if hit.Row.Kind == render.RowRule || hit.Row.Kind == render.RowBlank {
					if event.Kind == input.KindMouseClick {
						m.suppressRelease = true
						return nil
					}
					break
				}
				if hit.Row.Kind == render.RowSection {
					if event.Kind != input.KindMouseClick {
						return nil
					}
					if event.Mouse.Button != uv.MouseLeft {
						m.suppressRelease = true
						return nil
					}
					e := m.endpoints[hit.Machine]
					if e.connection != nil {
						if hit.SectionNew.Contains(event.Mouse.X, event.Mouse.Y) {
							m.suppressRelease = true
							return m.createSectionWorkspace(hit.Machine, hit.Row.Section)
						}
						if endpoint.Allows(e.connection.writer.available, endpoint.MachineGeneration, e.connection.writer.methods, "section_toggle") {
							m.suppressRelease = true
							return m.toggleSectionHeading(hit.Machine, hit.Row.Section)
						}
					}
				}
				if hit.Workspace != 0 {
					if event.Kind != input.KindMouseClick {
						break
					}
					if event.Mouse.Button != uv.MouseLeft && event.Mouse.Button != uv.MouseRight {
						m.suppressRelease = true
						return nil
					}
					if e := m.endpoints[hit.Machine]; hit.Machine != "local" && e.connection == nil {
						return m.rejectOfflineSwitch(e)
					}
					if hit.Machine != m.active && event.Mouse.Button == uv.MouseRight {
						e := m.endpoints[hit.Machine]
						if e.snapshot == nil {
							return fmt.Errorf("endpoint_action_unsupported: workspace sidebar target unavailable")
						}
						m.suppressRelease = true
						m.pending = &pendingMachine{id: hit.Machine, workspace: hit.Workspace, deadline: time.Now().Add(machineSwitchWait), sidebar: &machineSidebarAction{hit: hit, event: event}}
						m.requestPending()
						return nil
					}
					if event.Mouse.Button == uv.MouseRight {
						e := m.endpoints[hit.Machine]
						canSuppress := e != nil && e.connection != nil && endpoint.Allows(e.connection.writer.available, endpoint.MachineGeneration, e.connection.writer.methods, endpoint.WorkspaceMenuClick)
						if hit.Oyagoi {
							if canSuppress {
								m.suppressRelease = true
							}
							return m.openOyagoiMenu(hit.Machine, event.Mouse.X, event.Mouse.Y)
						}
						if handled, err := m.openWorkspaceMenu(hit, event); handled || err != nil {
							if err == nil && canSuppress {
								m.suppressRelease = true
							}
							return err
						}
						return m.sidebarRawInput(hit, event)
					}
					if event.Mouse.Button == uv.MouseLeft {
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
				}
				return m.sidebarInput(hit, event)
			}
			// The composed list owns the gaps and guides as well as the cards.
			if event.Kind == input.KindMouseClick && len(m.sidebar.Groups) > 1 {
				spaces := render.SidebarWorkspaceRect(active.snapshot.State)
				if switcherOpen(active.snapshot) {
					sw := render.MobileSwitcherInput(*active.snapshot)
					spaces = render.SidebarWorkspaceRect(sw.State)
					spaces.Y += render.MobileSwitcherRect(active.snapshot.State).Y
				}
				if list.Contains(event.Mouse.X, event.Mouse.Y) || spaces.Contains(event.Mouse.X, event.Mouse.Y) {
					m.suppressRelease = true
					return nil
				}
			}
		}
	}
	if event.Kind == input.KindKeyRelease && m.workspaceKeyReleases[event.Key.Code] {
		delete(m.workspaceKeyReleases, event.Key.Code)
		return nil
	}
	if name, index, ok := m.viewKeyAction(event); ok {
		if m.workspaceKeyReleases == nil {
			m.workspaceKeyReleases = map[rune]bool{}
		}
		m.workspaceKeyReleases[event.Key.Code] = true
		return m.sendKeyAction(m.active, eventBytes(event), name, index)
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
	if e := m.endpoints[id]; e == nil {
		return fmt.Errorf("machine %s is not in the list", id)
	}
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
	if e.paste != nil {
		e.paste.held = append(e.paste.held, clipboardItem{data: append([]byte(nil), data...)})
		return nil
	}
	item := clipboardItem{data: data, pane: m.pasteTo}
	if e.holdInput(item) || item.pane != 0 && e.sendHeld(item) || item.pane == 0 && e.connection == nil {
		return nil
	} else if item.pane != 0 {
		return m.missInput()
	}
	return e.connection.enqueue(msg{Type: "input", Data: base64.StdEncoding.EncodeToString(data)})
}

func endpointSidebarRowY(in render.Input, target render.SidebarRow) (int, bool) {
	top := 0
	if in.State != nil && in.State.Mobile() && in.MobileSwitcher {
		// The narrow switcher draws the endpoint's sidebar below its header.
		in, top = render.MobileSwitcherInput(in), render.MobileSwitcherRect(in.State).Y
	}
	for _, position := range render.SidebarViewForInput(in).Rows {
		if position.Row == target {
			return position.Y + top, true
		}
	}
	return 0, false
}

func (m *machineClient) openWorkspaceMenu(hit render.MachineHit, event input.Event) (bool, error) {
	if hit.Right || hit.Workspace == 0 {
		return false, nil
	}
	e := m.endpoints[hit.Machine]
	if e == nil || e.connection == nil || e.snapshot == nil || e.snapshot.State == nil {
		return false, nil
	}
	var target *model.Workspace
	targetIdx := -1
	workspaces := e.snapshot.State.Workspaces
	if hit.Row.Ws >= 0 && hit.Row.Ws < len(workspaces) && workspaces[hit.Row.Ws].ID == hit.Workspace {
		target, targetIdx = workspaces[hit.Row.Ws], hit.Row.Ws
	} else {
		for i, ws := range workspaces {
			if ws.ID == hit.Workspace {
				target, targetIdx = ws, i
				break
			}
		}
	}
	if target == nil {
		// Target workspace disappeared; never fall back to raw coordinates that
		// could target a shifted neighbor workspace.
		return true, nil
	}
	if !endpoint.Allows(e.connection.writer.available, endpoint.MachineGeneration, e.connection.writer.methods, "workspace_menu") || target.Generation == "" {
		// Never fall back to stale coordinates when the workspace shifted index.
		return targetIdx != hit.Row.Ws, nil
	}
	// Servers predating WorkspaceMenuClick do not clear justOpened on menu press,
	// so keep coordinate input when the row is visible in the server's viewport
	// at its original index.
	if !endpoint.Allows(e.connection.writer.available, endpoint.MachineGeneration, e.connection.writer.methods, endpoint.WorkspaceMenuClick) {
		if targetIdx == hit.Row.Ws {
			if _, visible := endpointSidebarRowY(*e.snapshot, hit.Row); visible {
				return false, nil
			}
		}
	}
	return true, e.connection.enqueue(msg{
		Type:                "workspace_menu",
		Workspace:           target.ID,
		WorkspaceGeneration: target.Generation,
		MenuX:               event.Mouse.X,
		MenuY:               event.Mouse.Y,
	})
}

func (m *machineClient) sidebarInput(hit render.MachineHit, event input.Event) error {
	if hit.Oyagoi && event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseRight {
		return m.openOyagoiMenu(hit.Machine, event.Mouse.X, event.Mouse.Y)
	}
	if !hit.Right && hit.Workspace != 0 && event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseRight {
		if handled, err := m.openWorkspaceMenu(hit, event); handled || err != nil {
			return err
		}
	}
	return m.sidebarRawInput(hit, event)
}

func (m *machineClient) sidebarRawInput(hit render.MachineHit, event input.Event) error {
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
	rowY, ok := endpointSidebarRowY(*e.snapshot, hit.Row)
	if !ok {
		return nil, fmt.Errorf("unsupported sidebar row outside endpoint viewport")
	}
	var button, x, y int
	var final byte
	if _, err := fmt.Sscanf(string(event.Raw), "\x1b[<%d;%d;%d%c", &button, &x, &y, &final); err != nil {
		return nil, fmt.Errorf("unsupported sidebar mouse encoding")
	}
	x, y, err := m.sidebarMousePosition(e, event, rowY)
	if err != nil {
		return nil, err
	}
	return []byte(fmt.Sprintf("\x1b[<%d;%d;%d%c", button, x, y, final)), nil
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

// switcherOpen is the narrow layout with its space switcher open: the
// composed sidebar is drawn there, below the header.
func switcherOpen(in *render.Input) bool {
	return in != nil && in.State != nil && in.State.Mobile() && in.MobileSwitcher
}
