package render

import (
	"fmt"
	"reflect"
	"strings"
	"testing"

	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
)

func TestMachineSidebarModesAtWidths(t *testing.T) {
	for _, width := range []int{18, 26, 40} {
		t.Run(fmt.Sprint(width), func(t *testing.T) {
			in := continuousInput(t, true, false)
			continuousWidth(in, width)
			m := MachineSidebar{Active: "local", Groups: []MachineGroup{
				{ID: "local", Label: "Local", Input: &in},
				{ID: "remote", Label: "Remote", Status: "online", Input: &in},
				{ID: "offline", Label: "Offline", Status: "disconnected"},
			}, Collapsed: map[string]bool{"remote": true}, RightCollapsed: map[string]bool{"remote": true}}
			unset := ComposeMachines(in, &m).Frame
			unsetHits := append([]MachineHit(nil), m.Hits...)
			for _, style := range []string{"rules", "bands"} {
				in.SidebarConfig.UI.MachineSidebarStyle = style
				f := ComposeMachines(in, &m).Frame
				if style == "rules" && (!reflect.DeepEqual(unsetHits, m.Hits) || !reflect.DeepEqual(unset.Cells, f.Cells)) {
					t.Fatal("explicit rules differs from unset")
				}
				if style == "rules" {
					left, right := in.State.SidebarArea(), in.State.RightSidebarArea()
					y := left.Y + 1
					if f.Cell(left.X, y).Content != "─" || f.Cell(right.X+1, y).Content != "─" {
						t.Fatalf("first rules not aligned at row %d", y)
					}
				}
				headings := [2]int{}
				for _, hit := range m.Hits {
					if !hit.Header || hit.Machine != "remote" {
						continue
					}
					side := 0
					if hit.Right {
						side = 1
					}
					headings[side]++
					x, y := hit.Rect.X, hit.Rect.Y
					if style == "rules" {
						for _, offset := range []int{-1, 1} {
							if f.Cell(x, y+offset).Content != "─" {
								t.Fatalf("%s right=%t missing rule at %d", style, hit.Right, y+offset)
							}
						}
						distance := 3
						if hit.Right {
							distance = 2
						}
						for _, next := range m.Hits {
							if next.Header && next.Machine == "offline" && next.Right == hit.Right && next.Rect.Y != y+distance {
								t.Fatalf("right=%t remote=%d offline=%d, want %d rows apart", hit.Right, y, next.Rect.Y, distance)
							}
						}
					} else {
						if f.Cell(x, y+1).Content != " " {
							t.Fatal("band separator is not blank")
						}
						if !hit.Right {
							bg := f.Cell(x, y).Style.Bg
							if bg == nil || bg == f.Cell(x, y+1).Style.Bg {
								t.Fatal("band fill indistinguishable from gap")
							}
							for col := x; col < x+hit.Rect.W; col++ {
								if f.Cell(col, y).Style.Bg != bg {
									t.Fatalf("band fill stops at %d", col)
								}
							}
						}
					}
				}
				if headings != [2]int{1, 1} {
					t.Fatalf("remote headings=%v", headings)
				}
			}
		})
	}
}

func TestKoiRippleGraphicStaysInsidePond(t *testing.T) {
	for _, grouped := range []bool{false, true} {
		pond := layout.Rect{X: 10, Y: 8, W: 9, H: 7}
		scene := KoiScene{Pond: pond, grouped: grouped, Ripple: &KoiRipple{X: 10, Y: 8, Time: 0.45}}
		frame := NewFrame(30, 20)
		drawKoiRippleGraphics(frame, scene, Input{KoiCellW: 9, KoiCellH: 17})
		if len(frame.Graphics) != 1 {
			t.Fatal("missing ripple")
		}
		p := frame.Graphics[0].Placement
		z := 400
		if grouped {
			z = -1
		}
		if p.X < pond.X || p.Y < pond.Y || p.X+p.Cols > pond.X+pond.W || p.Y+p.Rows > pond.Y+pond.H || p.Z != z {
			t.Fatalf("grouped=%t pond=%+v placement=%+v", grouped, pond, p)
		}
	}
}

func TestMachineSidebarCompactJobsInBothStyles(t *testing.T) {
	for _, style := range []string{"rules", "bands"} {
		for _, width := range []int{18, 26} {
			in := continuousInput(t, true, true)
			continuousWidth(in, width)
			in.SidebarConfig.UI.MachineSidebarStyle = style
			in.Jobs = []JobRow{{Label: "COMPACT_JOB", Status: "running", CallerPane: "p1", Elapsed: "2s"}}
			m := MachineSidebar{Active: "local", Groups: []MachineGroup{
				{ID: "local", Label: "Local", Input: &in},
				{ID: "remote", Label: "Remote", Status: "online", Input: &in},
			}}
			f := ComposeMachines(in, &m).Frame
			seen := 0
			for _, hit := range m.Hits {
				if !hit.Right || hit.Row.Kind != RowJob {
					continue
				}
				r := hit.Rect
				row := machineSidebarBalanceLine(f, r.X, r.Y, r.W)
				want := "p1  2s COMP"
				if width == 26 {
					want = "p1  2s COMPACT_JOB"
				}
				if !strings.Contains(row, want) {
					t.Fatalf("%s job did not compact: %q", style, row)
				}
				seen++
			}
			if seen != 2 {
				t.Fatalf("%s visible jobs=%d, want 2", style, seen)
			}
		}
	}
}

