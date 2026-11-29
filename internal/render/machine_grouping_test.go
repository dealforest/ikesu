package render

import (
	"fmt"
	"image/color"
	"reflect"
	"strings"
	"testing"
	"time"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/cellwidth"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/machine"
	"github.com/kazuph/ikesu/internal/model"
)

func TestMachineSidebarGroupsUseBandsAndGuides(t *testing.T) {
	t.Parallel()
	local, remote := continuousInput(t, true, true), continuousInput(t, true, true)
	local.SidebarConfig.UI.MachineSidebarStyle = "bands"
	local.SidebarConfig.Theme.Name = "kanagawa"
	local.State.Workspaces[0].Name, local.State.Workspaces[0].Section = "ikesu", model.SectionFavorite
	local.State.Workspaces[1].Name, local.State.Workspaces[1].Section = "dotfiles", model.SectionWork
	remote.State.Workspaces[0].Name, remote.State.Workspaces[0].Section = "api", model.SectionFavorite
	remote.State.Workspaces[1].Name = "web"
	remote.State.Apply(model.CmdToggleSection{Section: model.SectionFavorite})
	m := MachineSidebar{Active: "local", Groups: []MachineGroup{
		{ID: "local", Label: "Local", Status: "online", Input: &local},
		{ID: "online", Label: "m4-local", Status: "online", Input: &remote},
		{ID: "connecting", Label: "m4-office", Status: "connecting"},
		{ID: "approval", Label: "Gate", Status: "awaiting approval"},
		{ID: "offline", Label: "m4-remote", Status: "disconnected"},
	}}
	for _, width := range []int{44, 24, 19, 18, 10, 2} {
		continuousWidth(local, width)
		f := ComposeMachines(local, &m).Frame
		area := SidebarViewForInput(local).Workspace.Rect
		indent := 0
		if width > 18 {
			indent = 1
		}
		left := map[string]int{}
		var rightHeadings strings.Builder
		lastContent := area.Y - 1
		kinds := map[SidebarRowKind]bool{}
		foldedHeadings := 0
		for _, hit := range m.Hits {
			x, y := hit.Rect.X, hit.Rect.Y
			if hit.Header && f.Cell(x, y).Content == "▌" {
				t.Fatalf("width=%d band still has a marker: %+v", width, hit)
			}
			if hit.Right {
				if hit.Row.Kind == RowJob && (x != local.State.RightSidebarArea().X+1 || f.Cell(x, y).Content == "│") {
					t.Fatalf("width=%d right job row is indented: %+v", width, hit)
				}
				if hit.Fold && (width == 44 || width == 24) {
					var row strings.Builder
					for col := x; col < x+hit.Rect.W; col++ {
						row.WriteString(f.Cell(col, y).Content)
					}
					rightHeadings.WriteString(strings.TrimRight(row.String(), " ") + "\n")
				}
				continue
			}
			if hit.IsHeaderButton() {
				continue
			}
			if hit.Header {
				left[hit.Machine] = y
				wantY := lastContent + 3
				if hit.Machine == "local" {
					wantY = area.Y
				}
				if x != area.X || hit.Rect.W != area.W || y != wantY {
					t.Fatalf("width=%d band misplaced: %+v, want y=%d", width, hit, wantY)
				}
				for row := lastContent + 1; row < y; row++ {
					for col := x; col < x+area.W; col++ {
						if got := f.Cell(col, row).Content; got != " " {
							t.Fatalf("width=%d separator is not blank at %d,%d: %q", width, col, row, got)
						}
					}
				}
			} else {
				kinds[hit.Row.Kind] = true
				guide := f.Cell(area.X, y)
				if hit.Machine == "offline" || x != area.X+indent || hit.Rect.W != area.W-indent ||
					(indent == 1 && (guide.Content != "│" || guide.Style.Fg != f.Palette.Dim)) ||
					(indent == 0 && guide.Content == "│") {
					t.Fatalf("width=%d wrong guide or row geometry: %+v, cell=%+v", width, hit, guide)
				}
				wantY := lastContent + 1
				if hit.Row.Kind == RowSection {
					wantY++
					glyph := f.Cell(x+indent, y)
					collapsed := hit.Machine == "online" && hit.Row.Section == model.SectionFavorite
					if collapsed {
						foldedHeadings++
					}
					if glyph.Content != foldGlyph(collapsed) || glyph.Style.Fg != f.Palette.Dim {
						t.Fatalf("width=%d wrong group fold glyph: %+v", width, hit)
					}
					if button := hit.SectionNew; button.W > 0 {
						for i, ch := range "[new]" {
							cell := f.Cell(button.X+i, y)
							if cell.Content != string(ch) || cell.Style.Fg != f.Palette.Dim {
								t.Fatalf("width=%d group button missing or too prominent: %+v", width, hit)
							}
						}
					} else if width >= 24 {
						t.Fatalf("width=%d group button missing despite available room: %+v", width, hit)
					}
				}
				if y != wantY {
					t.Fatalf("width=%d unexpected row spacing: %+v, want y=%d", width, hit, wantY)
				}
				for row := lastContent + 1; row < y; row++ {
					gap := f.Cell(area.X, row)
					if indent > 0 && (gap.Content != "│" || gap.Style.Fg != f.Palette.Dim) {
						t.Fatalf("width=%d group gap is missing its guide at row %d: %+v", width, row, hit)
					}
					if strings.TrimSpace(machineSidebarBalanceLine(f, x, row, hit.Rect.W)) != "" {
						t.Fatalf("width=%d group gap contains text: %+v", width, hit)
					}
				}
				if hit.Workspace != 0 && f.Cell(x, y).Content == "▌" {
					t.Fatalf("width=%d card still has a marker: %+v", width, hit)
				}
			}
			lastContent = y
		}
		if len(left) != len(m.Groups) || foldedHeadings != 1 || !kinds[RowSection] || kinds[RowRule] || !kinds[RowWorkspace] || !kinds[RowGit] || kinds[RowCardBlank] {
			t.Fatalf("width=%d missing headings or card rows: %v %v", width, left, kinds)
		}
		if width == 44 || width == 24 {
			var sample strings.Builder
			for y := area.Y; y <= lastContent; y++ {
				var row strings.Builder
				for x := area.X; x < area.X+area.W; x++ {
					row.WriteString(f.Cell(x, y).Content)
				}
				sample.WriteString(strings.TrimRight(row.String(), " ") + "\n")
			}
			if strings.ContainsAny(sample.String(), "─▌") {
				t.Fatalf("unexpected divider or marker:\n%s", sample.String())
			}
			bands := []string{"▾     Local", "▾  ●  m4-local", "▾  !  Gate"}
			if width == 44 {
				bands = append(bands, "▸  ○  m4-remote", "▾  ●  m4-office")
			} else {
				bands = append(bands, "▸ ○ m4-remote", "▾ ● m4-")
			}
			for _, want := range append(bands, "favorites", "work", "spaces", "[new]", "[connect]", "[disconnect]") {
				if !strings.Contains(sample.String(), want) {
					t.Fatalf("missing %q in:\n%s", want, sample.String())
				}
			}
			t.Logf("Kanagawa width=%d left sidebar:\n%sright headings:\n%s", width, sample.String(), rightHeadings.String())
		}
	}
}

