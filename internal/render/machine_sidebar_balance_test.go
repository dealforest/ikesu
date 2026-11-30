package render

import (
	"fmt"
	"image"
	"os"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
)

func machineSidebarBalanceInput(t *testing.T, width int) (Input, *MachineSidebar) {
	t.Helper()
	cfg, err := config.Decode([]byte(fmt.Sprintf(`
[theme]
name = "kanagawa"
[ui]
machine_sidebar_style = "bands"
sidebar_width = %d
workspace_panel_density = "slim"
agent_panel_scope = "all"
agent_panel_sort = "spaces"
show_agent_labels_on_pane_borders = true
`, width)))
	if err != nil {
		t.Fatal(err)
	}
	makeInput := func(names [3]string) Input {
		s := model.New(t.TempDir(), 160, 52)
		s.SidebarVisible, s.SidebarSize, s.RightSidebarSize = true, width, width
		s.PaneBorders = true
		in := Input{State: s, ServerUI: true, Spin: 2, SidebarConfig: cfg, Panes: map[int]*PaneSnap{}, Git: map[int]GitStatus{}}
		s.WorkspaceDensity, s.AgentScope = cfg.WorkspaceDensity(), cfg.AgentScope()
		for range names[1:] {
			s.Apply(model.CmdNewWorkspace{Cwd: t.TempDir(), NoFocus: true})
		}
		palette := ConfigPalette(in.SidebarConfig)
		for wi, ws := range s.Workspaces {
			ws.Name, ws.CustomName = names[wi], true
			ws.Tabs[0].Name = "main"
			if wi == 0 {
				ws.Section = model.SectionFavorite
			} else {
				ws.Section = model.SectionWork
			}
			s.Apply(model.CmdSplitPane{Pane: ws.Tabs[0].Layout.Focused(), Dir: layout.Vertical, Ratio: 0.5})
			s.Apply(model.CmdNewTab{Workspace: wi, NoFocus: true})
			ws.Tabs[1].Name = "review"
			for i, pid := range ws.Tabs[0].Layout.PaneIDs() {
				status := StatusGlyph{Rune: "○", Key: "idle", Color: Green}
				if wi < 2 && i == 0 {
					status = StatusGlyph{Rune: workingRune(in.Spin), Key: "working", Color: Yellow}
				} else if wi == 2 && i == 0 {
					status = StatusGlyph{Rune: "●", Key: "blocked", Color: Red}
				}
				in.Panes[pid] = &PaneSnap{Agent: "codex", Label: "codex", Status: status}
			}
			in.Panes[ws.Tabs[1].Layout.Focused()] = &PaneSnap{Agent: "claude", Label: "claude", Status: StatusGlyph{Rune: "●", Key: "done", Color: palette.NavigatorDone}}
			in.Git[wi] = GitStatus{Branch: "feature/sidebar"}
		}
		in.Jobs = []JobRow{{ID: "j1", Label: "build-ikesu", Status: "running", CallerPane: "p1", Elapsed: "2s", Color: Yellow}}
		return in
	}
	local := makeInput([3]string{"ikesu-sidebar-layout", "dotfiles", "release-check"})
	remote := makeInput([3]string{"api-integration", "web-dashboard", "remote-build"})
	m := &MachineSidebar{Active: "local", Groups: []MachineGroup{
		{ID: "local", Label: "Local", Status: "online", Input: &local},
		{ID: "online", Label: "m4-local", Status: "online", Input: &remote},
		{ID: "connecting", Label: "m4-office", Status: "connecting"},
		{ID: "offline", Label: "m4-remote", Status: "disconnected"},
	}}
	return local, m
}