func TestMachineSidebarStylesShowHeadingKoi(t *testing.T) {
	for _, style := range []string{"rules", "bands"} {
		t.Run(style, func(t *testing.T) {
			in := koiFixture(t, 1)
			continuousWidth(in, 40)
			in.SidebarConfig.UI.MachineSidebarStyle = style
			in.State.Workspaces[0].Section = model.SectionWork
			in.Panes[1].Status.Key = "working"
			m := MachineSidebar{Active: "local", Groups: []MachineGroup{
				{ID: "local", Label: "Local", Input: &in},
				{ID: "remote", Label: "Remote", Status: "online", Input: &in},
				{ID: "offline", Label: "Offline", Status: "disconnected", DisconnectedKoiSpaces: []int{1}},
			}}
			scene := ComposeMachines(in, &m).Frame.KoiScene
			seen := map[string]bool{}
			for _, fish := range scene.Mini {
				seen[fish.Agent.ID] = true
			}
			for _, id := range []string{"mini:local:work:1", "mini:remote:header:1", "mini:offline:header:1"} {
				if !seen[id] {
					t.Errorf("missing %s in %v", id, seen)
				}
			}
		})
	}
}

func TestMachineRulesCollapsedLeftHeadingsMatchMain(t *testing.T) {
	for _, style := range []string{"", "rules"} {
		s := model.New("/tmp/machine-sidebar", 160, 40)
		s.SidebarVisible, s.SidebarSize, s.RightSidebarSize = true, 26, 26
		s.WorkspaceDensity = "oneline"
		s.Workspaces[0].Section = model.SectionNone
		in := Input{State: s}
		in.SidebarConfig.UI.MachineSidebarStyle = style
		m := MachineSidebar{Active: "local", Groups: []MachineGroup{
			{ID: "local", Label: "Local", Status: "online", Input: &in},
			{ID: "a", Label: "A", Status: "online", Input: &in},
			{ID: "b", Label: "B", Status: "online", Input: &in},
		}, Collapsed: map[string]bool{"a": true}, RightCollapsed: map[string]bool{"a": true}}
		f := ComposeMachines(in, &m).Frame
		for y, want := range map[int]string{5: "─", 6: "▸", 7: "─", 8: "─", 9: "▾", 10: "─"} {
			if got := f.Cell(0, y).Content; got != want {
				t.Errorf("style=%q row=%d: got %q, want %q", style, y, got, want)
			}
		}
	}
}

func TestMachineRulesRightHeadingKeepsStatusText(t *testing.T) {
	for _, tc := range []struct {
		width  int
		remote string
	}{
		{18, "mini-test: r…"}, {26, "mini-test: reconnect…"}, {40, "mini-test: reconnecting"},
	} {
		for _, style := range []string{"", "rules", "bands"} {
			in := continuousInput(t, true, false)
			continuousWidth(in, tc.width)
			in.SidebarConfig.UI.MachineSidebarStyle = style
			m := MachineSidebar{Active: "local", Groups: []MachineGroup{
				{ID: "local", Label: "Local", Status: "online", Input: &in},
				{ID: "remote", Label: "mini-test", Status: "reconnecting"},
			}}
			f := ComposeMachines(in, &m).Frame
			seen := 0
			for _, hit := range m.Hits {
				if !hit.Right || !hit.Fold {
					continue
				}
				seen++
				r := hit.Rect
				row := strings.TrimSpace(machineSidebarBalanceLine(f, r.X, r.Y, r.W))
				if style == "bands" {
					if strings.Contains(row, ":") {
						t.Errorf("bands gained status text: %q", row)
					}
				} else if hit.Machine == "local" {
					if row != "▾ Local: online" {
						t.Errorf("width %d: %q", tc.width, row)
					}
				} else if want := "▾ ● " + tc.remote; row != want {
					t.Errorf("width %d: got %q, want %q", tc.width, row, want)
				}
			}
			if seen != 2 {
				t.Fatalf("width %d style=%q: %d headings", tc.width, style, seen)
			}
		}
	}
}

// The right pond starts at the divider in every machine-sidebar style, so
// fish slide out of the divider line instead of appearing a few columns in.
func TestMachineSidebarPondStartsAtDivider(t *testing.T) {
	for _, style := range []string{"rules", "bands"} {
		for _, width := range []int{18, 26, 40} {
			in := koiFixture(t, 1)
			continuousWidth(in, width)
			in.SidebarConfig.UI.MachineSidebarStyle = style
			in.Panes[1].Status.Key = "working"
			m := MachineSidebar{Active: "local", Groups: []MachineGroup{
				{ID: "local", Label: "Local", Input: &in},
				{ID: "remote", Label: "Remote", Status: "online", Input: &in},
			}}
			scene := ComposeMachines(in, &m).Frame.KoiScene
			a := in.State.RightSidebarArea()
			if scene.Pond.X != a.X+1 || scene.Pond.X+scene.Pond.W != a.X+a.W {
				t.Fatalf("%s width=%d pond=%+v sidebar=%+v", style, width, scene.Pond, a)
			}
			if len(scene.Fish) == 0 {
				t.Fatalf("%s width=%d no pond fish", style, width)
			}
		}
	}
}