func TestMachineSidebarBackgroundsUseDistinctThemeColors(t *testing.T) {
	t.Parallel()
	in := continuousInput(t, true, false)
	in.SidebarConfig.UI.MachineSidebarStyle = "bands"
	continuousWidth(in, 40)
	m := MachineSidebar{Active: "local", Groups: []MachineGroup{
		{ID: "local", Label: "Local", Status: "online", Input: &in},
		{ID: "remote", Label: "Remote", Status: "disconnected"},
	}}
	for _, name := range config.ThemeNames {
		in.SidebarConfig.Theme.Name = name
		in.SidebarConfig.UI.TransparentSidebarCards = true
		for _, opaque := range []bool{false, true} {
			in.SidebarConfig.UI.OpaqueBackground = opaque
			f := ComposeMachines(in, &m).Frame
			area := SidebarWorkspaceRect(in.State)
			band := f.Cell(area.X, area.Y).Style.Bg
			ground := f.Cell(area.X, area.Y+1).Style.Bg
			right := RightSidebarListRect(in.State, in.RightSidebarPanel)
			rightGround := f.Cell(right.X, right.Y-1).Style.Bg
			var selection color.Color
			bands, headings, selectedRows := 0, 0, 0
			for _, hit := range m.Hits {
				switch {
				case hit.Header && hit.Right:
					headings++
					for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
						if got := f.Cell(x, hit.Rect.Y).Style.Bg; got != rightGround {
							t.Fatalf("theme=%s opaque=%t heading background at (%d,%d) = %v, want %v", name, opaque, x, hit.Rect.Y, got, rightGround)
						}
					}
				case hit.Header:
					bands++
					for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
						cell := f.Cell(x, hit.Rect.Y)
						if cell.Style.Bg != band || cell.Style.Fg == band {
							t.Fatalf("theme=%s opaque=%t wrong band colors at (%d,%d): %+v", name, opaque, x, hit.Rect.Y, cell.Style)
						}
					}
				case !hit.Right && hit.Workspace == in.State.ActiveWorkspace().ID:
					selectedRows++
					selection = f.Cell(hit.Rect.X, hit.Rect.Y).Style.Bg
					for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
						if cell := f.Cell(x, hit.Rect.Y); cell.Style.Bg != selection || cell.Content == "▌" {
							t.Fatalf("theme=%s opaque=%t wrong selection at (%d,%d): %+v", name, opaque, x, hit.Rect.Y, cell.Style)
						}
					}
				}
			}
			if bands != 2 || headings != 2 || selectedRows != 2 || band == nil || selection == nil || band == selection || band == ground || selection == ground {
				t.Fatalf("theme=%s opaque=%t bands=%d headings=%d selection rows=%d band=%v selection=%v sidebar=%v", name, opaque, bands, headings, selectedRows, band, selection, ground)
			}
			if opaque {
				for _, pair := range [][2]color.Color{{band, selection}, {band, ground}, {selection, ground}} {
					r1, g1, b1, _ := pair[0].RGBA()
					r2, g2, b2, _ := pair[1].RGBA()
					dr, dg, db := int(r1/257)-int(r2/257), int(g1/257)-int(g2/257), int(b1/257)-int(b2/257)
					if dr*dr+dg*dg+db*db < 20*20 {
						t.Fatalf("theme=%s backgrounds %s and %s are too similar", name, machineColorHex(pair[0]), machineColorHex(pair[1]))
					}
				}
				t.Logf("%s %s %s %s", name, machineColorHex(band), machineColorHex(selection), machineColorHex(ground))
			}
		}
	}
}

