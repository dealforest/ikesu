package render

import (
	"strings"
	"testing"

	"github.com/kazuph/ikesu/internal/model"
)

// The right list starts below the fixed row at every width. A wrapped Sort
// button can use the fixed row without overlapping the spacer's hit area.
func TestMachineRightFixedRowKeepsSortButton(t *testing.T) {
	for _, width := range []int{18, 20, 26, 40, 72} {
		for _, jobs := range []bool{false, true} {
			s := model.New("/tmp/right-fixed-row", 240, 44)
			s.SidebarVisible, s.SidebarSize, s.RightSidebarSize = true, 26, width
			in := Input{State: s, JobsPanel: jobs, Panes: map[int]*PaneSnap{}}
			m := MachineSidebar{Active: "local", Groups: []MachineGroup{{ID: "local", Label: "Local", Status: "online", Input: &in}, {ID: "remote", Label: "Remote", Status: "online", Input: &in}}}
			in.SidebarConfig.UI.MachineSidebarStyle = "bands"
			f := ComposeMachines(in, &m).Frame
			a := s.RightSidebarArea()
			row := func(y int) string {
				return machineSidebarBalanceLine(f, a.X+1, y, a.W-1)
			}
			sort := RightSidebarHeaderFor(s, a.Y).Sort
			wrapped := !jobs && sort.W > 0 && sort.Y == a.Y+1
			if wrapped && !strings.Contains(row(a.Y+1), SidebarAgentSortLabel(s)) {
				t.Fatalf("width %d: sort button covered: %q", width, row(a.Y+1))
			}
			first := a.Y + 1
			fixed := strings.TrimSpace(row(first))
			if wrapped {
				fixed = strings.TrimSpace(strings.TrimSuffix(fixed, SidebarAgentSortLabel(s)))
			}
			if fixed != "" {
				t.Fatalf("width %d jobs %v: unexpected content on fixed row %d: %q", width, jobs, first, row(first))
			}
			for _, hit := range m.Hits {
				if hit.Right && hit.Rect.Y < first {
					t.Fatalf("width %d: hit above the list: %+v", width, hit)
				}
				if wrapped && hit.Right && hit.Rect.Y == sort.Y && hit.Rect.X+hit.Rect.W > sort.X {
					t.Fatalf("width %d: row hit covers the sort button: %+v sort=%+v", width, hit, sort)
				}
				if hit.Right && hit.Rect.Y == first && (!hit.Rule || hit.Row.Kind != RowBlank) {
					t.Fatalf("width %d: scrolling hit on the fixed row: %+v", width, hit)
				}
			}
		}
	}
}

// The right list's first rule sits on the pane's top border row, like the
// space list's first rule, at every width. Where a narrow header wraps its sort
// button onto that row, the button stays drawn and clickable over the rule.
func TestMachineRightFirstRuleRowKeepsSortButton(t *testing.T) {
	for _, style := range []string{"", "rules"} {
		for _, width := range []int{18, 20, 26, 40, 72} {
			for _, jobs := range []bool{false, true} {
				s := model.New("/tmp/right-rule", 240, 44)
				s.SidebarVisible, s.SidebarSize, s.RightSidebarSize = true, 26, width
				in := Input{State: s, JobsPanel: jobs, Panes: map[int]*PaneSnap{}}
				m := MachineSidebar{Active: "local", Groups: []MachineGroup{{ID: "local", Label: "Local", Status: "online", Input: &in}, {ID: "remote", Label: "Remote", Status: "online", Input: &in}}}
				in.SidebarConfig.UI.MachineSidebarStyle = style
				f := ComposeMachines(in, &m).Frame
				a := s.RightSidebarArea()
				row := func(y int) string {
					var b strings.Builder
					for x := a.X; x < a.X+a.W; x++ {
						b.WriteString(f.Cell(x, y).Content)
					}
					return b.String()
				}
				sort := RightSidebarHeaderFor(s, a.Y).Sort
				wrapped := !jobs && sort.W > 0 && sort.Y == a.Y+1
				if wrapped && !strings.Contains(row(a.Y+1), SidebarAgentSortLabel(s)) {
					t.Fatalf("width %d: sort button covered: %q", width, row(a.Y+1))
				}
				first := a.Y + 1
				if !strings.Contains(row(first), "──") {
					t.Fatalf("width %d jobs %v: first rule not on row %d: %q", width, jobs, first, row(first))
				}
				for _, hit := range m.Hits {
					if hit.Right && hit.Rect.Y < first {
						t.Fatalf("width %d: hit above the list: %+v", width, hit)
					}
					if wrapped && hit.Right && hit.Rect.Y == sort.Y && hit.Rect.X+hit.Rect.W > sort.X {
						t.Fatalf("width %d: row hit covers the sort button: %+v sort=%+v", width, hit, sort)
					}
				}
			}
		}
	}
}
