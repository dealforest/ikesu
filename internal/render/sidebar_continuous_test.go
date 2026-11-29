package render

import (
	"fmt"
	"reflect"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/teststate"
)

func continuousInput(t *testing.T, server, jobs bool) Input {
	t.Helper()
	s := model.New(t.TempDir(), 240, 60)
	s.Apply(model.CmdNewWorkspace{Cwd: t.TempDir(), NoFocus: true})
	s.Workspaces[0].Name = "FIRST_LONG_NAME"
	s.Workspaces[0].CustomName = true
	s.Workspaces[1].Name = "SECOND_LONG_NAME"
	s.Workspaces[1].CustomName = true
	return Input{State: s, ServerUI: server, JobsPanel: jobs, Panes: map[int]*PaneSnap{
		1: {Agent: "codex", Title: "FIRST_PANE", Status: StatusGlyph{Rune: "●", Key: "working"}},
		2: {Agent: "codex", Title: "SECOND_PANE", Status: StatusGlyph{Rune: "!", Key: "blocked"}},
	}, Jobs: []JobRow{{ID: "j1", Label: "FIRST_JOB", Status: "running"}, {ID: "j2", Label: "SECOND_JOB", Status: "exited"}}}
}
func continuousWidth(in Input, w int) {
	s := in.State
	s.SidebarSize = w
	s.RightSidebarSize = w
	s.SidebarVisible = w >= 18
	s.SidebarHidden = false
	s.RightSidebarMode = ""
	if w < 18 {
		s.RightSidebarMode = "compact"
	}
}
func TestSidebarContinuousRowsAndStatusAtEveryWidth(t *testing.T) {
	if teststate.RunIsolatedParallel(t) {
		return
	}
	for _, server := range []bool{false, true} {
		for _, jobs := range []bool{false, true} {
			for _, custom := range []bool{false, true} {
				for _, machine := range []bool{false, true} {
					in := continuousInput(t, server, jobs)
					in.SidebarConfig.UI.MachineSidebarStyle = "bands"
					if custom {
						in.SidebarConfig.UI.Sidebar.Spaces.Rows = [][]config.SidebarToken{{{Token: "workspace"}}}
						in.SidebarConfig.UI.Sidebar.Agents.Rows = [][]config.SidebarToken{{{Token: "workspace"}}}
					}
					draw := func() (*Frame, *MachineSidebar) {
						if machine {
							m := MachineSidebar{Active: "local", Groups: []MachineGroup{{ID: "local", Label: "LOCAL", Input: &in}, {ID: "remote", Label: "REMOTE", Input: &in}}}
							f := ComposeMachines(in, &m).Frame
							return f, &m
						}
						return Compose(in).Frame, nil
					}
					continuousWidth(in, 18)
					reference, machines := draw()
					expected := SidebarViewForInput(in).Rows
					statusRows := map[bool]map[int]bool{false: {}, true: {}}
					leftMachineHeadings := map[int]bool{}
					rightMachineHeaders := map[int]bool{}
					if machine {
						for _, hit := range machines.Hits {
							if !hit.Right && (hit.Header || hit.Row.Kind == RowSection) {
								leftMachineHeadings[hit.Rect.Y] = true
							}
							if hit.Right && hit.Fold {
								rightMachineHeaders[hit.Rect.Y] = true
							}
							if !hit.Header && !hit.IsHeaderButton() {
								statusRows[hit.Right][hit.Rect.Y] = hit.Row.Kind == RowWorkspace || hit.Row.Kind == RowAgent && hit.Row.Line == 0 || hit.Row.Kind == RowJob
							}
						}
					} else {
						for _, pos := range expected {
							statusRows[pos.Right][pos.Y] = pos.Row.Kind == RowWorkspace || pos.Row.Kind == RowAgent && pos.Row.Line == 0 || pos.Row.Kind == RowJob
						}
					}
					for width := 17; width >= 2; width-- {
						continuousWidth(in, width)
						f, actual := draw()
						var actualWidth *Frame
						if machine {
							// Machine and group buttons use the actual available width.
							actualWidth = NewFrame(f.W, f.H)
							actualWidth.Palette = f.Palette
							actual.drawExpanded(actualWidth, in, actual.leftStallLines(in.State.SidebarArea().W-1))
							applyPersistentBackground(actualWidth, in, nil)
						}
						if !reflect.DeepEqual(SidebarViewForInput(in).Rows, expected) {
							t.Fatal("narrow width changed row target/Y/order", width)
						}
						for _, right := range []bool{false, true} {
							x, rx := 0, 0
							if right {
								x = in.State.Cols - width + 1
								rx = in.State.Cols - 18 + 1
							}
							for y := 0; y < in.State.Rows; y++ {
								if !right && y == in.State.Rows-1 {
									// The menu follows the actual width, independently of the cropped sidebar content.
									r := SidebarMenuRect(in.State, server)
									for i, c := range "[menu]" {
										if r.W > 0 && f.Cell(r.X+i, r.Y).Content != string(c) {
											t.Fatalf("width %d: misplaced menu %+v", width, r)
										}
									}
									continue
								}
								skip := 0
								if width == 2 && statusRows[right][y] && (reference.Cell(rx, y).Content == " " || reference.Cell(rx, y).Content == "▌") {
									skip = 1
								}
								for col := 0; col < width-1; col++ {
									if width == 2 && !right && y == 0 && col == 0 {
										// The strip's top cell is the » that restores the sidebar.
										if f.Cell(x, y).Content != "»" {
											t.Fatalf("strip top cell %+v", f.Cell(x, y))
										}
										continue
									}
									want := reference.Cell(rx+skip+col, y)
									if !right && leftMachineHeadings[y] {
										want = actualWidth.Cell(x+col, y)
									}
									if right && width <= 4 && rightMachineHeaders[y] {
										want = actualWidth.Cell(x+col, y)
									}
									if !reflect.DeepEqual(f.Cell(x+col, y), want) {
										t.Fatalf("width=%d server=%t jobs=%t custom=%t machine=%t right=%t x=%d y=%d got=%+v want=%+v", width, server, jobs, custom, machine, right, col, y, f.Cell(x+col, y), want)
									}
								}
							}
						}
					}
				}
			}
		}
	}
}