func TestMachineSidebarBalance(t *testing.T) {
	t.Parallel()
	for _, width := range []int{26, 44} {
		t.Run(fmt.Sprint(width), func(t *testing.T) {
			in, m := machineSidebarBalanceInput(t, width)
			all := m.Groups
			m.Groups = []MachineGroup{all[0], all[1], all[3]}
			base := ComposeMachines(in, m).Frame
			checkMachineSidebarBalance(t, base, in, m)
			if os.Getenv("MACHINE_SIDEBAR_DUMP") != "" {
				t.Log("Local, online, disconnected")
				dumpMachineSidebarBalance(t, base, in, m)
				t.Log("with connecting machine")
			}
			m.Groups = all
			for _, jobs := range []bool{false, true} {
				in.JobsPanel = jobs
				f := ComposeMachines(in, m).Frame
				checkMachineSidebarBalance(t, f, in, m)
				if os.Getenv("MACHINE_SIDEBAR_DUMP") != "" {
					dumpMachineSidebarBalance(t, f, in, m)
				}
			}
			in.JobsPanel = false
			m.Collapsed = map[string]bool{"online": true}
			m.RightCollapsed = m.Collapsed
			checkMachineSidebarBalance(t, ComposeMachines(in, m).Frame, in, m)
			m.Collapsed, m.RightCollapsed = nil, nil

			plain := ComposeMachines(in, m).Frame
			list := RightSidebarListRect(in.State, in.RightSidebarPanel)
			listRows := 0
			for _, hit := range m.Hits {
				if hit.Right {
					listRows = max(listRows, hit.Rect.Y+1-list.Y)
				}
			}
			checkMachineSidebarBalanceKoi(t, plain, in, m)
			checkMachineSidebarBalancePluginRules(t, in, m)

			in.State.Rows = 19
			m.RightScroll = 1 // The first working agent now starts the list.
			scrolled := ComposeMachines(in, m).Frame
			if want := listRows - RightSidebarListRect(in.State, in.RightSidebarPanel).H; m.RightMaxScroll != want {
				t.Fatalf("right scroll limit = %d, want %d", m.RightMaxScroll, want)
			}
			a := in.State.RightSidebarArea()
			for x := a.X + 1; x < a.X+a.W; x++ {
				if got := scrolled.Cell(x, a.Y+1).Content; got != " " {
					t.Fatalf("scrolled list overwrote the fixed row at column %d: %q", x-a.X+1, got)
				}
			}
			if got := scrolled.Cell(a.X+3, a.Y+2).Content; got != workingRune(in.Spin) {
				t.Fatalf("first scrolled agent status = %q", got)
			}
			for _, hit := range m.Hits {
				if hit.Right && hit.Rect.Y == a.Y+1 && (!hit.Rule || hit.Row.Kind != RowBlank) {
					t.Fatalf("scrolled content captured a click on the fixed row: %+v", hit)
				}
			}
			if os.Getenv("MACHINE_SIDEBAR_DUMP") != "" {
				t.Log("short screen, right scroll=1")
				dumpMachineSidebarBalance(t, scrolled, in, m)
			}
		})
	}
}

func TestKoiMachineHeadingSamples(t *testing.T) {
	t.Parallel()
	for _, width := range []int{26, 44} {
		t.Run(fmt.Sprint(width), func(t *testing.T) {
			t.Parallel()
			in, m := machineSidebarBalanceInput(t, width)
			m.Groups = append(m.Groups[:2], m.Groups[3])
			m.Groups[2].DisconnectedKoiSpaces = []int{1}
			plain := ComposeMachines(in, m).Frame
			hits := append([]MachineHit(nil), m.Hits...)
			scrollLimit := m.MaxScroll
			checkMachineSidebarBalanceKoi(t, plain, in, m)

			in.Koi, in.KoiTime = true, 5
			painted := ComposeMachines(in, m).Frame
			if !reflect.DeepEqual(hits, m.Hits) || m.MaxScroll != scrollLimit {
				t.Fatal("koi changed row spacing or hit targets")
			}
			var connect layout.Rect
			for _, hit := range hits {
				if hit.Connect {
					connect = hit.Rect
				}
			}
			found, visible := false, false
			for _, fish := range painted.KoiScene.Mini {
				if fish.Agent.ID != "mini:offline:header:1" {
					continue
				}
				found = true
				for x := fish.Lane.X; x < connect.X; x++ {
					visible = visible || *plain.Cell(x, connect.Y) != *painted.Cell(x, connect.Y)
				}
			}
			// At width 26, the whole lane is behind [connect].
			if !found || visible != (width == 44) {
				t.Fatalf("m4-remote koi: in scene=%t, visible outside the button=%t", found, visible)
			}
			in.KoiKitty, in.KoiCellW, in.KoiCellH = true, 8, 16
			// Fish enter through the right edge, over the button.
			in.KoiMotion = map[string]koiMotion{}
			kitty := ComposeMachines(in, m).Frame
			in.KoiMotion = kitty.KoiScene.motion
			in.KoiTime += KoiInterval.Seconds()
			tick := AnimateKoi(kitty.KoiScene, in)
			sectionOverlap, connectOverlap := false, false
			for _, g := range tick.Graphics {
				if g.Pane != koiMiniPane {
					continue
				}
				connectOverlap = connectOverlap || connect.Contains(g.Placement.X, g.Placement.Y)
				for _, hit := range hits {
					sectionOverlap = sectionOverlap || hit.SectionNew.Contains(g.Placement.X, g.Placement.Y)
				}
			}
			if !connectOverlap || !sectionOverlap {
				t.Fatalf("Kitty koi did not cross buttons: connect=%t group=%t", connectOverlap, sectionOverlap)
			}
			area := SidebarWorkspaceRect(in.State)
			for _, frame := range []*Frame{plain, painted} {
				var rows []string
				for y := area.Y; y <= connect.Y; y++ {
					rows = append(rows, strings.TrimRight(machineSidebarBalanceLine(frame, area.X, y, area.W), " "))
				}
				t.Logf("koi=%t\n%s", frame == painted, strings.Join(rows, "\n"))
			}
		})
	}
}

