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

func TestDragSectionHeadingHasNoExtraUnderlineAndOnlyOneBlueLineAppears(t *testing.T) {
	// 1. Single-machine rules mode (shared background): dragging between two work cards
	//    must NOT underline the section heading; only the single drop line should be blue.
	s := testState(120, 35)
	s.Apply(model.CmdNewWorkspace{Cwd: "/tmp/work-a", Section: model.SectionWork, NoFocus: true})
	s.Apply(model.CmdNewWorkspace{Cwd: "/tmp/work-b", Section: model.SectionWork, NoFocus: true})
	drop := 2
	out := Compose(Input{
		ServerUI:         true,
		State:            s,
		Dragging:         true,
		DraggedWorkspace: 1,
		DragSection:      model.SectionWork,
		DropIndex:        &drop,
	})
	view := SidebarViewForInput(Input{ServerUI: true, State: s})
	ix, _, iw, _ := SidebarContent(s.SidebarArea())
	sectionY := -1
	for _, pos := range view.Rows {
		if !pos.Right && pos.Row.Kind == RowSection && pos.Row.Section == model.SectionWork {
			sectionY = pos.Y
			break
		}
	}
	if sectionY < 0 {
		t.Fatal("work section heading not found")
	}
	newBtn := SectionNewRect(ix, sectionY, iw)
	for x := ix; x < ix+iw; x++ {
		if x >= newBtn.X && x < newBtn.X+newBtn.W {
			continue
		}
		if c := out.Frame.Cell(x, sectionY); c != nil && c.Style.Underline != uv.UnderlineNone {
			t.Fatalf("section heading cell (%d,%d) %q has unexpected underline during mid-section drag: %+v", x, sectionY, c.Content, c.Style)
		}
	}
	blueRows := 0
	for y := view.Workspace.Rect.Y; y < view.Workspace.Rect.Y+view.Workspace.Rect.H; y++ {
		hasBlueLine := false
		for x := ix; x < ix+iw; x++ {
			c := out.Frame.Cell(x, y)
			if c == nil {
				continue
			}
			if (c.Content == "─" && reflect.DeepEqual(c.Style.Fg, out.Frame.Palette.Accent)) ||
				(c.Style.Underline != uv.UnderlineNone && reflect.DeepEqual(c.Style.UnderlineColor, out.Frame.Palette.Accent)) {
				hasBlueLine = true
				break
			}
		}
		if hasBlueLine {
			blueRows++
		}
	}
	if blueRows != 1 {
		t.Fatalf("expected exactly 1 blue insertion line row in rules mode, got %d", blueRows)
	}

	// 2. Multi-machine bands mode: dragging between two work cards must NOT underline
	//    the section heading; only the single insertion line row should be blue.
	localState, remoteState := testState(140, 35), testState(140, 35)
	localState.Apply(model.CmdNewWorkspace{Cwd: "/tmp/work-1", Section: model.SectionWork, NoFocus: true})
	localState.Apply(model.CmdNewWorkspace{Cwd: "/tmp/work-2", Section: model.SectionWork, NoFocus: true})
	local := Input{ServerUI: true, State: localState, Dragging: true, DraggedWorkspace: 1, DragSection: model.SectionWork, DropIndex: &drop}
	remote := Input{ServerUI: true, State: remoteState}
	local.SidebarConfig.UI.MachineSidebarStyle = "bands"
	remote.SidebarConfig.UI.MachineSidebarStyle = "bands"
	machines := MachineSidebar{
		Groups:            []MachineGroup{{ID: "local", Input: &local}, {ID: "remote", Input: &remote}},
		Active:            "local",
		DropMachine:       "local",
		DropSection:       model.SectionWork,
		DropSourceSection: model.SectionWork,
		DropIndex:         &drop,
	}
	mout := ComposeMachines(local, &machines)
	for _, hit := range machines.Hits {
		if hit.Machine == "local" && hit.Row.Kind == RowSection && hit.Row.Section == model.SectionWork {
			for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
				if c := mout.Frame.Cell(x, hit.Rect.Y); c != nil && c.Style.Underline != uv.UnderlineNone {
					t.Fatalf("bands section heading cell (%d,%d) %q has unexpected underline: %+v", x, hit.Rect.Y, c.Content, c.Style)
				}
			}
		}
	}

	// 3. Collapsed section target: dragging onto a collapsed section still draws
	//    exactly one blue line right below the section heading (on its rule row).
	collapsedState := testState(120, 35)
	collapsedState.Apply(model.CmdNewWorkspace{Cwd: "/tmp/fav-1", Section: model.SectionFavorite, NoFocus: true})
	collapsedState.Apply(model.CmdNewWorkspace{Cwd: "/tmp/work-1", Section: model.SectionWork, NoFocus: true})
	collapsedState.CollapsedSections = map[model.Section]bool{model.SectionFavorite: true}
	cout := Compose(Input{
		ServerUI:         true,
		State:            collapsedState,
		Dragging:         true,
		DraggedWorkspace: 2,
		DragSection:      model.SectionFavorite,
	})
	cview := SidebarViewForInput(Input{ServerUI: true, State: collapsedState})
	favY := -1
	for _, pos := range cview.Rows {
		if !pos.Right && pos.Row.Kind == RowSection && pos.Row.Section == model.SectionFavorite {
			favY = pos.Y
			break
		}
	}
	if favY < 0 {
		t.Fatal("collapsed favorites heading not found")
	}
	cix, _, ciw, _ := SidebarContent(collapsedState.SidebarArea())
	ruleBlue := 0
	for x := cix; x < cix+ciw; x++ {
		if c := cout.Frame.Cell(x, favY+1); c != nil && c.Content == "─" && reflect.DeepEqual(c.Style.Fg, cout.Frame.Palette.Accent) {
			ruleBlue++
		}
	}
	if ruleBlue != ciw {
		t.Fatalf("expected blue rule row below collapsed favorites heading (%d/%d cells)", ruleBlue, ciw)
	}
}