func TestMachineHeadingStatusColorsAcrossThemes(t *testing.T) {
	t.Parallel()
	in := continuousInput(t, true, false)
	in.SidebarConfig.UI.MachineSidebarStyle = "bands"
	continuousWidth(in, 64)
	cases := []struct {
		status, want string
		input        *Input
		awaiting     bool
		pending      bool
		color        string
	}{
		{status: "online", want: "▾  ●  Mini", input: &in, color: "online"},
		{status: "online", want: "▾  ●  Mini", pending: true},
		{status: "online", want: "▾  ●  Mini", input: &in, awaiting: true, pending: true},
		{status: "disconnected", want: "▸  ○  Mini"},
		{status: "connecting", want: "▾  ●  Mini", pending: true},
		{status: "reconnecting", want: "▾  ●  Mini", input: &in, pending: true},
		{status: "needs attention", want: "▾  !  Mini needs attention"},
		{status: "awaiting approval", want: "▾  !  Mini awaiting approval"},
		{status: machine.ApprovalStopped, want: "▾  !  Mini " + machine.ApprovalStopped},
		{status: "承認待ち。クリックで承認ページを開く", want: "▾  !  Mini 承認待ち。クリックで承認ページを開く"},
	}
	for _, theme := range config.ThemeNames {
		for _, opaque := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s/opaque=%t", theme, opaque), func(t *testing.T) {
				in := in
				in.SidebarConfig.Theme.Name = theme
				in.SidebarConfig.UI.OpaqueBackground = opaque
				colors := map[bool]map[string]color.Color{false: {}, true: {}}
				for _, tc := range cases {
					m := MachineSidebar{Active: "local", Groups: []MachineGroup{
						{ID: "local", Label: "Local", Status: "online", Input: &in},
						{ID: "remote", Label: "Mini", Status: tc.status, Input: tc.input, AwaitingSnapshot: tc.awaiting},
					}}
					var hits []MachineHit
					for phase, elapsed := range []time.Duration{499 * time.Millisecond, 500 * time.Millisecond, time.Second} {
						m.ConnectionBlinkTime = time.Unix(0, int64(elapsed))
						f := ComposeMachines(in, &m).Frame
						if phase == 0 {
							hits = append([]MachineHit(nil), m.Hits...)
						} else if !reflect.DeepEqual(hits, m.Hits) {
							t.Fatalf("theme=%s status=%q: blink moved a sidebar row", theme, tc.status)
						}
						bands := map[bool]int{}
						for _, hit := range m.Hits {
							if !hit.Header || hit.Right && !hit.Fold {
								continue
							}
							bands[hit.Right]++
							x, y := hit.Rect.X, hit.Rect.Y
							var row strings.Builder
							for col := x; col < x+hit.Rect.W; col++ {
								content := f.Cell(col, y).Content
								if content == "[" {
									break
								}
								row.WriteString(content)
							}
							want := tc.want
							if hit.Machine == "local" {
								want = "▾     Local"
							}
							if got := strings.TrimSpace(row.String()); got != want {
								t.Fatalf("theme=%s status=%q right=%t heading=%q, want %q", theme, tc.status, hit.Right, got, want)
							}
							name, icon := f.Cell(x+6, y), f.Cell(x+3, y)
							if hit.Right && (name.Style.Fg != f.Palette.Text || name.Style.Attrs&uv.AttrBold == 0) {
								t.Fatalf("right heading name lost its text style: %+v", name)
							}
							if hit.Machine == "local" {
								continue
							}
							if name.Style.Attrs&uv.AttrBold == 0 || icon.Style.Attrs&uv.AttrBold != 0 || icon.Style.Bg != name.Style.Bg ||
								icon.Width != 1 || cellwidth.String(icon.Content) != 1 || icon.Style.Fg == nil {
								t.Fatalf("theme=%s status=%q right=%t name=%+v icon=%+v", theme, tc.status, hit.Right, name, icon)
							}
							if tc.status == "disconnected" && !hit.Right {
								muted := f.Palette.Subtle
								if theme == "terminal" {
									muted = ansi.IndexedColor(8)
								}
								if icon.Style.Fg != muted {
									t.Fatalf("theme=%s right=%t disconnected icon color=%v, want %v", theme, hit.Right, icon.Style.Fg, muted)
								}
								checkMachineColorSeparation(t, theme, icon.Style.Fg, icon.Style.Bg)
								continue
							}
							backgrounds := []color.Color{icon.Style.Bg}
							if icon.Style.Bg == nil {
								backgrounds[0] = f.Palette.PopupBG
								if theme == "terminal" {
									backgrounds = []color.Color{ansi.TrueColor(0x101010), ansi.TrueColor(0xf0f0f0)}
								}
							}
							for _, background := range backgrounds {
								fg, bg := machineStatusLuminance(icon.Style.Fg)+0.05, machineStatusLuminance(background)+0.05
								if ratio := max(fg, bg) / min(fg, bg); ratio < 3 {
									t.Fatalf("status=%q phase=%d right=%t icon %s has %.2f:1 contrast against %s", tc.status, phase, hit.Right, machineColorHex(icon.Style.Fg), ratio, machineColorHex(background))
								}
							}
							if tc.status == "disconnected" {
								continue
							}
							kind := tc.color
							if kind == "" {
								kind = "warning"
							}
							if tc.pending && phase == 1 {
								kind = "dim"
							}
							if prev := colors[hit.Right][kind]; prev != nil && prev != icon.Style.Fg {
								t.Fatalf("theme=%s status=%q phase=%d right=%t icon color=%v, want %v", theme, tc.status, phase, hit.Right, icon.Style.Fg, prev)
							}
							colors[hit.Right][kind] = icon.Style.Fg
						}
						if bands[false] != 2 || bands[true] != 2 {
							t.Fatalf("theme=%s status=%q drew %v bands, want two on each side", theme, tc.status, bands)
						}
					}
				}
				for _, right := range []bool{false, true} {
					green, warning, dim := colors[right]["online"], colors[right]["warning"], colors[right]["dim"]
					gr, gg, gb, _ := green.RGBA()
					wr, wg, wb, _ := warning.RGBA()
					if gg <= max(gr, gb) || min(wr, wg) <= wb {
						t.Fatalf("theme=%s online=%s and connecting=%s lost their green and yellow hues", theme, machineColorHex(green), machineColorHex(warning))
					}
					checkMachineColorSeparation(t, theme, green, warning)
					checkMachineColorSeparation(t, theme, warning, dim)
					if machineStatusLuminance(dim) >= machineStatusLuminance(warning) {
						t.Fatalf("theme=%s dim=%s is as bright as the warning %s", theme, machineColorHex(dim), machineColorHex(warning))
					}
				}
			})
		}
	}
}