func checkMachineSidebarBalance(t *testing.T, f *Frame, in Input, m *MachineSidebar) {
	t.Helper()
	band := machineSidebarTint(f.Palette.PanelBG, f.Palette.Text, 32)
	selection := machineSidebarTint(f.Palette.PanelBG, f.Palette.Text, 13)
	left, right := in.State.SidebarArea(), in.State.RightSidebarArea()
	bands := map[bool]int{}
	spinners := map[image.Point]bool{}
	previous := map[bool]MachineHit{}
	for _, hit := range m.Hits {
		if hit.IsHeaderButton() || hit.Rule {
			continue
		}
		prev := previous[hit.Right]
		previous[hit.Right] = hit
		r := hit.Rect
		if hit.Header {
			bands[hit.Right]++
			if bands[hit.Right] > 1 {
				if r.Y != prev.Rect.Y+3 {
					t.Fatalf("expected two blank rows before machine %s (right=%t)", hit.Machine, hit.Right)
				}
				for y := prev.Rect.Y + 1; y < r.Y; y++ {
					if strings.TrimSpace(machineSidebarBalanceLine(f, r.X, y, r.W)) != "" {
						t.Fatalf("machine %s separator is not blank at row %d (right=%t)", hit.Machine, y, hit.Right)
					}
				}
			}
			background := band
			if hit.Right {
				background = persistentBackground(in.SidebarConfig)
			}
			for x := r.X; x < r.X+r.W; x++ {
				if got := f.Cell(x, r.Y).Style.Bg; got != background {
					t.Fatalf("heading background at (%d,%d) = %v, want %v", x, r.Y, got, background)
				}
			}
			glyph := map[string]string{"local": " ", "online": "●", "connecting": "●", "offline": "○"}[hit.Machine]
			statusColumn, labelColumn := 3, 6
			if hit.Machine == "connecting" && !hit.Right && left.W == 26 {
				statusColumn, labelColumn = 2, 4
			}
			if got := f.Cell(r.X+statusColumn, r.Y).Content; got != glyph {
				t.Fatalf("machine status column for %s = %q, want %q", hit.Machine, got, glyph)
			}
			labelInitial := "m"
			if hit.Machine == "local" {
				labelInitial = "L"
			}
			if got := f.Cell(r.X+labelColumn, r.Y).Content; got != labelInitial {
				t.Fatalf("machine name starts with %q at the label column", got)
			}
			if hit.Right {
				want := "▾"
				if hit.Machine == "offline" || m.RightCollapsed[hit.Machine] {
					want = "▸"
				}
				if got := f.Cell(r.X, r.Y).Content; got != want || !hit.Fold {
					t.Fatalf("right heading fold at %+v = %q, want %q and a fold target", hit, got, want)
				}
			}
		} else if hit.Right {
			if m.RightCollapsed[hit.Machine] {
				t.Fatalf("folded right heading still has a body row: %+v", hit)
			}
			if prev.Header && r.Y != prev.Rect.Y+1 {
				t.Fatalf("first right row should immediately follow its heading: %+v", hit)
			}
			switch hit.Row.Kind {
			case RowAgent:
				if hit.Row.Line == 0 {
					p := image.Pt(right.X+3, r.Y)
					status := machineSidebarBalanceGroup(m, hit.Machine).Panes[hit.Row.Pane].Status
					if c := f.Cell(p.X, p.Y); c.Content != status.Rune || c.Style.Fg != f.ThemeColor(status.Color) {
						t.Fatalf("agent status at %v = %+v, want %+v", p, c, status)
					}
					spinners[p] = status.Key == "working"
				}
			case RowJob:
				if text := machineSidebarBalanceLine(f, r.X, r.Y, r.W); !strings.HasPrefix(text, "  run") || !strings.Contains(text, "build-ikesu") {
					t.Fatalf("job row = %q", text)
				}
			}
		} else {
			if r.X != left.X+1 || f.Cell(left.X, r.Y).Content != "│" || f.Cell(left.X, r.Y).Style.Fg != f.Palette.Dim {
				t.Fatalf("left guide or indentation is missing for %+v", hit)
			}
			switch hit.Row.Kind {
			case RowSection:
				if got := f.Cell(left.X+2, r.Y).Content; got != "▾" {
					t.Fatalf("section fold column = %q", got)
				}
				if got := machineSidebarBalanceLine(f, left.X+4, r.Y, 13); !strings.HasPrefix(got, hit.Row.Section.Label()) {
					t.Fatalf("section label column = %q", got)
				}
			case RowWorkspace, RowGit:
				if prev.Row.Kind == RowSection && (hit.Row.Kind != RowWorkspace || r.Y != prev.Rect.Y+1) {
					t.Fatalf("first card should immediately follow its group heading: %+v", hit)
				}
				source := *machineSidebarBalanceGroup(m, hit.Machine)
				status := wsGlyph(source.State, hit.Row.Ws, source)
				x := left.X + 2
				if hit.Row.Kind == RowGit {
					x = left.X + 4
				}
				if c := f.Cell(x, r.Y); c.Content != status.Rune || c.Style.Fg != f.ThemeColor(status.Color) {
					t.Fatalf("card status at (%d,%d) = %+v, want %+v", x, r.Y, c, status)
				}
				spinners[image.Pt(x, r.Y)] = status.Key == "working"
				if hit.Machine == "local" && hit.Row.Ws == in.State.Active {
					for x := r.X; x < r.X+r.W; x++ {
						if got := f.Cell(x, r.Y).Style.Bg; got != selection {
							t.Fatalf("active card background at (%d,%d) = %v", x, r.Y, got)
						}
					}
					if hit.Row.Kind == RowWorkspace {
						name := "ikesu-sidebar-layout"
						if left.W == 26 {
							name = "ikesu-sidebar-layo…"
						}
						if got := machineSidebarBalanceLine(f, r.X, r.Y, r.W); !strings.Contains(got, name) {
							t.Fatalf("active space name in %q, want %q", got, name)
						}
					}
				}
			}
		}
	}
	if bands[false] != len(m.Groups) || bands[true] != len(m.Groups) {
		t.Fatalf("expected %d bands on each side, got %v", len(m.Groups), bands)
	}
	for _, a := range []layout.Rect{left, right} {
		for y := a.Y; y < a.Y+a.H; y++ {
			for x := a.X; x < a.X+a.W; x++ {
				switch f.Cell(x, y).Content {
				case "─":
					t.Fatalf("sidebar rule at (%d,%d)", x, y)
				case workingRune(in.Spin):
					if spinners[image.Pt(x, y)] {
						continue
					}
					t.Fatalf("spinner in an unrelated cell (%d,%d)", x, y)
				}
			}
		}
	}
}

