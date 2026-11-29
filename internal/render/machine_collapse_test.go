package render

import (
	"strings"
	"testing"

	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/machine"
)

func TestMachineHeaderGlyphsVisibleAtEveryWidth(t *testing.T) {
	t.Parallel()
	in := continuousInput(t, true, false)
	in.SidebarConfig.UI.MachineSidebarStyle = "bands"
	for _, collapsed := range []bool{false, true} {
		fold := "▾"
		if collapsed {
			fold = "▸"
		}
		collapse := map[string]bool{"remote": collapsed}
		m := MachineSidebar{
			Groups: []MachineGroup{
				{ID: "local", Label: "LOCAL", Input: &in},
				{ID: "remote", Label: "REMOTE", Status: "online", Input: &in},
			},
			Active: "local", Collapsed: collapse, RightCollapsed: collapse,
		}
		for _, w := range []int{26, 18, 10, 5, 4, 3, 2} {
			continuousWidth(in, w)
			f := ComposeMachines(in, &m).Frame
			seen := map[bool]bool{}
			for _, hit := range m.Hits {
				if !hit.Header || hit.Machine != "remote" {
					continue
				}
				seen[hit.Right] = true
				var row strings.Builder
				for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
					row.WriteString(f.Cell(x, hit.Rect.Y).Content)
				}
				want := " " + fold + " ●"
				switch w {
				case 26:
					want = fold + "  ●"
				case 4:
					want = fold + " ●"
				case 3:
					want = fold + "●"
				case 2:
					want = fold
				}
				if !strings.HasPrefix(row.String(), want) {
					t.Fatalf("collapsed=%t width=%d right=%t heading=%q, want prefix %q", collapsed, w, hit.Right, row.String(), want)
				}
			}
			if !seen[false] || !seen[true] {
				t.Fatalf("collapsed=%t width=%d remote header target missing: %v", collapsed, w, seen)
			}
		}
	}
}

func TestMachineBandColumnsLeaveRoomForTheName(t *testing.T) {
	t.Parallel()
	in := continuousInput(t, true, false)
	in.SidebarConfig.UI.MachineSidebarStyle = "bands"
	m := MachineSidebar{Active: "local", Groups: []MachineGroup{
		{ID: "local", Label: "Local", Input: &in},
		{ID: "remote", Status: "online", Input: &in},
	}}
	for _, tc := range []struct {
		width                        int
		name, localLeft, left, right string
	}{
		{18, "remote", " ▾ Local", " ▾ ● remote", " ▾ ● remote"},
		{19, "remote", "▾     Local", "▾  ●  remote", "▾  ●  remote"},
		{19, "作業端末", "▾     Local", "▾ ● 作業端末", "▾  ●  作業端末"},
		{21, "作業端末", "▾     Local", "▾  ●  作業端末", "▾  ●  作業端末"},
		{19, "m4-long-name", "▾     Local", "▾ ● m4-long…", "▾  ●  m4-long-name"},
		{19, "a-very-long-machine-name", "▾     Local", "▾ ● a-very-…", "▾ ● a-very-long-m…"},
	} {
		continuousWidth(in, tc.width)
		m.Groups[1].Label = tc.name
		f := ComposeMachines(in, &m).Frame
		bands := 0
		for _, hit := range m.Hits {
			if !hit.Header || hit.Right && !hit.Fold {
				continue
			}
			bands++
			want := tc.left
			if hit.Machine == "local" {
				want = tc.localLeft
				if hit.Right && tc.width >= 19 {
					want = "▾     Local"
				}
			} else if hit.Right {
				want = tc.right
			}
			got := machineSidebarBalanceLine(f, hit.Rect.X, hit.Rect.Y, hit.Rect.W)
			if body, _, _ := strings.Cut(got, "[new]"); strings.TrimRight(body, " ") != want {
				t.Fatalf("width=%d machine=%s right=%t band=%q, want %q", tc.width, hit.Machine, hit.Right, got, want)
			}
		}
		if bands != 4 {
			t.Fatalf("width=%d got %d bands, want 4", tc.width, bands)
		}
	}
}

