package render

import (
	"reflect"
	"strings"
	"testing"

	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/model"
)

func TestMachineSidebarGroupsUseBandsAndGuides(t *testing.T) {
	t.Parallel()
	local, remote := continuousInput(t, true, true), continuousInput(t, true, true)
	local.State.Workspaces[0].Name, local.State.Workspaces[0].Section = "ikesu", model.SectionFavorite
	local.State.Workspaces[1].Name, local.State.Workspaces[1].Section = "dotfiles", model.SectionWork
	remote.State.Workspaces[0].Name, remote.State.Workspaces[0].Section = "api", model.SectionFavorite
	remote.State.Workspaces[1].Name = "web"
	m := MachineSidebar{Active: "local", Groups: []MachineGroup{
		{ID: "local", Label: "Local", Status: "online", Input: &local},
		{ID: "online", Label: "m4-local", Status: "online", Input: &remote},
		{ID: "offline", Label: "m4-remote", Status: "disconnected"},
	}}
	for _, width := range []int{44, 18, 10, 2} {
		continuousWidth(local, width)
		f := ComposeMachines(local, &m).Frame
		area := SidebarViewForInput(local).Workspace.Rect
		indent := 0
		if width > 18 {
			indent = 2
		}
		left := map[string]int{}
		lastContent := area.Y - 1
		kinds := map[SidebarRowKind]bool{}
		for _, hit := range m.Hits {
			x, y := hit.Rect.X, hit.Rect.Y
			if hit.Right {
				if hit.Row.Kind == RowJob && (x != local.State.RightSidebarArea().X+1 || f.Cell(x, y).Content == "│") {
					t.Fatalf("width=%d right job row is indented: %+v", width, hit)
				}
				continue
			}
			if hit.IsHeaderButton() {
				continue
			}
			if hit.Header {
				left[hit.Machine] = y
				wantY := lastContent + 2
				if hit.Machine == "local" {
					wantY = area.Y
				}
				if x != area.X || hit.Rect.W != area.W || y != wantY {
					t.Fatalf("width=%d band misplaced: %+v, want y=%d", width, hit, wantY)
				}
				if y > area.Y {
					for col := x; col < x+area.W; col++ {
						if got := f.Cell(col, y-1).Content; got != " " {
							t.Fatalf("width=%d separator is not blank at %d,%d: %q", width, col, y-1, got)
						}
					}
				}
			} else {
				kinds[hit.Row.Kind] = true
				guide := f.Cell(area.X, y)
				if hit.Machine == "offline" || x != area.X+indent || hit.Rect.W != area.W-indent ||
					(indent == 2 && (guide.Content != "│" || guide.Style.Fg != f.Palette.Dim || f.Cell(area.X+1, y).Content != " ")) ||
					(indent == 0 && guide.Content == "│") {
					t.Fatalf("width=%d wrong guide or row geometry: %+v, cell=%+v", width, hit, guide)
				}
			}
			lastContent = y
		}
		if len(left) != 3 || !kinds[RowSection] || !kinds[RowRule] || !kinds[RowWorkspace] || !kinds[RowGit] || !kinds[RowCardBlank] {
			t.Fatalf("width=%d missing headings or card rows: %v %v", width, left, kinds)
		}
		if width == 44 {
			var sample strings.Builder
			for y := area.Y; y <= lastContent; y++ {
				var row strings.Builder
				for x := area.X; x < area.X+area.W; x++ {
					row.WriteString(f.Cell(x, y).Content)
				}
				sample.WriteString(strings.TrimRight(row.String(), " ") + "\n")
			}
			for _, want := range []string{"▌▾ Local", "▌▾ m4-local ● online", "▌▸ m4-remote disconnected", "favorites", "work", "spaces", "[new]", "[connect]"} {
				if !strings.Contains(sample.String(), want) {
					t.Fatalf("missing %q in:\n%s", want, sample.String())
				}
			}
			t.Logf("multi-machine sidebar:\n%s", sample.String())
		}
	}
}

func TestMachineHeaderBandUsesDistinctThemeColor(t *testing.T) {
	t.Parallel()
	in := continuousInput(t, true, false)
	continuousWidth(in, 40)
	m := MachineSidebar{Active: "local", Groups: []MachineGroup{
		{ID: "local", Label: "Local", Status: "online", Input: &in},
		{ID: "remote", Label: "Remote", Status: "disconnected"},
	}}
	for _, name := range config.ThemeNames {
		in.SidebarConfig.Theme.Name = name
		for _, opaque := range []bool{false, true} {
			in.SidebarConfig.UI.OpaqueBackground = opaque
			f := ComposeMachines(in, &m).Frame
			want := f.Palette.Surface
			switch name {
			case "terminal":
				want = ansi.IndexedColor(7)
			case "solarized-light":
				want = f.Palette.Overlay1
			}
			if want == nil || want == f.Palette.PopupBG || want == f.Palette.PanelBG {
				t.Fatalf("theme=%s band background %v matches a sidebar background", name, want)
			}
			bands := 0
			for _, hit := range m.Hits {
				if !hit.Header {
					continue
				}
				bands++
				for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
					cell := f.Cell(x, hit.Rect.Y)
					if cell.Style.Bg != want || cell.Style.Fg == want {
						t.Fatalf("theme=%s opaque=%t wrong band color at (%d,%d): %+v, want background %v", name, opaque, x, hit.Rect.Y, cell, want)
					}
				}
			}
			if bands != 4 {
				t.Fatalf("theme=%s drew %d machine bands, want 4", name, bands)
			}
		}
	}
}

func TestMachineSidebarKeepsLocalOnlyAndHQLayout(t *testing.T) {
	t.Parallel()
	in := continuousInput(t, true, false)
	continuousWidth(in, 26)
	m := MachineSidebar{Active: "local", Groups: []MachineGroup{{ID: "local", Label: "Local", Input: &in}}}
	if got, want := ComposeMachines(in, &m), Compose(in); !reflect.DeepEqual(got, want) || len(m.Hits) != 0 {
		t.Fatal("Local-only rendering or hit targets changed")
	}
	m.Oyagoi = &Oyagoi{Machine: "local", Workspace: in.State.Workspaces[0].ID, HideOriginal: true}
	plain := ComposeMachines(in, &m).Frame
	m.Groups = append(m.Groups, MachineGroup{ID: "remote", Label: "Remote", Status: "online", Input: &in})
	m.Collapsed = map[string]bool{"local": true, "remote": true}
	f := ComposeMachines(in, &m).Frame
	bands, hqRows := 0, 0
	for _, hit := range m.Hits {
		if hit.Right || hit.IsHeaderButton() {
			continue
		}
		switch {
		case hit.Header:
			bands++
			if f.Cell(hit.Rect.X+1, hit.Rect.Y).Content != "▸" {
				t.Fatalf("folded heading missing fold glyph: %+v", hit)
			}
		case hit.Oyagoi || hit.OyagoiHeading:
			hqRows++
			for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
				if *plain.Cell(x, hit.Rect.Y) != *f.Cell(x, hit.Rect.Y) {
					t.Fatalf("grouping changed the HQ row at %d,%d", x, hit.Rect.Y)
				}
			}
		default:
			if hit.Row.Kind != RowRule || bands > 0 {
				t.Fatalf("folded machine kept a child row: %+v", hit)
			}
		}
	}
	if bands != 2 || hqRows < 2 {
		t.Fatalf("bands=%d HQ rows=%d", bands, hqRows)
	}
}
