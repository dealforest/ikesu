package render

import (
	"reflect"
	"strings"
	"testing"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/model"
)

func TestDragInsertionNeverOverwritesWorkspaceTextOrLeaksAcrossSections(t *testing.T) {
	// 1. Single-machine / non-bands mode: dropping before an existing workspace card
	//    must NOT overwrite the workspace's label row with "─".
	s := testState(120, 35)
	s.Apply(model.CmdNewWorkspace{Cwd: "/tmp/work-a", Section: model.SectionWork, NoFocus: true})
	s.Apply(model.CmdNewWorkspace{Cwd: "/tmp/work-b", Section: model.SectionWork, NoFocus: true})
	drop := 1
	out := Compose(Input{
		State:            s,
		Dragging:         true,
		DraggedWorkspace: 2,
		DropIndex:        &drop,
	})
	view := SidebarViewForInput(Input{State: s})
	ws1Y := -1
	for _, pos := range view.Rows {
		if !pos.Right && pos.Row.Kind == RowWorkspace && pos.Row.Ws == 1 {
			ws1Y = pos.Y
			break
		}
	}
	if ws1Y < 0 {
		t.Fatal("workspace 1 row not found")
	}
	ix, _, iw, _ := SidebarContent(s.SidebarArea())
	var line strings.Builder
	for x := ix; x < ix+iw; x++ {
		if c := out.Frame.Cell(x, ws1Y); c != nil {
			line.WriteString(c.Content)
		}
	}
	if strings.Contains(line.String(), "────") {
		t.Fatalf("workspace 1 label row was overwritten by horizontal rule: %q", line.String())
	}

	// 2. Machine sidebar (non-bands, 2 machines so drawExpanded executes):
	//    dragging onto empty Favorites section must NOT draw an insertion line
	//    on an unrelated section's workspace row.
	localState, remoteState := testState(140, 35), testState(140, 35)
	localState.Apply(model.CmdNewWorkspace{Cwd: "/tmp/work-1", Section: model.SectionWork, NoFocus: true})
	local := Input{ServerUI: true, State: localState, Dragging: true, DraggedWorkspace: 1, DragSection: model.SectionFavorite}
	remote := Input{ServerUI: true, State: remoteState}
	machines := MachineSidebar{
		Groups:            []MachineGroup{{ID: "local", Input: &local}, {ID: "remote", Input: &remote}},
		Active:            "local",
		DropMachine:       "local",
		DropSection:       model.SectionFavorite,
		DropSourceSection: model.SectionWork,
	}
	mout := ComposeMachines(local, &machines)
	checked := 0
	for _, hit := range machines.Hits {
		if hit.Machine == "local" && hit.Row.Kind == RowWorkspace && localState.Workspaces[hit.Row.Ws].SidebarSection() != model.SectionFavorite {
			checked++
			for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
				c := mout.Frame.Cell(x, hit.Rect.Y)
				if c != nil && c.Content == "─" && reflect.DeepEqual(c.Style.Fg, mout.Frame.Palette.Accent) {
					t.Fatalf("unrelated workspace row %d was overwritten with accent rule", hit.Row.Ws)
				}
				if c != nil && c.Style.Underline != uv.UnderlineNone && reflect.DeepEqual(c.Style.UnderlineColor, mout.Frame.Palette.Accent) {
					t.Fatalf("unrelated workspace row %d got stray accent underline", hit.Row.Ws)
				}
			}
		}
	}
	if checked == 0 {
		t.Fatal("expected to inspect at least one non-favorite local workspace row in multi-machine sidebar")
	}
}
