package render

import (
	"fmt"
	"strings"
	"testing"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/model"
)

func TestMachineSidebarUnderlines(t *testing.T) {
	t.Parallel()
	for _, theme := range config.ThemeNames {
		for _, width := range []int{26, 44} {
			for _, density := range []string{"slim", "oneline"} {
				t.Run(fmt.Sprintf("%s/%d/%s", theme, width, density), func(t *testing.T) {
					local, remote := continuousInput(t, true, false), continuousInput(t, true, false)
					local.SidebarConfig.UI.MachineSidebarStyle = "bands"
					for _, in := range []*Input{&local, &remote} {
						continuousWidth(*in, width)
						in.SidebarConfig.Theme.Name = theme
						in.State.WorkspaceDensity = density
						in.State.AgentScope = "all"
						in.State.Workspaces[0].Section = model.SectionWork
						in.State.Workspaces[1].Section = model.SectionPersonal
					}
					m := MachineSidebar{Active: "local", Groups: []MachineGroup{
						{ID: "local", Label: "Local", Status: "online", Input: &local},
						{ID: "remote", Label: "Remote", Status: "online", Input: &remote},
						{ID: "pending", Label: "Gate", Status: "awaiting approval", Reason: "Open approval page"},
						{ID: "offline", Label: "Offline", Status: "disconnected"},
					}}
					f := ComposeMachines(local, &m).Frame
					buttons := map[[2]int]bool{}
					labels := map[string]int{}
					agents := 0
					for _, hit := range m.Hits {
						if hit.Right && hit.Row.Kind == RowAgent {
							agents++
						}
						if !hit.IsHeaderButton() {
							continue
						}
						var label strings.Builder
						for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
							buttons[[2]int{x, hit.Rect.Y}] = true
							label.WriteString(f.Cell(x, hit.Rect.Y).Content)
						}
						labels[label.String()]++
					}
					if labels["[new]"] != 2 || labels["[connect]"] != 1 || labels["[disconnect]"] != 1 || agents == 0 {
						t.Fatalf("missing machine actions or agent cards: buttons=%v agent rows=%d", labels, agents)
					}

					single := ComposeMachines(local, &MachineSidebar{Active: "local", Groups: m.Groups[:1]}).Frame
					plain := Compose(local).Frame
					if title := plain.Cell(1, 0); theme == "kanagawa" && (title.Content != "s" || title.Style.Underline != uv.UnderlineNone) {
						t.Fatalf("local-only Kanagawa spaces title changed: %+v", title)
					}
					for _, area := range []model.Rect{local.State.SidebarArea(), local.State.RightSidebarArea()} {
						for y := area.Y; y < area.Y+area.H; y++ {
							for x := area.X; x < area.X+area.W; x++ {
								cell := f.Cell(x, y)
								want := uv.UnderlineNone
								if buttons[[2]int{x, y}] {
									want = uv.UnderlineSingle
								}
								if cell.Style.Underline != want {
									t.Errorf("cell (%d,%d) %q: underline=%v want=%v", x, y, cell.Content, cell.Style.Underline, want)
								}
								if *single.Cell(x, y) != *plain.Cell(x, y) {
									t.Fatalf("local-only sidebar differs at (%d,%d)", x, y)
								}
							}
						}
					}

					local.Dragging, local.DraggedWorkspace, local.DragSection = true, 1, model.SectionWork
					drag := ComposeMachines(local, &m).Frame
					draggedHeading := false
					for _, hit := range m.Hits {
						if hit.Right || hit.Machine != m.Active || hit.Row.Kind != RowSection || hit.Row.Section != local.DragSection {
							continue
						}
						draggedHeading = true
						x, y := hit.Rect.X+1, hit.Rect.Y
						fold := drag.Cell(x, y)
						insertion := drag.Cell(hit.SectionNew.X, y)
						if fold.Content != "▾" || fold.Style.Fg != f.Palette.Accent || fold.Style.Underline != uv.UnderlineSingle {
							t.Fatalf("drag target fold lost its accent underline: %+v", fold)
						}
						if insertion.Content != "[" || insertion.Style.Underline != uv.UnderlineSingle || insertion.Style.UnderlineColor != f.Palette.Accent {
							t.Fatalf("insertion underline lost at the group button: %+v", insertion)
						}
					}
					if !draggedHeading {
						t.Fatal("drag target group missing")
					}

					local.Dragging, local.DragSection = false, ""
					local.Copied = "Copied 2 lines"
					copied := ComposeMachines(local, &m).Frame
					menu := sidebarMenuRect(local.State, true, false)
					for i, ch := range local.Copied {
						cell := copied.Cell(menu.X+menu.W+i, menu.Y)
						want := uv.UnderlineNone
						if i < len("Copied 2") {
							want = uv.UnderlineSingle
						}
						if cell.Content != string(ch) || cell.Style.Underline != want {
							t.Fatalf("copy feedback cell %d: %+v, want %q with underline=%v", i, cell, ch, want)
						}
					}
				})
			}
		}
	}
}