func checkMachineSidebarBalancePluginRules(t *testing.T, in Input, m *MachineSidebar) {
	t.Helper()
	p := &SidebarPanel{Rules: true, Sections: []SidebarPanelSection{
		{Title: "Usage", Lines: []SidebarPanelLine{{Text: "plugin output"}}},
		{Title: "Checks", Collapsed: true},
	}}
	s := *in.State
	s.SidebarPanelRows = SidebarPanelRows(p, s.SidebarArea().H-5)
	in.State, in.SidebarPanel, in.RightSidebarPanel = &s, p, p
	local := Compose(in).Frame
	grouped := ComposeMachines(in, m).Frame
	for _, r := range []layout.Rect{leftSidebarPanelRect(&s), RightSidebarPanelRect(&s, p)} {
		for y := r.Y; y < r.Y+r.H; y++ {
			want := strings.ReplaceAll(machineSidebarBalanceLine(local, r.X, y, r.W), "─", " ")
			if got := machineSidebarBalanceLine(grouped, r.X, y, r.W); got != want {
				t.Fatalf("plugin panel row at %d,%d = %q, want %q", r.X, y, got, want)
			}
		}
	}
}

func machineSidebarBalanceGroup(m *MachineSidebar, machine string) *Input {
	for _, g := range m.Groups {
		if g.ID == machine {
			return g.Input
		}
	}
	return nil
}