func TestMachineSidebarContinuousRowsAtEveryWidth(t *testing.T) {
	t.Parallel()
	type row struct {
		Machine       string
		Row           SidebarRow
		Y             int
		Right, Header bool
	}
	for _, jobs := range []bool{false, true} {
		for _, folded := range []bool{false, true} {
			t.Run(fmt.Sprintf("jobs=%t/folded=%t", jobs, folded), func(t *testing.T) {
				t.Parallel()
				local, remote := continuousInput(t, true, jobs), continuousInput(t, true, jobs)
				local.SidebarConfig.UI.MachineSidebarStyle = "bands"
				for _, in := range []*Input{&local, &remote} {
					in.State.Workspaces[0].Section = model.SectionFavorite
					in.State.Workspaces[1].Section = model.SectionWork
				}
				if folded {
					remote.State.Apply(model.CmdToggleSection{Section: model.SectionFavorite})
				}
				m := MachineSidebar{Active: "local", Groups: []MachineGroup{
					{ID: "local", Label: "Local", Status: "online", Input: &local},
					{ID: "remote", Label: "Remote", Status: "online", Input: &remote},
				}, Oyagoi: &Oyagoi{Machine: "local", Workspace: local.State.Workspaces[0].ID}}
				rows := func() []row {
					ComposeMachines(local, &m)
					var result []row
					for _, hit := range m.Hits {
						if !hit.IsHeaderButton() {
							result = append(result, row{hit.Machine, hit.Row, hit.Rect.Y, hit.Right, hit.Header})
						}
					}
					return result
				}
				s := local.State
				lo, upper, normal := s.SidebarBounds()
				continuousWidth(local, normal)
				want := rows()
				for _, right := range []bool{false, true} {
					continuousWidth(local, normal)
					for width := upper; width >= model.SidebarCollapsedWidth; width-- {
						if right {
							s.RightSidebarSize = width
							s.RightSidebarMode = ""
							if width < lo {
								s.RightSidebarMode = "compact"
							}
						} else {
							s.SidebarSize, s.SidebarVisible = width, width >= lo
						}
						actual := s.SidebarArea().W
						if right {
							actual = s.RightSidebarArea().W
						}
						if actual != width {
							t.Fatalf("right=%t: got width %d, want %d", right, actual, width)
						}
						if got := rows(); !reflect.DeepEqual(got, want) {
							t.Fatalf("right=%t width=%d changes machine/row/order/Y\ngot=%+v\nwant=%+v", right, width, got, want)
						}
					}
				}
			})
		}
	}
}