func checkMachineColorSeparation(t *testing.T, theme string, a, b color.Color) {
	t.Helper()
	r, g, bl, _ := a.RGBA()
	br, bg, bb, _ := b.RGBA()
	dr, dg, db := int(r/257)-int(br/257), int(g/257)-int(bg/257), int(bl/257)-int(bb/257)
	if dr*dr+dg*dg+db*db < 60*60 {
		t.Fatalf("theme=%s colors %s and %s are too similar", theme, machineColorHex(a), machineColorHex(b))
	}
}

func TestMachineSidebarRowsStayFixedWhenWorkspacePreviewsArrive(t *testing.T) {
	t.Parallel()
	local, remote := continuousInput(t, true, false), continuousInput(t, true, false)
	local.SidebarConfig.UI.MachineSidebarStyle = "bands"
	m := MachineSidebar{Active: "local", Groups: []MachineGroup{
		{ID: "local", Label: "Local", Input: &local},
		{ID: "remote", Label: "Mini", Status: "online", Input: &remote},
	}}
	for _, width := range []int{44, 18, 2} {
		continuousWidth(local, width)
		local.WorkspacePreviews, remote.WorkspacePreviews = nil, nil
		before := ComposeMachines(local, &m).Frame
		hits := append([]MachineHit(nil), m.Hits...)

		// The last Local card can receive its first preview after the remote
		// cards have already been painted and become clickable.
		local.WorkspacePreviews = map[int]string{local.State.Workspaces[1].ID: "local terminal output"}
		remote.WorkspacePreviews = map[int]string{remote.State.Workspaces[0].ID: "remote terminal output"}
		after := ComposeMachines(local, &m).Frame
		if !reflect.DeepEqual(m.Hits, hits) {
			t.Fatalf("width=%d: previews changed sidebar hit targets", width)
		}
		area := SidebarWorkspaceRect(local.State)
		for y := area.Y; y < area.Y+area.H; y++ {
			for x := area.X; x < area.X+area.W; x++ {
				if !reflect.DeepEqual(after.Cell(x, y), before.Cell(x, y)) {
					t.Fatalf("width=%d: previews changed sidebar cell at %d,%d", width, x, y)
				}
			}
		}
	}
}