func machineSidebarBalanceLine(f *Frame, x, y, width int) string {
	var b strings.Builder
	for col := x; col < x+width; col++ {
		b.WriteString(f.Cell(col, y).Content)
	}
	return b.String()
}

func checkMachineSidebarBalanceKoi(t *testing.T, plain *Frame, in Input, m *MachineSidebar) {
	t.Helper()
	in.Koi, in.KoiTime = true, 3
	on := true
	in.SidebarConfig.UI.Koi = &on
	in.KoiCellW, in.KoiCellH = 8, 16
	a := in.State.RightSidebarArea()
	in.KoiRipple = &KoiRipple{X: float64(a.X + a.W/2), Y: 30, Start: 2.4, Time: 3}
	octants := ComposeMachines(in, m).Frame
	leftLanes := map[int]layout.Rect{}
	buttons := map[int]layout.Rect{}
	for _, hit := range m.Hits {
		if !hit.Right && hit.IsHeaderButton() {
			buttons[hit.Rect.Y] = hit.Rect
		}
		if !hit.Right && hit.SectionNew.W > 0 {
			buttons[hit.Rect.Y] = hit.SectionNew
		}
	}
	for _, band := range octants.KoiScene.Bands {
		leftLanes[band.Lane.Y] = band.Lane
		if strings.HasSuffix(band.ID, ":header") {
			continue
		}
		found := false
		for _, hit := range m.Hits {
			if !hit.Right && hit.Row.Kind == RowSection && band.ID == "mini:"+hit.Machine+":"+string(hit.Row.Section) {
				found = true
				start := hit.Rect.X + 4 + ansi.StringWidth(hit.Row.Section.Label())
				want := layout.Rect{X: start, Y: hit.Rect.Y, W: hit.Rect.X + hit.Rect.W - start, H: 1}
				if band.Lane != want || band.Capacity != max(1, want.W/8) || !want.Contains(hit.SectionNew.X, hit.Rect.Y) {
					t.Fatalf("group koi lane = %+v, want %+v across button %+v", band, want, hit.SectionNew)
				}
			}
		}
		if !found {
			t.Fatalf("koi band has no section heading: %s", band.ID)
		}
	}
	band := machineSidebarTint(plain.Palette.PanelBG, plain.Palette.Text, 32)
	left := in.State.SidebarArea()
	for _, area := range []layout.Rect{left, a} {
		for y := area.Y; y < area.Y+area.H; y++ {
			for x := area.X; x < area.X+area.W; x++ {
				c, painted := plain.Cell(x, y), octants.Cell(x, y)
				lane := leftLanes[y]
				onLeftLane := x >= lane.X && x < lane.X+lane.W
				preserveBackground := area == left || c.Style.Bg == band
				// Pond fish swim from the divider; only the fixed rows stay clear, and
				// status glyphs are protected by the non-blank check.
				rightFixed := area == a && y <= a.Y+1
				protected := c.Content != " " || c.Width != 1 || preserveBackground && !onLeftLane || rightFixed
				if preserveBackground && c.Style.Bg != painted.Style.Bg || protected && *c != *painted {
					t.Fatalf("octant koi changed protected cell (%d,%d): %q", x, y, c.Content)
				}
			}
		}
	}
	if os.Getenv("MACHINE_SIDEBAR_DUMP") != "" {
		t.Log("koi enabled")
		dumpMachineSidebarBalance(t, octants, in, m)
	}
	in.KoiKitty = true
	kitty := ComposeMachines(in, m).Frame
	// Also check reused geometry, as decoration-only ticks bypass frame composition.
	for _, f := range []*Frame{kitty, AnimateKoi(kitty.KoiScene, in)} {
		drawn := map[int]bool{}
		for _, g := range f.Graphics {
			if !g.Koi {
				continue
			}
			drawn[g.Pane] = true
			p := g.Placement
			cw, ch := in.KoiCellW, in.KoiCellH
			x, y := p.X*cw+p.OffsetX, p.Y*ch+p.OffsetY
			w, h := p.Cols*cw, p.Rows*ch
			if p.Cols == 0 {
				w, h = g.Source.Dx(), g.Source.Dy()
			}
			// Pond fish and ripples sit behind the text (Z<0), so they may pass
			// under status glyphs on their way out of the divider.
			if g.Pane != koiMiniPane && p.Z >= 0 {
				t.Fatalf("pond decoration above the text: %+v", p)
			}
			for row := y / ch; row < (y+h+ch-1)/ch; row++ {
				for col := x / cw; col < (x+w+cw-1)/cw; col++ {
					c := plain.Cell(col, row)
					lane := leftLanes[row]
					onLeftLane := g.Pane == koiMiniPane && col >= lane.X && col < lane.X+lane.W
					if c == nil || c.Style.Bg == band && !onLeftLane || c.Content == "│" || g.Pane == koiMiniPane && c.Content == workingRune(in.Spin) ||
						g.Pane == koiMiniPane && (!onLeftLane || c.Content != " " && !buttons[row].Contains(col, row) || p.Z >= 0) ||
						g.Pane != koiMiniPane && row < a.Y+2 {
						t.Fatalf("Kitty decoration overlays cell (%d,%d): %+v, placement=%+v", col, row, c, p)
					}
				}
			}
		}
		if !drawn[koiMiniPane] || !drawn[koiPondPane] || !drawn[koiRipplePane] {
			t.Fatalf("expected section koi, pond koi and ripple, got %v", drawn)
		}
	}
	// The remote connection changes color on its own clock with the spinner frame held.
	m.ConnectionBlinkTime = time.Unix(0, int64(MachineConnectionBlinkInterval))
	dim := ComposeMachines(in, m).Frame
	m.ConnectionBlinkTime = time.Time{}
	for _, hit := range m.Hits {
		if hit.Header && hit.Machine == "connecting" {
			x, y := hit.Rect.X+3, hit.Rect.Y
			if !hit.Right && in.State.SidebarArea().W == 26 {
				x--
			}
			if a, b := plain.Cell(x, y), dim.Cell(x, y); a.Content != b.Content || a.Style.Fg == b.Style.Fg {
				t.Fatalf("connection blink moved or left the icon unchanged at (%d,%d)", x, y)
			}
		}
	}
}