func TestMachineSidebarRightHitsMatchRenderedRows(t *testing.T) {
	t.Parallel()
	for _, width := range []int{26, 37, 44, 72} {
		for _, jobs := range []bool{false, true} {
			t.Run(fmt.Sprintf("width=%d/jobs=%t", width, jobs), func(t *testing.T) {
				t.Parallel()
				local, remote := continuousInput(t, true, jobs), continuousInput(t, true, jobs)
				local.SidebarConfig.UI.MachineSidebarStyle = "bands"
				for _, in := range []*Input{&local, &remote} {
					in.State.RightSidebarSize = width
				}
				local.Panes[1].Status.Rune = "○"
				remote.Panes[1].Status.Rune = "◆"
				remote.Panes[2].Status.Rune = "●"
				local.Panes[1].DisplayAgent, local.Panes[2].DisplayAgent = "local-one", "local-two"
				remote.Panes[1].DisplayAgent, remote.Panes[2].DisplayAgent = "remote-one", "remote-two"
				remote.Jobs[0].Label, remote.Jobs[1].Label = "REMOTE1", "REMOTE2"
				m := MachineSidebar{Active: "local", Groups: []MachineGroup{
					{ID: "local", Label: "Local", Status: "online", Input: &local},
					{ID: "remote", Label: "Remote", Status: "online", Input: &remote},
				}}
				frame := ComposeClient(local, &m, "test", false).Frame
				var hits []MachineHit
				for _, hit := range m.Hits {
					if hit.Right && !hit.Rule {
						hits = append(hits, hit)
					}
				}
				const statusColumn, machineNameColumn = 3, 7 // Exclude the divider.
				area := local.State.RightSidebarArea()
				y := area.Y + 2 // Tabs and the fixed row are above the list.
				checkHit := func(machine string, row SidebarRow, header bool) MachineHit {
					t.Helper()
					if len(hits) == 0 {
						t.Fatalf("missing hit for %s row %+v at y=%d", machine, row, y)
					}
					hit := hits[0]
					hits = hits[1:]
					want := layout.Rect{X: area.X + 1, Y: y, W: width - 1, H: 1}
					if hit.Machine != machine || hit.Row != row || hit.Header != header || hit.Fold != header || hit.Rect != want {
						t.Fatalf("hit %+v, want machine=%s row=%+v header=%t rect=%+v", hit, machine, row, header, want)
					}
					y++
					return hit
				}
				for _, group := range m.Groups {
					heading := checkHit(group.ID, SidebarRow{}, true)
					name := machineSidebarBalanceLine(frame, area.X+machineNameColumn, heading.Rect.Y, len(group.Label))
					if fold := frame.Cell(heading.Rect.X, heading.Rect.Y).Content; fold != "▾" || name != group.Label {
						t.Fatalf("heading at %+v rendered fold=%q name=%q", heading, fold, name)
					}
					if jobs {
						for i, job := range group.Input.Jobs {
							hit := checkHit(group.ID, SidebarRow{Kind: RowJob, Line: i}, false)
							x := area.X + statusColumn
							line := machineSidebarBalanceLine(frame, x, hit.Rect.Y, area.X+width-x)
							want := [...]string{"run ", "done "}[i]
							if !strings.HasPrefix(line, want) || !strings.Contains(line, job.Label) {
								t.Fatalf("job at %+v rendered %q, want status %q and label %q", hit, line, want, job.Label)
							}
						}
					} else {
						for _, row := range RightAgentRows(*group.Input) {
							hit := checkHit(group.ID, row, false)
							x := area.X + statusColumn
							pane := group.Input.Panes[row.Pane]
							want := pane.Status.Rune
							if row.Line != 0 {
								want = pane.DisplayAgent
							}
							if got := machineSidebarBalanceLine(frame, x, hit.Rect.Y, utf8.RuneCountInString(want)); got != want {
								t.Fatalf("agent at %+v rendered %q at column %d, want %q", hit, got, statusColumn, want)
							}
						}
					}
					y += 2 // Blank rows between machines.
				}
				if len(hits) != 0 {
					t.Fatalf("unexpected right hits: %+v", hits)
				}
			})
		}
	}
}
