package client

import (
	"fmt"
	"strings"
	"time"
	"unicode/utf8"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/input"
)

// leavesApproval reports whether an event is not for the open answer view: a
// pointer outside it and its pane, the prefix and the key after it, and the
// other shortcuts of ikesu. The person must be able to go to another space
// without answering (2026-12-25); the view keeps its draft meanwhile.
func (m *machineClient) leavesApproval(e *managedEndpoint, event input.Event) bool {
	state := &e.guardApproval
	if state.painted != state.open || m.regions == nil {
		return false
	}
	switch event.Kind {
	case input.KindMouseClick:
		state.press = pressInside
		if m.outsideApproval(e, event) {
			state.press = pressOutside
		}
		return state.press == pressOutside
	case input.KindMouseRelease:
		// It belongs to its press, wherever the pointer went.
		press := state.press
		state.press = pressNone
		return press == pressOutside
	case input.KindMouseMotion:
		return state.press == pressOutside || state.press == pressNone && m.outsideApproval(e, event)
	case input.KindMouseWheel:
		return m.outsideApproval(e, event)
	case input.KindKey:
		if e.prefixPending() || prefixKey(e.snapshot.SidebarConfig, event.Key) {
			return true
		}
		if event.Key.Mod == 0 && (event.Key.Code == uv.KeyF9 || event.Key.Code == uv.KeyF10) {
			// The phone's space keys (see phoneSpaceKey).
			return m.settings != nil && m.settings.config != nil && m.settings.config.UI.NativeMenus
		}
		if event.Key.Mod&(uv.ModCtrl|uv.ModAlt|uv.ModSuper|uv.ModHyper) == 0 {
			return false // typed text, and the keys of the view itself
		}
		if event.Key.Code == 'u' && event.Key.Mod == uv.ModCtrl {
			return false // the view's own "back"
		}
		if shortcut(e.snapshot.SidebarConfig, event.Key) {
			return true
		}
		// The keys the client resolves itself, with the defaults of Ikesu.app.
		local, ok := m.localKeys()
		return ok && shortcut(local, event.Key)
	case input.KindPaste, input.KindKeyRelease, input.KindFocus, input.KindBlur, input.KindUnknown, input.KindTerminalReport:
	}
	return false
}

// prefixPending reports whether the shown machine waits for the key after the
// prefix. The snapshot alone is not enough: until the server has seen the keys
// sent since, it shows an older state, and a key passed on by mistake would
// reach the program in the pane. So the client's own record holds until the
// server reports having handled the prefix key, and the snapshot after that.
func (e *managedEndpoint) prefixPending() bool {
	if !e.approvalPrefix {
		return false
	}
	c := e.connection
	if c == nil || !endpoint.Allows(c.writer.available, endpoint.InputReceiptGeneration, c.writer.methods, "input_receipt") || e.processedInput < e.prefixInput {
		return true
	}
	return e.snapshot.Prefix
}

func prefixKey(cfg config.Config, key uv.Key) bool {
	prefix := cfg.Keys.Prefix
	if prefix == "" {
		prefix = "ctrl+b"
	}
	chord, err := config.ParseChord(prefix)
	return err == nil && chord.Match(key, false)
}

// shortcut reports whether ikesu itself uses the key: the prefix or an
// action's direct key. A pane never sees such a key.
func shortcut(cfg config.Config, key uv.Key) bool {
	if prefixKey(cfg, key) {
		return true
	}
	for name := range config.ActionDefaults {
		if name == "remote_image_paste" || name == "fullscreen" || strings.HasPrefix(name, "navigate_") {
			continue // these reach the pane, or work only in a mode
		}
		bindings := cfg.ActionBindings(name)
		if name == "workspace_search" {
			bindings = cfg.WorkspaceSearchBindings()
		}
		for _, spec := range bindings {
			if chord, err := config.ParseChord(spec); err == nil && chord.Match(key, false) {
				return true
			}
		}
	}
	return false
}

// outsideApproval reports whether the pointer is off the view and off the
// pane it covers, so a click cannot reach the program that waits below it.
func (m *machineClient) outsideApproval(e *managedEndpoint, event input.Event) bool {
	x, y := event.Mouse.X, event.Mouse.Y
	if r := m.regions.ApprovalRect; contains(r.X, r.Y, r.W, r.H, x, y) {
		return false
	}
	d := e.guardApproval.current()
	if d == nil {
		return true
	}
	pane, _ := approvalPaneID(d.Origin.PaneID)
	for _, p := range e.snapshot.State.DisplayPaneRects() {
		if p.ID == pane && contains(p.Rect.X, p.Rect.Y, p.Rect.W, p.Rect.H, x, y) {
			return false
		}
	}
	return true
}

