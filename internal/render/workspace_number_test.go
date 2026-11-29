package render

import (
	"fmt"
	"strings"
	"testing"

	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/model"
)

func TestWorkspaceNumberFollowsVisibleOrder(t *testing.T) {
	s := model.New("/tmp", 100, 30)
	for i := 0; i < 3; i++ {
		s.Apply(model.CmdNewWorkspace{})
	}
	for i, section := range []model.Section{model.SectionWork, model.SectionNone, model.SectionFavorite, model.SectionPersonal} {
		s.Apply(model.CmdSetSection{Index: i, Section: section})
	}
	check := func() {
		t.Helper()
		order := s.VisibleWorkspaceOrder()
		for i := range s.Workspaces {
			want := ""
			for rank, index := range order {
				if i == index {
					want = fmt.Sprint(rank + 1)
					break
				}
			}
			f := NewFrame(60, 1)
			row := SidebarRow{Kind: RowWorkspace, Ws: i}
			configured := []config.SidebarToken{{Token: "workspace"}}
			in := Input{State: s, WorkspaceNames: map[int]string{i: "NAME"}}
			in.SidebarConfig.UI.Sidebar.Spaces.Rows = [][]config.SidebarToken{configured}
			number := sidebarSpaceNumber{value: spaceRanks(in).number(s, row)}
			drawConfiguredSpace(f, s, in, row, configured, 0, 0, 60, number)
			got := strings.TrimSpace(frameLine(f, 0))
			got = strings.TrimSpace(strings.TrimPrefix(got, "▌"))
			expected := strings.TrimSpace(want + " NAME")
			if got != expected {
				t.Fatalf("workspace %d: got %q want %q, order %v", i, got, expected, order)
			}
		}
	}
	check()
	s.Apply(model.CmdToggleSection{Section: model.SectionPersonal})
	check()
	s.Apply(model.CmdMoveWorkspace{Index: 0, InsertIndex: 3})
	check()
	s.Apply(model.CmdCloseWorkspace{Index: 1})
	check()
	s.Workspaces[0].Worktree = &api.WorkspaceWorktreeInfo{RepoKey: "repo"}
	s.Workspaces[0].GroupCollapsed = true
	s.Workspaces[1].Worktree = &api.WorkspaceWorktreeInfo{RepoKey: "repo", IsLinkedWorktree: true}
	s.Active = 0
	check()
}

func TestWorkspaceNumberDoesNotChangeWhenScrolled(t *testing.T) {
	s := model.New("/tmp", 100, 24)
	for i := 0; i < 11; i++ {
		s.Apply(model.CmdNewWorkspace{Cwd: "/tmp", NoFocus: true})
	}
	names := map[int]string{}
	for i := range s.Workspaces {
		names[i] = fmt.Sprintf("name%d", i)
	}
	cfg := config.Config{}
	cfg.UI.Sidebar.Spaces.Rows = [][]config.SidebarToken{{{Token: "workspace"}}}
	seen := map[int]bool{}
	for _, offset := range []int{0, 3, 8, 100} {
		in := Input{State: s, WorkspaceNames: names, SidebarConfig: cfg, SidebarScroll: offset}
		frame := Compose(in).Frame
		for _, row := range SidebarViewForInput(in).Rows {
			if row.Right || row.Row.Kind != RowWorkspace {
				continue
			}
			index := row.Row.Ws
			want := fmt.Sprintf("%d name%d", index+1, index)
			if line := frameLine(frame, row.Y); !strings.Contains(line, want) {
				t.Fatalf("offset %d row %d: %q, want %q", offset, index, line, want)
			}
			seen[index] = true
		}
	}
	if len(seen) < 4 {
		t.Fatalf("scroll did not expose enough workspace rows: %v", seen)
	}
}

func TestWorkspaceNumberWidthAndNameBudget(t *testing.T) {
	t.Parallel()
	for _, width := range []int{26, 18, 10} {
		t.Run(fmt.Sprint(width), func(t *testing.T) {
			t.Parallel()
			in := numberedWorkspaceInput(1, 12)
			s := in.State
			s.SidebarMin, s.SidebarSize = 2, width
			s.WorkspaceDensity = "slim"
			s.CollapsedSections = map[model.Section]bool{}
			s.Workspaces[0].Name = "alphabet-very-long-sidebar-name"
			in.Git = map[int]GitStatus{0: {Branch: "main"}}
			for wi := 9; wi < 12; wi++ {
				s.Workspaces[wi].Section = model.SectionWork
			}

			for _, folded := range []bool{false, true} {
				s.CollapsedSections[model.SectionWork] = folded
				in.SidebarConfig.UI.MachineSidebarStyle = "rules"
				m := MachineSidebar{Active: "local", Groups: []MachineGroup{{ID: "local", Input: &in}, {ID: "remote", Label: "Remote"}}}
				frame := ComposeMachines(in, &m).Frame
				found := 0
				for _, pos := range m.Hits {
					if pos.Right || pos.Machine != "local" || pos.Row.Ws != 0 {
						continue
					}
					line := frameLine(frame, pos.Rect.Y)
					switch pos.Row.Kind {
					case RowWorkspace:
						found++
						prefix := "▌●  1 "
						if folded {
							prefix = "▌● 1 "
						}
						available := max(width, model.SidebarMinDefault) - 1
						if !folded {
							available = width - 1
						}
						want := prefix + truncate(s.Workspaces[0].Name, available-ansi.StringWidth(prefix))
						want = ansi.Truncate(want, width-1, "")
						if !strings.HasPrefix(line, want+"│") {
							t.Fatalf("folded=%t got %q, want prefix %q", folded, line, want+"│")
						}
					case RowGit:
						found++
						if !strings.HasPrefix(line, "▌  ● 1  ") {
							t.Fatalf("git indentation changed: %q", line)
						}
					}
				}
				if found != 2 {
					t.Fatalf("folded=%t got %d rows for space 1, want 2", folded, found)
				}
			}
		})
	}
}

