package client

import (
	"encoding/base64"
	"encoding/json"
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
	var path string
	h := newRightMachineHarnessConfigured(t, func(p string) string {
		path = p
		return ""
	})
	teststate.Setenv(t, config.EnvVar, path)
	reloadMachineSidebarFixture(t, h, path, style, native)
	h.m.initMachineForms()
	t.Cleanup(h.m.forms.Close)
	h.modes(0, 0, 160, 35)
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

func TestMachineSidebarNativeMenuTapPreviewsThenApplies(t *testing.T) {
	h, _ := loadMachineSidebarFixture(t, "rules", true)
	m := h.m
	readMenu := func(offset int64) map[string]any {
		t.Helper()
		data, err := os.ReadFile(m.out.Name())
		if err != nil {
			t.Fatal(err)
		}
		matches := clientNativeOSC.FindAllSubmatch(data[offset:], -1)
		for i := len(matches) - 1; i >= 0; i-- {
			raw, err := base64.StdEncoding.DecodeString(string(matches[i][1]))
			if err != nil {
				t.Fatal(err)
			}
			var menu map[string]any
			if err = json.Unmarshal(raw, &menu); err != nil {
				t.Fatal(err)
			}
			if menu["kind"] == "menu" && menu["title"] == "Sidebar style" {
				return menu
			}
		}
		t.Fatal("sidebar picker did not announce a native list")
		return nil
	}
	offset := func() int64 {
		t.Helper()
		n, err := m.out.Seek(0, 1)
		if err != nil {
			t.Fatal(err)
		}
		return n
	}
	key := func(raw string) {
		t.Helper()
		if err := m.input(mouseEventKey(t, raw)); err != nil {
			t.Fatal(err)
		}
	}
	begin := offset()
	if err := m.machineFormRequest(tui.SidebarStyleAction); err != nil {
		t.Fatal(err)
	}
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}
	menu := readMenu(begin)
	items := menu["items"].([]any)
	if menu["sel"] != float64(0) || len(items) != 3 {
		t.Fatalf("native list: %+v", menu)
	}
	for i, label := range []string{"rules", "bands", "apply"} {
		if item := items[i].(map[string]any); item["label"] != label || item["disabled"] != false {
			t.Fatalf("item %d: %+v", i, item)
		}
	}
	// The Android list dispatches one arrow at a time, then Enter on the tapped row.
	begin = offset()
	key("\x1b[B")
	if menu = readMenu(begin); menu["sel"] != float64(1) {
		t.Fatalf("arrow did not reach bands: %+v", menu)
	}
	begin = offset()
	key("\r")
	menu = readMenu(begin)
	if menu["sel"] != float64(2) || menu["items"].([]any)[1].(map[string]any)["status"] != "Previewing" {
		t.Fatalf("bands tap did not return a preview and apply choice: %+v", menu)
	}
	c, err := config.Load()
	if err != nil || c.UI.MachineSidebarStyle != "rules" || m.koiInput.SidebarConfig.MachineSidebarStyle() != "bands" {
		t.Fatalf("preview persisted early or did not render: file=%q err=%v view=%q", c.UI.MachineSidebarStyle, err, m.koiInput.SidebarConfig.MachineSidebarStyle())
	}
	frame := render.ComposeMachines(m.koiInput, &m.sidebar).Frame
	right := m.koiInput.State.RightSidebarArea()
	if got := frame.Cell(right.X+1, right.Y+1).Content; got != " " {
		t.Fatalf("bands preview did not replace rule: %q", got)
	}
	key("\r")
	h.until("native apply saved", func() bool { return m.koiInput.Menu == nil && m.savedMachineSidebarStyle() == "bands" })
	c, err = config.Load()
	if err != nil || c.UI.MachineSidebarStyle != "bands" {
		t.Fatalf("native apply did not write bands: %q %v", c.UI.MachineSidebarStyle, err)
	}
}
