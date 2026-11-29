package render

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/teststate"
	"image/color"
	"os"
	"path/filepath"
	"testing"
)

// The transparent fixture preserves v0.2.5 geometry, text and colors while
// changing permanent backgrounds and the active selection underline.
func TestSidebarStatusReferenceCells(t *testing.T) {
	if teststate.RunIsolatedParallel(t) {
		return
	}
	goldenData, err := os.ReadFile("testdata/sidebar_status_transparent_sha256.json")
	if err != nil {
		t.Fatal(err)
	}
	golden := map[string]string{}
	if err := json.Unmarshal(goldenData, &golden); err != nil {
		t.Fatal(err)
	}
	checked := 0
	for _, server := range []bool{false, true} {
		for _, jobs := range []bool{false, true} {
			for _, overflow := range []bool{false, true} {
				for _, custom := range []bool{false, true} {
					for _, width := range []int{18, 20, 26, 40, 72} {
						s := model.New("/tmp/sidebar-reference", 240, 44)
						s.SidebarVisible, s.SidebarSize, s.RightSidebarSize = true, width, width
						s.AgentScope = "all"
						n := 3
						if overflow {
							n = 24
						}
						for i := 1; i < n; i++ {
							s.Apply(model.CmdNewWorkspace{Cwd: "/tmp/sidebar-reference", NoFocus: true})
						}
						in := Input{State: s, ServerUI: server, JobsPanel: jobs, Panes: map[int]*PaneSnap{}}
						for i, ws := range s.Workspaces {
							ws.Name, ws.CustomName = fmt.Sprintf("Workspace_%02d_LONG_NAME", i), true
							pid := ws.TabRef().Layout.Focused()
							in.Panes[pid] = &PaneSnap{Agent: "codex", Title: "Task title", Status: StatusGlyph{Rune: "●", Color: color.RGBA{R: 80, G: 180, B: 90, A: 255}, Bold: true, Key: "working"}}
							in.Jobs = append(in.Jobs, JobRow{ID: fmt.Sprintf("j%03d", i), Label: "Job_long_name", Status: "running", Color: color.RGBA{R: 180, A: 255}, Elapsed: "2s"})
						}
						if custom {
							in.SidebarConfig.UI.Sidebar.Spaces.Rows = [][]config.SidebarToken{{{Token: "state_icon"}, {Token: "workspace"}}}
							in.SidebarConfig.UI.Sidebar.Agents.Rows = [][]config.SidebarToken{{{Token: "state_icon"}, {Token: "pane"}, {Token: "workspace"}}}
							in.SidebarConfig.UI.TransparentSidebarCards = true
						}
						for _, style := range []string{"", "rules", "bands"} {
							machine := style != ""
							key := fmt.Sprintf("server-%t_jobs-%t_overflow-%t_custom-%t_machine-%t_width-%d", server, jobs, overflow, custom, machine, width)
							var f *Frame
							if machine {
								if style == "rules" {
									key += "_style-rules"
								}
								in.SidebarConfig.UI.MachineSidebarStyle = style
								m := MachineSidebar{Active: "local", Groups: []MachineGroup{{ID: "local", Label: "Local", Status: "online", Input: &in}, {ID: "remote", Label: "Remote", Status: "awaiting approval", Reason: "https://example.invalid/approval/full-url?confirm=one", Input: &in}}}
								f = ComposeMachines(in, &m).Frame
							} else {
								f = Compose(in).Frame
							}
							for _, right := range []bool{false, true} {
								x := 0
								if right {
									x = s.Cols - width
								}
								var cells []uv.Cell
								for y := 0; y < s.Rows; y++ {
									for dx := 0; dx < width; dx++ {
										cell := *f.Cell(x+dx, y)
										// Only the requested boundary color changed. Keep the
										// reference's color here; sidebar_boundary_test checks
										// the new color and every other cell still matches exactly.
										if !right && dx == width-1 || right && dx == 0 {
											cell.Style.Fg = f.Palette.Dim
											// Junctions intentionally join the pane frame to this line.
											// The dedicated frame regression checks their geometry.
											if cell.Content == "├" || cell.Content == "┤" {
												cell.Content = "│"
											}
										}
										cells = append(cells, cell)
									}
								}
								data, err := json.Marshal(cells)
								if err != nil {
									t.Fatal(err)
								}
								name := fmt.Sprintf("%s_right-%t.json", key, right)
								if got := fmt.Sprintf("%x", sha256.Sum256(data)); got != golden[name] {
									t.Errorf("transparent reference cells differ: %s got=%s want=%s", name, got, golden[name])
								}
								checked++
								if dir := os.Getenv("SIDEBAR_REFERENCE_OUT"); dir != "" {
									if err := os.MkdirAll(dir, 0755); err != nil {
										t.Fatal(err)
									}
									if err := os.WriteFile(filepath.Join(dir, fmt.Sprintf("%s_right-%t.json", key, right)), data, 0644); err != nil {
										t.Fatal(err)
									}
								}
							}
						}
					}
				}
			}
		}
	}
	if checked != len(golden) {
		t.Fatalf("checked=%d golden=%d", checked, len(golden))
	}

}