func TestWorkspaceNumberWidthSharedByMachinesAndHQ(t *testing.T) {
	t.Parallel()
	for _, custom := range []bool{false, true} {
		t.Run(fmt.Sprintf("custom=%t", custom), func(t *testing.T) {
			t.Parallel()
			local := numberedWorkspaceInput(1, 8)
			local.SidebarConfig.UI.MachineSidebarStyle = "bands"
			remote := numberedWorkspaceInput(9, 12)
			if custom {
				remote = numberedWorkspaceInput(1, 12)
				rows := [][]config.SidebarToken{{{Token: "state_icon"}, {Token: "workspace"}}}
				local.SidebarConfig.UI.Sidebar.Spaces.Rows = rows
				remote.SidebarConfig.UI.Sidebar.Spaces.Rows = rows
			}
			m := MachineSidebar{
				Active: "local",
				Groups: []MachineGroup{
					{ID: "local", Label: "Local", Input: &local},
					{ID: "remote", Label: "Remote", Status: "online", Input: &remote},
				},
				Collapsed: map[string]bool{},
				Oyagoi:    &Oyagoi{Machine: "remote", Workspace: 12, HideOriginal: true},
			}
			for _, fold := range []struct {
				machine, hq bool
			}{{}, {machine: true}, {machine: true, hq: true}} {
				m.Collapsed["remote"], m.Oyagoi.Collapsed = fold.machine, fold.hq
				out := ComposeMachines(local, &m)
				width := 2
				wantCount := 8 + len(remote.State.Workspaces)
				if fold.machine {
					wantCount = 9
				}
				if fold.hq {
					width, wantCount = 1, 8
				}
				count, lastY := 0, 0
				for _, hit := range m.Hits {
					if hit.Right || hit.OfflineOyagoi || hit.Row.Kind != RowWorkspace || hit.Workspace == 0 {
						continue
					}
					count++
					lastY = hit.Rect.Y
					line := frameLine(out.Frame, hit.Rect.Y)
					want := fmt.Sprintf("%*d space-%02d", width, hit.Workspace, hit.Workspace)
					numberX := 4
					if !strings.HasPrefix(ansi.Cut(line, numberX, 25), want) {
						t.Fatalf("fold=%+v machine=%s HQ=%t got %q, want %q at column %d", fold, hit.Machine, hit.Oyagoi, line, want, numberX+1)
					}
					if out.Frame.Cell(hit.Rect.X+1, hit.Rect.Y).Content != "●" {
						t.Fatalf("status column moved: %q", line)
					}
				}
				if count != wantCount {
					t.Fatalf("fold=%+v got %d cards, want %d", fold, count, wantCount)
				}
				if !custom && !fold.machine {
					var sample strings.Builder
					for y := 2; y <= lastY; y++ {
						fmt.Fprintln(&sample, ansi.Cut(frameLine(out.Frame, y), 0, 26))
					}
					t.Logf("26 columns\n%s", sample.String())
				}
			}
		})
	}
}

func numberedWorkspaceInput(first, last int) Input {
	s := model.New("/tmp", 160, 40)
	s.SidebarSize, s.WorkspaceDensity = 26, "oneline"
	in := Input{State: s, ServerUI: true, Panes: map[int]*PaneSnap{}}
	for id := first; id <= last; id++ {
		if id != first {
			s.Apply(model.CmdNewWorkspace{Cwd: "/tmp", NoFocus: true})
		}
		ws := s.Workspaces[id-first]
		ws.ID, ws.Name, ws.CustomName = id, fmt.Sprintf("space-%02d", id), true
		in.Panes[ws.TabRef().Layout.Focused()] = &PaneSnap{Status: StatusGlyph{Rune: "●", Key: "done", Color: Peach}}
	}
	return in
}
