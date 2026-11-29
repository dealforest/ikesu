package client

import (
	"fmt"
	"os"
	"testing"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/teststate"
	"github.com/kazuph/ikesu/internal/tui"
)

func TestMachineSidebarPickerAndReloadFromMenu(t *testing.T) {
	var path string
	h := newRightMachineHarnessConfigured(t, func(p string) string {
		path = p
		return ""
	})
	teststate.Setenv(t, config.EnvVar, path)
	m := h.m
	h.modes(0, 0, 160, 35)
	m.initMachineForms()
	t.Cleanup(m.forms.Close)

	key := func(code rune) {
		t.Helper()
		if err := m.input(input.Event{Kind: input.KindKey, Key: uv.Key{Code: code}}); err != nil {
			t.Fatal(err)
		}
	}
	painted := func() {
		t.Helper()
		if err := m.paint(); err != nil {
			t.Fatal(err)
		}
	}
	style := func() string { return m.koiInput.SidebarConfig.MachineSidebarStyle() }
	// The header first row is a real rule in rules, and blank in bands.
	rightTop := func(want string) {
		t.Helper()
		in := m.koiInput
		frame := render.ComposeMachines(in, &m.sidebar).Frame
		a := in.State.RightSidebarArea()
		if got := frame.Cell(a.X+1, a.Y+1).Content; got != want {
			t.Fatalf("right list top = %q, want %q", got, want)
		}
	}
	applicationMenu := func(label string) {
		t.Helper()
		e := m.endpoints[m.active]
		button := render.SidebarMenuRect(e.snapshot.State, true)
		if err := m.input(mouseEvent(t, fmt.Sprintf("\x1b[<0;%d;%dM", button.X+1, button.Y+1))); err != nil {
			t.Fatal(err)
		}
		h.until("main menu", func() bool { return e.snapshot.Menu != nil })
		menu := e.snapshot.Menu
		found := -1
		for i, item := range menu.Items {
			if item.Label == label {
				found = i
				break
			}
		}
		if found < 0 {
			t.Fatalf("menu missing %q", label)
		}
		r := render.MenuRect(menu, e.snapshot.State.Cols, e.snapshot.State.Rows)
		x, y := r.X+2, r.Y+2+found-render.MenuScroll(menu, e.snapshot.State.Rows)
		for _, raw := range []string{
			fmt.Sprintf("\x1b[<0;%d;%dm", button.X+1, button.Y+1),
			fmt.Sprintf("\x1b[<0;%d;%dM", x, y),
			fmt.Sprintf("\x1b[<0;%d;%dm", x, y),
		} {
			if err := m.input(mouseEvent(t, raw)); err != nil {
				t.Fatal(err)
			}
		}
	}

	// Even when the first server snapshot contains onboarding, the style picker
	// waits until that dialog is gone.
	in := *m.endpoints["local"].snapshot
	in.Dialog = &render.Dialog{Title: "ikesu", ContinueOnly: true}
	m.applyMachineSidebarStyle(&in)
	if m.sidebarStylePrompted {
		t.Fatal("picker preempted onboarding")
	}
	painted()
	if m.koiInput.Dialog == nil || m.koiInput.Dialog.Title != "Sidebar style" || style() != "rules" {
		t.Fatal("unset style did not open on first multi-machine paint")
	}
	rightTop("─")
	key(uv.KeyDown)
	if style() != "bands" {
		t.Fatal("Down did not change live preview")
	}
	rightTop(" ")
	key(uv.KeyEscape)
	if m.savedMachineSidebarStyle() != "" || m.koiInput.Dialog != nil || style() != "rules" {
		t.Fatal("Esc persisted style or left preview active")
	}
	cfg, err := config.Load()
	if err != nil || cfg.UI.MachineSidebarStyle != "" {
		t.Fatalf("Esc changed config: %s %v", cfg.UI.MachineSidebarStyle, err)
	}
	painted()
	if m.koiInput.Dialog != nil {
		t.Fatal("picker reopened in the same session after Esc")
	}

	applicationMenu(tui.SidebarStyleMenu)
	h.until("picker opened from menu", func() bool { return m.koiInput.Dialog != nil && m.koiInput.Dialog.Title == "Sidebar style" })
	panes := m.koiInput.State.PanesArea()
	r, _, _ := render.DialogRects(m.koiInput.Dialog, panes)
	if !panes.Contains(r.X, r.Y) || !panes.Contains(r.X+r.W-1, r.Y+r.H-1) {
		t.Fatalf("picker covers a sidebar: dialog=%+v panes=%+v", r, panes)
	}
	if err := m.input(mouseEvent(t, fmt.Sprintf("\x1b[<0;%d;%dM", r.X+2, r.Y+5))); err != nil {
		t.Fatal(err)
	}
	if style() != "bands" {
		t.Fatal("mouse did not change live preview")
	}
	key(uv.KeyEnter)
	h.until("bands saved", func() bool {
		return m.koiInput.Dialog == nil && m.savedMachineSidebarStyle() == "bands" && style() == "bands"
	})
	cfg, err = config.Load()
	if err != nil || cfg.UI.MachineSidebarStyle != "bands" {
		t.Fatalf("Enter did not save config: %s %v", cfg.UI.MachineSidebarStyle, err)
	}
	if err := os.WriteFile(path, []byte("onboarding=false\n[ui]\nmachine_sidebar_style='rules'\n"), 0600); err != nil {
		t.Fatal(err)
	}
	applicationMenu("reload config")
	h.until("rules reread", func() bool { return m.savedMachineSidebarStyle() == "rules" && style() == "rules" })
	rightTop("─")
}

func TestMachineSidebarRightSeparatorsSwallowClicks(t *testing.T) {
	h := newRightMachineHarness(t)
	m := h.m
	for _, style := range []string{"rules", "bands"} {
		m.settings.config.UI.MachineSidebarStyle = style
		if err := m.paint(); err != nil {
			t.Fatal(err)
		}
		before := m.active
		found := false
		top := m.koiInput.State.RightSidebarArea().Y + 1
		for _, hit := range m.sidebar.Hits {
			if !hit.Right || !hit.Rule || hit.Rect.Y <= top || hit.Rect.W <= 0 {
				continue
			}
			found = true
			raw := fmt.Sprintf("\x1b[<0;%d;%dM", hit.Rect.X+1, hit.Rect.Y+1)
			if err := m.input(mouseEvent(t, raw)); err != nil {
				t.Fatal(err)
			}
			if m.active != before || m.pending != nil || len(m.sidebar.RightCollapsed) != 0 || m.endpoints[before].snapshot.State.Active != 0 {
				t.Fatalf("%s separator changed navigation: %+v", style, hit)
			}
			break
		}
		if !found {
			t.Fatalf("missing %s right separator", style)
		}
	}
}