func machineColorHex(c color.Color) string {
	if index, ok := c.(ansi.IndexedColor); ok {
		return fmt.Sprintf("ANSI%d", index)
	}
	r, g, b, _ := c.RGBA()
	return fmt.Sprintf("#%02X%02X%02X", r/257, g/257, b/257)
}

func TestMachineSidebarKeepsLocalOnlyAndHQLayout(t *testing.T) {
	t.Parallel()
	in := continuousInput(t, true, false)
	in.SidebarConfig.UI.MachineSidebarStyle = "bands"
	continuousWidth(in, 26)
	m := MachineSidebar{Active: "local", Groups: []MachineGroup{{ID: "local", Label: "Local", Input: &in}}}
	if got, want := ComposeMachines(in, &m), Compose(in); !reflect.DeepEqual(got, want) || len(m.Hits) != 0 {
		t.Fatal("Local-only rendering or hit targets changed")
	}
	m.Oyagoi = &Oyagoi{Machine: "local", Workspace: in.State.Workspaces[0].ID, HideOriginal: true}
	plain := ComposeMachines(in, &m).Frame
	var plainHQ []MachineHit
	for _, hit := range m.Hits {
		if hit.Oyagoi || hit.OyagoiHeading {
			plainHQ = append(plainHQ, hit)
		}
	}
	m.Groups = append(m.Groups, MachineGroup{ID: "remote", Label: "Remote", Status: "online", Input: &in})
	m.Collapsed = map[string]bool{"local": true, "remote": true}
	f := ComposeMachines(in, &m).Frame
	bands, hqRows, lastHQ := 0, 0, -1
	for _, hit := range m.Hits {
		if hit.Right || hit.IsHeaderButton() {
			continue
		}
		switch {
		case hit.Header:
			if bands == 0 {
				if hit.Rect.Y != lastHQ+3 {
					t.Fatalf("expected two blank rows between HQ and Local: %+v", hit)
				}
				for y := lastHQ + 1; y < hit.Rect.Y; y++ {
					if strings.TrimSpace(machineSidebarBalanceLine(f, hit.Rect.X, y, hit.Rect.W)) != "" {
						t.Fatalf("HQ separator is not blank at row %d", y)
					}
				}
			}
			bands++
			if f.Cell(hit.Rect.X, hit.Rect.Y).Content != "▸" {
				t.Fatalf("folded heading missing fold glyph: %+v", hit)
			}
		case hit.Oyagoi || hit.OyagoiHeading:
			if hqRows >= len(plainHQ) || hqRows > 0 && hit.Rect.Y != lastHQ+1 {
				t.Fatalf("unexpected HQ row: %+v", hit)
			}
			for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
				want := *plain.Cell(x, plainHQ[hqRows].Rect.Y)
				want.Style.Underline = uv.UnderlineNone
				if got := *f.Cell(x, hit.Rect.Y); got != want {
					t.Fatalf("grouped HQ cell (%d,%d) = %+v, want %+v", x, hit.Rect.Y, got, want)
				}
			}
			lastHQ = hit.Rect.Y
			hqRows++
		default:
			t.Fatalf("unexpected row with folded machines: %+v", hit)
		}
	}
	if bands != 2 || hqRows != len(plainHQ) || hqRows < 2 {
		t.Fatalf("bands=%d HQ rows=%d", bands, hqRows)
	}

	continuousWidth(in, 18)
	f = ComposeMachines(in, &m).Frame
	lastHQ, localY := -1, -1
	for _, hit := range m.Hits {
		if !hit.Right && (hit.Oyagoi || hit.OyagoiHeading) {
			lastHQ = hit.Rect.Y
		}
		if !hit.Right && hit.Header && hit.Machine == "local" {
			localY = hit.Rect.Y
		}
	}
	if lastHQ < 0 || localY != lastHQ+3 {
		t.Fatalf("narrow HQ and Local should have two blank rows between them: HQ=%d Local=%d", lastHQ, localY)
	}
	area := SidebarWorkspaceRect(in.State)
	for y := lastHQ + 1; y < localY; y++ {
		if strings.TrimSpace(machineSidebarBalanceLine(f, area.X, y, area.W)) != "" {
			t.Fatalf("narrow HQ separator is not blank at row %d", y)
		}
	}
}