func TestLocalMachineBandAtDifferentWidths(t *testing.T) {
	t.Parallel()
	in := continuousInput(t, true, false)
	in.SidebarConfig.UI.MachineSidebarStyle = "bands"
	m := MachineSidebar{Active: "local", Groups: []MachineGroup{
		{ID: "local", Label: machine.LocalLabel, Input: &in},
		{ID: "remote", Label: "Remote", Status: "online", Input: &in},
	}}
	for _, tc := range []struct {
		width       int
		left, right string
	}{
		{26, "▾     Local         [new]", "▾     Local"},
		{20, "▾     Local   [new]", "▾     Local"},
		{19, "▾     Local  [new]", "▾     Local"},
		{18, " ▾ Local    [new]", " ▾ Local"},
		{10, " ▾ …[new]", " ▾ Local"},
		{6, " ▾ L…", " ▾ Lo"},
	} {
		continuousWidth(in, tc.width)
		f := ComposeMachines(in, &m).Frame
		var left, right string
		for _, hit := range m.Hits {
			if !hit.Header || hit.Machine != "local" {
				continue
			}
			row := machineSidebarBalanceLine(f, hit.Rect.X, hit.Rect.Y, hit.Rect.W)
			if hit.Right {
				right = strings.TrimRight(row, " ")
			} else {
				left = row
			}
		}
		if left != tc.left || right != tc.right {
			t.Errorf("width=%d: left=%q right=%q, want left=%q right=%q", tc.width, left, right, tc.left, tc.right)
		}
	}
}

func TestMachineHeaderButtonMatchesConnectionAndWidth(t *testing.T) {
	t.Parallel()
	in := continuousInput(t, true, false)
	in.SidebarConfig.UI.MachineSidebarStyle = "bands"
	m := MachineSidebar{Groups: []MachineGroup{
		{ID: "local", Label: "LOCAL", Input: &in},
		{ID: "remote", Label: "REMOTE"},
	}, Active: "local"}
	for _, width := range []int{26, 18, 17, 14, 13, 11, 10, 7, 6, 2} {
		continuousWidth(in, width)
		for _, tc := range []struct {
			status, icon, button string
			snapshot             *Input
		}{
			{"disconnected", "○", "[connect]", nil},
			{"connecting", "●", "[disconnect]", nil},
			{"online", "●", "[disconnect]", nil},
			{"online", "●", "[new]", &in},
			{"reconnecting", "●", "[disconnect]", &in},
			{"needs attention", "!", "[disconnect]", &in},
			{"awaiting approval", "!", "[disconnect]", nil},
			{machine.ApprovalStopped, "!", "[disconnect]", nil},
			{"disconnected", "○", "[connect]", nil},
		} {
			remote := &m.Groups[1]
			remote.Status, remote.Input = tc.status, tc.snapshot
			frame := ComposeMachines(in, &m).Frame
			var header, button layout.Rect
			for _, hit := range m.Hits {
				if hit.Machine != remote.ID || hit.Right {
					continue
				}
				if hit.Header {
					header = hit.Rect
				}
				if hit.IsHeaderButton() {
					if button.W != 0 || hit.New != (tc.button == "[new]") ||
						hit.Connect != (tc.button == "[connect]") || hit.Disconnect != (tc.button == "[disconnect]") {
						t.Fatalf("width=%d status=%q unexpected button hit %+v", width, tc.status, hit)
					}
					button = hit.Rect
				}
			}
			if header.W != width-1 {
				t.Fatalf("width=%d status=%q unexpected header %+v", width, tc.status, header)
			}
			var label strings.Builder
			for x := header.X; x < header.X+header.W; x++ {
				label.WriteString(frame.Cell(x, header.Y).Content)
			}
			heading := strings.TrimSuffix(label.String(), tc.button)
			if got, want := strings.Contains(heading, tc.icon), header.W-button.W >= 2; got != want {
				t.Fatalf("width=%d status=%q unexpected icon visibility in %q", width, tc.status, heading)
			}
			if header.W <= len(tc.button) {
				if button.W != 0 || strings.ContainsAny(label.String(), "[]") {
					t.Fatalf("width=%d status=%q shows a button that doesn't fit: %q, hit=%+v", width, tc.status, label.String(), button)
				}
				continue
			}
			want := layout.Rect{X: header.X + header.W - len(tc.button), Y: header.Y, W: len(tc.button), H: 1}
			if button != want || !strings.HasSuffix(label.String(), tc.button) {
				t.Fatalf("width=%d status=%q header=%q hit=%+v, want %q at %+v", width, tc.status, label.String(), button, tc.button, want)
			}
		}
	}
}