func (m *machineClient) approvalInputEvent(event input.Event) (bool, error) {
	e := m.endpoints[m.active]
	if e == nil || e.snapshot == nil || e.snapshot.State == nil {
		return false, nil
	}
	if m.search != nil || m.prune != nil || m.idle != nil {
		return false, nil // the client's own overlay takes the input
	}
	state := &e.guardApproval
	if decision := state.current(); decision != nil && !m.leavesApproval(e, event) {
		if state.painted != state.open {
			if state.returned && (event.Kind == input.KindKey || event.Kind == input.KindPaste) {
				return true, nil // it comes back at the next paint; the draft stays
			}
			if event.Kind == input.KindKey || event.Kind == input.KindPaste {
				state.dismiss()
			}
			return false, nil
		}
		if (event.Kind == input.KindKey || event.Kind == input.KindPaste) && time.Now().Before(state.pause) {
			return true, nil
		}
		switch event.Kind {
		case input.KindPaste:
			if (state.selectedReject() && decision.AllowText && !decision.LateAnswer || decision.LateAnswer && state.textMode && decision.AllowText) && !state.waiting {
				state.reason += event.Text
				return true, m.paint()
			}
			return true, nil
		case input.KindMouseRelease:
			m.suppressRelease = false
			return true, nil
		case input.KindMouseWheel:
			switch event.Mouse.Button {
			case uv.MouseWheelUp:
				state.scrollBy(-3)
			case uv.MouseWheelDown:
				state.scrollBy(3)
			case ansi.MouseNone, ansi.MouseButton1, ansi.MouseButton2, ansi.MouseButton3,
				ansi.MouseButton6, ansi.MouseButton7, ansi.MouseButton8, ansi.MouseButton9,
				ansi.MouseButton10, ansi.MouseButton11:
				fallthrough
			default:
				return true, nil
			}
			return true, m.paint()
		case input.KindKeyRelease, input.KindMouseClick, input.KindMouseMotion:
			return true, nil
		case input.KindKey:
			key := event.Key
			switch {
			case key.Code == uv.KeyEscape && key.Mod == 0:
				state.dismiss()
			case state.waiting:
				return true, nil
			case decision.LateAnswer && state.textMode && key.Code == 'u' && key.Mod == uv.ModCtrl:
				state.textMode = false
			case decision.LateAnswer && state.textMode && key.Code == uv.KeyBackspace:
				_, n := utf8.DecodeLastRuneInString(state.reason)
				if n > 0 {
					state.reason = state.reason[:len(state.reason)-n]
				}
			case decision.LateAnswer && state.textMode && key.Code != uv.KeyEnter && key.Mod == 0 && key.Text != "":
				state.reason += key.Text
			case decision.LateAnswer && decision.AllowText && key.Code == 't' && key.Mod == 0:
				state.textMode = true
			case decision.LateAnswer && decision.MultiSelect && key.Code == ' ' && key.Mod == 0 && state.selected != "":
				if state.checked == nil {
					state.checked = make(map[string]bool)
				}
				state.checked[state.selected] = !state.checked[state.selected]
			case !decision.LateAnswer && state.selectedReject() && decision.AllowText && key.Code == 'u' && key.Mod == uv.ModCtrl:
				state.selected, state.reason = "", ""
			case key.Code == uv.KeyEnter && key.Mod == 0:
				if answer := state.answer(); answer != nil && e.connection != nil {
					if err := e.connection.enqueue(msg{Type: "decision_answer", DecisionAnswer: answer}); err != nil {
						return true, err
					}
					state.waiting = true
				}
			case key.Code == uv.KeyUp && key.Mod == 0:
				state.moveSelection(-1)
			case key.Code == uv.KeyDown && key.Mod == 0:
				state.moveSelection(1)
			case key.Code == uv.KeyLeft && key.Mod == 0:
				state.moveChoice(-1)
			case key.Code == uv.KeyRight && key.Mod == 0:
				state.moveChoice(1)
			case key.Code == uv.KeyPgUp:
				state.scrollBy(-5)
			case key.Code == uv.KeyPgDown:
				state.scrollBy(5)
			case key.Code == uv.KeyHome && key.Mod == 0:
				state.scrollBy(-state.scroll)
			case key.Code == uv.KeyEnd && key.Mod == 0:
				state.scrollBy(state.maxScroll - state.scroll)
			case !decision.LateAnswer && state.selectedReject() && decision.AllowText && key.Code == uv.KeyBackspace:
				_, n := utf8.DecodeLastRuneInString(state.reason)
				if n > 0 {
					state.reason = state.reason[:len(state.reason)-n]
				}
			case !decision.LateAnswer && state.selectedReject() && decision.AllowText && key.Mod == 0 && key.Text != "":
				state.reason += key.Text
			case key.Code >= '1' && key.Code <= '9' && key.Mod == 0:
				state.selectOption(int(key.Code - '0'))
				state.follow = true
			}
			return true, m.paint()
		case input.KindFocus, input.KindBlur, input.KindUnknown, input.KindTerminalReport:
		}
		return false, nil
	}
	if event.Kind == input.KindMouseClick && event.Mouse.Button == uv.MouseLeft && m.regions != nil {
		for pane, r := range m.regions.AnswerRects {
			if contains(r.X, r.Y, r.W, r.H, event.Mouse.X, event.Mouse.Y) {
				state.openPane(fmt.Sprintf("p%d", pane))
				m.suppressRelease = true
				return true, m.paint()
			}
		}
	}
	if event.Kind != input.KindKey {
		return false, nil
	}
	cfg := e.snapshot.SidebarConfig
	pending := e.prefixPending()
	prefix := pending || e.snapshot.Prefix
	e.approvalPrefix = false
	for _, spec := range cfg.ActionBindings("open_guard_approval") {
		chord, err := config.ParseChord(spec)
		if err != nil || !chord.Match(event.Key, prefix) {
			continue
		}
		// Custom commands retain precedence over the default binding.
		for _, binding := range cfg.Keys.Command {
			other, err := config.ParseChord(binding.Key)
			if err == nil && other.Match(event.Key, prefix) {
				return false, nil
			}
		}
		if prefix && e.connection != nil {
			if err := e.connection.enqueue(msg{Type: "input", EndPrefix: true}); err != nil {
				return true, err
			}
		}
		state.openPane(fmt.Sprintf("p%d", e.snapshot.State.FocusedPane()))
		return true, m.paint()
	}
	// A second prefix key ends the wait: the server sends it to the pane.
	if prefixKey(cfg, event.Key) && !pending && e.connection != nil {
		e.approvalPrefix, e.prefixInput = true, e.connection.lastSentInput()+1
	}
	return false, nil
}
