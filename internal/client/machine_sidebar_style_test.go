package client

import (
	"fmt"
	"os"
	"strings"
	"testing"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/api"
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
	if m.sidebarStyleStartupChecked {
		t.Fatal("picker preempted onboarding")
	}
	painted()
	if m.koiInput.Dialog == nil || m.koiInput.Dialog.Title != "Sidebar style" || style() != "rules" {
		t.Fatal("unset style did not open on first multi-machine paint")
	}
	if d := m.koiInput.Dialog; d.Confirm != "apply" || d.Cancel != "cancel" {
		t.Fatalf("mixed-language actions: %q / %q", d.Confirm, d.Cancel)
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

func loadMachineSidebarFixture(t *testing.T, style string, native bool) (*rightMachineHarness, string) {
	t.Helper()
	return loadMachineSidebarFixtureWidth(t, style, native, 160)
}

func loadMachineSidebarFixtureWidth(t *testing.T, style string, native bool, cols int) (*rightMachineHarness, string) {
	t.Helper()
	var path string
	h := newRightMachineHarnessConfigured(t, func(p string) string {
		path = p
		return ""
	})
	teststate.Setenv(t, config.EnvVar, path)
	reloadMachineSidebarFixture(t, h, path, style, native)
	h.modes(0, 0, cols, 35)
	h.m.initMachineForms()
	t.Cleanup(h.m.forms.Close)
	if err := h.m.paint(); err != nil {
		t.Fatal(err)
	}
	return h, path
}

func reloadMachineSidebarFixture(t *testing.T, h *rightMachineHarness, path, style string, native bool) {
	t.Helper()
	text := fmt.Sprintf("onboarding=false\n[ui]\nnative_menus=%t\n", native)
	if style != "" {
		text += fmt.Sprintf("machine_sidebar_style=%q\n", style)
	}
	if err := os.WriteFile(path, []byte(text), 0600); err != nil {
		t.Fatal(err)
	}
	h.api("local", api.MethodServerReloadConfig, api.EmptyParams{})
	h.until("external config reload", func() bool {
		return h.m.savedMachineSidebarStyle() == style && h.m.settings.config.UI.NativeMenus == native
	})
}

func TestMachineSidebarPickerKeepsPreviewAcrossExternalReload(t *testing.T) {
	for _, tc := range []struct{ name, key, want string }{
		{"enter", "\r", "rules"},
		{"escape", "\x1b", "bands"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h, path := loadMachineSidebarFixture(t, "rules", false)
			m := h.m
			if err := m.machineFormRequest(tui.SidebarStyleAction); err != nil {
				t.Fatal(err)
			}
			if err := m.paint(); err != nil {
				t.Fatal(err)
			}
			reloadMachineSidebarFixture(t, h, path, "bands", false)
			in := m.koiInput
			if in.Dialog == nil || !strings.HasPrefix(in.Dialog.Lines[0], "› rules") || strings.HasPrefix(in.Dialog.Lines[1], "›") {
				t.Fatalf("selection lost after external reload: %+v", in.Dialog)
			}
			frame := render.ComposeMachines(in, &m.sidebar).Frame
			right := in.State.RightSidebarArea()
			if got := frame.Cell(right.X+1, right.Y+1).Content; got != "─" {
				t.Fatalf("marker still selects rules but sidebar starts with %q", got)
			}
			if err := m.input(mouseEventKey(t, tc.key)); err != nil {
				t.Fatal(err)
			}
			h.until("picker closed", func() bool { return m.koiInput.Dialog == nil && m.savedMachineSidebarStyle() == tc.want })
			c, err := config.Load()
			if err != nil || c.UI.MachineSidebarStyle != tc.want || m.koiInput.SidebarConfig.MachineSidebarStyle() != tc.want {
				t.Fatalf("file=%q view=%q want %q, err=%v", c.UI.MachineSidebarStyle, m.koiInput.SidebarConfig.MachineSidebarStyle(), tc.want, err)
			}
		})
	}
}

func TestMachineSidebarReloadUnsetPromptsOnlyOnNextStartup(t *testing.T) {
	h, path := loadMachineSidebarFixture(t, "bands", false)
	m := h.m
	if !m.sidebarStyleStartupChecked || m.koiInput.Dialog != nil {
		t.Fatal("explicit style did not complete the startup decision")
	}
	reloadMachineSidebarFixture(t, h, path, "", false)
	if m.koiInput.Dialog != nil || m.koiInput.SidebarConfig.MachineSidebarStyle() != "rules" {
		t.Fatal("reload of unset style did not return to rules without a dialog")
	}
	restarted := &machineClient{ctx: m.ctx, session: m.session, order: m.order, settings: m.settings}
	restarted.initMachineForms()
	t.Cleanup(restarted.forms.Close)
	in := *m.endpoints["local"].snapshot
	restarted.applyMachineSidebarStyle(&in)
	restarted.forms.Overlay(&in)
	if in.Dialog == nil || !strings.HasPrefix(in.Dialog.Lines[0], "› rules") {
		t.Fatalf("next client did not prompt for unset style: %+v", in.Dialog)
	}
}

func TestMachineSidebarNativeMenuUsesPCStyleWithoutPicker(t *testing.T) {
	for _, style := range []string{"rules", "bands"} {
		t.Run(style, func(t *testing.T) {
			h, _ := loadMachineSidebarFixture(t, style, true)
			m := h.m
			e := m.endpoints[m.active]
			button := render.SidebarMenuRect(e.snapshot.State, true)
			clickCell(t, h, button.X, button.Y)
			h.until("Android main menu", func() bool { return e.snapshot.Menu != nil })
			assertMenu := func(menu *render.Menu) {
				t.Helper()
				if menu == nil {
					t.Fatal("missing main menu")
				}
				seenMachine := false
				for _, item := range menu.Items {
					if item.Label == tui.SidebarStyleMenu {
						t.Fatal("Android menu offered sidebar style")
					}
					seenMachine = seenMachine || item.Label == "add machine..."
				}
				if !seenMachine {
					t.Fatal("fixture did not open the machine-capable main menu")
				}
			}
			assertMenu(e.snapshot.Menu)
			if err := m.input(mouseEventKey(t, "\x1b")); err != nil {
				t.Fatal(err)
			}
			h.until("main menu dismissed", func() bool { return e.snapshot.Menu == nil })
			if err := m.forms.Open("menu", e.snapshot.State); err != nil {
				t.Fatal(err)
			}
			fallback := *e.snapshot
			m.forms.Overlay(&fallback)
			assertMenu(fallback.Menu)
			m.forms.Input(mouseEventKey(t, "\x1b"), e.snapshot.State)

			// An older server may still offer the command. The client also refuses it.
			m.event(endpointEvent{id: m.active, attempt: e.attempt, message: msg{Type: "machine_menu", MachineAction: tui.SidebarStyleAction}})
			in := m.koiInput
			if in.Dialog != nil || in.Menu != nil || in.SidebarConfig.MachineSidebarStyle() != style || m.sidebarStylePreview != "" {
				t.Fatalf("Android request opened a picker or changed %s: dialog=%v menu=%v style=%q", style, in.Dialog, in.Menu, in.SidebarConfig.MachineSidebarStyle())
			}
			frame := render.ComposeMachines(in, &m.sidebar).Frame
			for _, hit := range m.sidebar.Hits {
				if hit.Right || !hit.Header || hit.Machine != "remote" {
					continue
				}
				r := hit.Rect
				want := "─"
				if style == "bands" {
					want = " "
				}
				if got := frame.Cell(r.X, r.Y-1).Content; got != want {
					t.Fatalf("PC style %s rendered incorrect separator %q", style, got)
				}
				return
			}
			t.Fatal("remote group missing from Android composition")
		})
	}
}

func TestMachineSidebarNativeStartupUsesRulesAtBothWidths(t *testing.T) {
	for _, cols := range []int{48, 160} {
		t.Run(fmt.Sprint(cols), func(t *testing.T) {
			h, _ := loadMachineSidebarFixtureWidth(t, "", true, cols)
			m := h.m
			in := m.koiInput
			if in.State.Cols != cols || in.State.Mobile() != (cols == 48) || !m.sidebarStyleStartupChecked {
				t.Fatalf("startup fixture has wrong viewport: cols=%d mobile=%t checked=%t", in.State.Cols, in.State.Mobile(), m.sidebarStyleStartupChecked)
			}
			if in.Dialog != nil || in.Menu != nil || in.SidebarConfig.MachineSidebarStyle() != "rules" || m.sidebarStylePreview != "" {
				t.Fatalf("Android startup opened a picker or changed rules at width %d", cols)
			}
		})
	}
}