func dumpMachineSidebarBalance(t *testing.T, f *Frame, in Input, m *MachineSidebar) {
	t.Helper()
	for _, right := range []bool{false, true} {
		a := in.State.SidebarArea()
		if right {
			a = in.State.RightSidebarArea()
		} else if in.JobsPanel {
			continue
		}
		end := a.Y
		for _, hit := range m.Hits {
			if hit.Right == right {
				end = max(end, hit.Rect.Y)
			}
		}
		var out strings.Builder
		fmt.Fprintf(&out, "jobs=%t right=%t (1-based screen rows and sidebar columns)\n", in.JobsPanel, right)
		for y := a.Y; y <= end; y++ {
			var row, colors strings.Builder
			for x := a.X; x < a.X+a.W; x++ {
				c := f.Cell(x, y)
				row.WriteString(c.Content)
				band := c.Style.Bg == machineSidebarTint(f.Palette.PanelBG, f.Palette.Text, 32)
				selected := c.Style.Bg == machineSidebarTint(f.Palette.PanelBG, f.Palette.Text, 13)
				if (band || selected) && (x == a.X || f.Cell(x-1, y).Style.Bg != c.Style.Bg) {
					fmt.Fprintf(&colors, " bg@%d=%s", x-a.X+1, machineColorHex(c.Style.Bg))
				}
				if strings.Contains("│▸▾○●"+workingRune(in.Spin), c.Content) && c.Content != "" && c.Style.Fg != nil {
					fmt.Fprintf(&colors, " %s@%d=%s", c.Content, x-a.X+1, machineColorHex(c.Style.Fg))
				}
			}
			fmt.Fprintf(&out, "%02d |%s|%s\n", y+1, row.String(), colors.String())
		}
		t.Log("\n" + out.String())
	}
}
