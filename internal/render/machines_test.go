package render

import (
	uv "github.com/charmbracelet/ultraviolet"
	"reflect"
	"strings"
	"testing"

	"github.com/kazuph/ikesu/internal/model"
)

func TestMachineApprovalStateAndWholeURLWrapWithoutOverwritingPane(t *testing.T) {
	for _, status := range []string{"awaiting approval", "承認待ち。クリックで承認ページを開く"} {
		in := Input{State: testState(160, 45)}
		url := "https://example.invalid/check/token-with-a-full-query?confirm=one&machine=remote"
		machines := MachineSidebar{Groups: []MachineGroup{{ID: "local", Label: "Local", Status: "online", Input: &in}, {ID: "remote", Label: "Mini test", Status: status, Reason: url}}, Active: "local"}
		out := ComposeMachines(in, &machines)
		area := SidebarViewForInput(in).Agents.Rect
		var text strings.Builder
		for y := area.Y; y < area.Y+area.H; y++ {
			var row strings.Builder
			for x := area.X; x < area.X+area.W; x++ {
				row.WriteString(out.Frame.Cell(x, y).Content)
			}
			text.WriteString(strings.TrimRight(row.String(), " "))
		}
		if !strings.Contains(text.String(), status) || !strings.Contains(text.String(), url) {
			t.Fatalf("approval state/URL lost: %q", text.String())
		}
		found := false
		for _, hit := range machines.Hits {
			if hit.Machine == "remote" && hit.Header {
				found = true
			}
		}
		if !found {
			t.Fatal("approval retry header has no input target")
		}
		plain := Compose(in)
		pane := in.State.PanesArea()
		for y := pane.Y; y < pane.Y+pane.H; y++ {
			for x := pane.X; x < pane.X+pane.W; x++ {
				if !reflect.DeepEqual(out.Frame.Cell(x, y), plain.Frame.Cell(x, y)) {
					t.Fatal("approval state overwrote active Local pane", x, y)
				}
			}
		}
	}
}

func TestMachineApprovalRowsStayAtConfiguredWidthWhileDragging(t *testing.T) {
	in := Input{State: testState(240, 60)}
	for _, normal := range []int{model.SidebarMinDefault, model.SidebarNormalDefault, model.SidebarMaxDefault} {
		in.SidebarConfig.UI.RightSidebarWidth = &normal
		m := MachineSidebar{Active: "local", Groups: []MachineGroup{
			{ID: "remote", Status: "awaiting approval", Reason: "https://example.invalid/check/token-with-a-full-query?confirm=one&machine=remote"},
			{ID: "local", Input: &in},
		}}
		in.State.RightSidebarSize = model.SidebarMinDefault
		want := m.rightRows(in)
		for width := model.SidebarMinDefault; width >= model.SidebarCollapsedWidth; width-- {
			in.State.RightSidebarSize = width
			if got := m.rightRows(in); !reflect.DeepEqual(got, want) {
				t.Fatalf("configured=%d actual=%d changed approval text/row count/targets", normal, width)
			}
		}
	}
}

func TestMachineSidebarKeepsOriginalIDsAndOnlySelectedEndpointAccent(t *testing.T) {
	localState, remoteState := testState(160, 45), testState(160, 45)
	for i, state := range []*Input{{State: localState}, {State: remoteState}} {
		state.State.Workspaces[0].ID = 1
		state.State.Workspaces[0].Name = []string{"Local real", "Remote real"}[i]
		state.State.Workspaces[0].CustomName = true
	}
	local := Input{ServerUI: true, State: localState}
	local.SidebarConfig.UI.MachineSidebarStyle = "bands"
	remote := Input{ServerUI: true, State: remoteState}
	remote.SidebarConfig.UI.MachineSidebarStyle = "bands"
	machines := MachineSidebar{Groups: []MachineGroup{{ID: "local", Label: "Local", Status: "online", Input: &local}, {ID: "m-original", Label: "Mini test", Status: "online", Input: &remote}}, Active: "local"}
	for _, selected := range []string{"local", "m-original"} {
		machines.Active = selected
		active := local
		if selected != "local" {
			active = remote
		}
		out := ComposeMachines(active, &machines)
		text := screenText(t, out, 160, 45)
		for _, want := range []string{"Local real", "Remote real", "▾     Local", "▾  ●  Mini test"} {
			if !strings.Contains(text, want) {
				t.Fatal("missing machine/sidebar content", want)
			}
		}
		found := map[string]MachineHit{}
		for _, hit := range machines.Hits {
			if hit.Row.Kind == RowWorkspace && hit.Workspace != 0 {
				found[hit.Machine] = hit
			}
		}
		if len(found) != 2 {
			t.Fatal("machine workspace hit targets missing", found)
		}
		for machine, hit := range found {
			if hit.Workspace != 1 {
				t.Fatal("machine workspace ID was rewritten", hit)
			}
			cell := out.Frame.Cell(hit.Rect.X, hit.Rect.Y)
			if (cell.Style.Bg != nil) != (machine == selected) || cell.Content == "▌" {
				t.Fatal("wrong background selection across endpoints", machine, selected, cell.Style)
			}
		}
	}
	if localState.Active != 0 || remoteState.Active != 0 {
		t.Fatal("composition changed endpoint navigation state")
	}
	plain := Compose(local)
	without := ComposeMachines(local, nil)
	if !reflect.DeepEqual(plain, without) {
		t.Fatal("no-machine composition changed")
	}
}

func TestMachineSidebarScrollRetainsHeadingsAndFullCardWidth(t *testing.T) {
	local, remote, second := Input{ServerUI: true, State: testState(160, 23)}, Input{ServerUI: true, State: testState(160, 23)}, Input{ServerUI: true, State: testState(160, 23)}
	local.SidebarConfig.UI.MachineSidebarStyle = "bands"
	for i := 0; i < 5; i++ {
		remote.State.Apply(model.CmdNewWorkspace{Cwd: t.TempDir(), NoFocus: true})
	}
	m := MachineSidebar{Active: "local", Groups: []MachineGroup{{ID: "local", Input: &local}, {ID: "remote", Label: "Mini test", Input: &remote}, {ID: "second", Label: "Second mini", Input: &second}}}
	for _, scenario := range []struct{ offset, remoteHeader, firstCard, secondHeader int }{{0, 9, 0, -1}, {3, 7, 1, -1}, {11, 7, 5, 15}, {15, 7, 5, 15}} {
		m.Scroll = scenario.offset
		out := ComposeMachines(local, &m)
		if m.MaxScroll != 11 || m.Scroll != min(scenario.offset, m.MaxScroll) {
			t.Fatalf("scroll=%d max=%d at offset %d, want clamped to 11", m.Scroll, m.MaxScroll, scenario.offset)
		}
		if out.Frame.Cell(0, 2).Content != "▾" || out.Frame.Cell(2, 4).Content != "▾" {
			t.Fatal("Local section heading scrolled out")
		}
		found := false
		for _, hit := range m.Hits {
			area := SidebarViewForInput(local).Workspace.Rect
			if hit.Right || hit.Rect.Y >= area.Y+area.H {
				continue
			}
			if !hit.IsHeaderButton() {
				wantX := area.X
				if !hit.Header {
					wantX++
				}
				if hit.Rect.X != wantX || hit.Rect.X+hit.Rect.W != area.X+area.W {
					t.Fatal("scrolling changed the machine row's horizontal bounds", hit)
				}
			}
			if hit.Header && hit.Machine == "remote" && hit.Rect.Y != scenario.remoteHeader {
				t.Fatal("machine heading moved with cards", hit, scenario)
			}
			if hit.Workspace != 0 && hit.Row.Kind == RowWorkspace && hit.Machine == "remote" && !found {
				if hit.Row.Ws != scenario.firstCard {
					t.Fatal("wrong first visible card", hit, scenario)
				}
				found = true
			}
			if hit.Header && hit.Machine == "second" && hit.Rect.Y != scenario.secondHeader {
				t.Fatal("next group clipped or misplaced", hit, scenario)
			}
		}
		if !found && scenario.firstCard >= 0 {
			t.Fatal("remote cards disappeared")
		}
		if scenario.secondHeader >= 0 {
			if out.Frame.Cell(0, scenario.secondHeader).Content != "▾" {
				t.Fatal("second machine heading missing")
			}
		}
	}
}

func TestMachineSidebarDropIndicatorUsesRemoteGroupCoordinates(t *testing.T) {
	localState, remoteState := testState(160, 45), testState(160, 45)
	remoteState.Workspaces[0].Section = model.SectionFavorite
	remoteState.Apply(model.CmdNewWorkspace{Cwd: t.TempDir(), NoFocus: true})
	remoteState.Apply(model.CmdNewWorkspace{Cwd: t.TempDir(), NoFocus: true})
	local, remote := Input{ServerUI: true, State: localState}, Input{ServerUI: true, State: remoteState}
	remote.SidebarConfig.UI.MachineSidebarStyle = "bands"
	local.SidebarConfig.UI.MachineSidebarStyle = "bands"
	drop := 3
	remote.Dragging, remote.DraggedWorkspace, remote.DropIndex = true, 1, &drop
	machines := MachineSidebar{Groups: []MachineGroup{{ID: "local", Input: &local}, {ID: "remote", Input: &remote}}, Active: "remote"}
	out := ComposeMachines(remote, &machines)
	last := -1
	for _, hit := range machines.Hits {
		if hit.Machine == "remote" && hit.Row.Ws == 2 && hit.Row.isWorkspaceCard() {
			last = max(last, hit.Rect.Y)
		}
	}
	if last < 0 {
		t.Fatal("remote card hit area missing")
	}
	area := SidebarViewForInput(remote).Workspace.Rect
	for x := area.X + 2; x < area.X+area.W; x++ {
		cell := out.Frame.Cell(x, last+1)
		if cell.Content != "─" || !reflect.DeepEqual(cell.Style.Fg, out.Frame.Palette.Accent) {
			t.Fatal("remote insertion line missing", x, last+1, cell)
		}
	}
	machines.Active = "local"
	out = ComposeMachines(local, &machines)
	if out.Frame.Cell(area.X+2, last+1).Content == "─" {
		t.Fatal("hidden remote drag leaked into Local")
	}
	machines.DropMachine, machines.DropIndex = "remote", &drop
	out = ComposeMachines(local, &machines)
	if out.Frame.Cell(area.X+2, last+1).Content != "─" {
		t.Fatal("pending remote drop indicator was not drawn while Local remains selected")
	}
}

func TestPendingMachineSectionHighlightsOnlyItsTargetWithoutSelectingRemote(t *testing.T) {
	localState, remoteState := testState(160, 45), testState(160, 45)
	remoteState.Apply(model.CmdNewWorkspace{Cwd: t.TempDir(), NoFocus: true, Section: model.SectionWork})
	local, remote := Input{ServerUI: true, State: localState}, Input{ServerUI: true, State: remoteState}
	local.SidebarConfig.UI.MachineSidebarStyle = "bands"
	machines := MachineSidebar{Groups: []MachineGroup{{ID: "local", Input: &local}, {ID: "remote", Input: &remote}}, Active: "local", DropMachine: "remote", DropSection: model.SectionWork}
	plainMachines := machines
	plainMachines.DropMachine, plainMachines.DropSection = "", ""
	plain := ComposeMachines(local, &plainMachines).Frame
	out := ComposeMachines(local, &machines)
	found, insertionFound := false, false
	for _, hit := range machines.Hits {
		if hit.Machine == "remote" && hit.Row.Kind == RowSection && hit.Row.Section == model.SectionWork {
			found = true
			marked := false
			for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
				cell := out.Frame.Cell(x, hit.Rect.Y)
				if cell.Width == 0 {
					previous := out.Frame.Cell(x-1, hit.Rect.Y)
					if previous == nil || previous.Width != 2 {
						t.Fatal("section header has an orphaned wide-character continuation", x)
					}
					cell = previous
				}
				if reflect.DeepEqual(cell.Style.Fg, out.Frame.Palette.Accent) && cell.Style.Underline != uv.UnderlineNone {
					marked = true
				}
				if cell.Style.Bg != nil {
					t.Fatal("pending section target is not highlighted across its header", x)
				}
			}
			if !marked {
				t.Fatal("pending section label lost its accent underline")
			}
		}
		if hit.Machine == "remote" && hit.Workspace != 0 && out.Frame.Cell(hit.Rect.X, hit.Rect.Y).Content == "▌" {
			t.Fatal("pending section move selected a hidden Remote card")
		}
		if hit.Machine == "remote" && hit.Row.Kind == RowWorkspace && remoteState.Workspaces[hit.Row.Ws].SidebarSection() == model.SectionWork {
			insertionFound = true
			y := hit.Rect.Y - 1
			if out.Frame.Cell(hit.Rect.X-1, y).Content != "│" {
				t.Fatal("pending section move erased the guide")
			}
			for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
				cell := out.Frame.Cell(x, y)
				if base := plain.Cell(x, y); cell.Content != base.Content || cell.Width != base.Width {
					t.Fatalf("insertion line obscured the group heading at %d,%d: %+v", x, y, cell)
				}
				if cell.Width != 0 && (cell.Style.Underline != uv.UnderlineSingle || cell.Style.UnderlineColor != out.Frame.Palette.Accent) {
					t.Fatalf("pending section move has no insertion underline at %d,%d: %+v", x, y, cell)
				}
			}
		}
	}
	if !found || !insertionFound || remote.DragSection != "" || localState.Active != 0 || remoteState.Active != 0 {
		t.Fatal("missing target or composition mutated endpoint navigation")
	}
}

func TestMachineInsertionBeforeCardPreservesCards(t *testing.T) {
	local, remote := Input{ServerUI: true, State: testState(160, 45)}, Input{ServerUI: true, State: testState(160, 45)}
	remote.SidebarConfig.UI.MachineSidebarStyle = "bands"
	local.SidebarConfig.UI.MachineSidebarStyle = "bands"
	remote.State.Apply(model.CmdNewWorkspace{Cwd: t.TempDir(), NoFocus: true})
	remote.State.Apply(model.CmdNewWorkspace{Cwd: t.TempDir(), NoFocus: true})
	drop := 1
	for _, gap := range []int{0, 1} {
		remote.SidebarConfig.UI.Sidebar.Spaces.RowGap = gap
		m := MachineSidebar{Active: "remote", Groups: []MachineGroup{{ID: "local", Input: &local}, {ID: "remote", Input: &remote}}}
		plain := ComposeMachines(remote, &m).Frame
		m.DropMachine, m.DropIndex = "remote", &drop
		f := ComposeMachines(remote, &m).Frame
		found := false
		for _, hit := range m.Hits {
			if hit.Machine != "remote" || hit.Workspace == 0 || hit.Row.Kind != RowWorkspace || hit.Row.Ws != drop {
				continue
			}
			found = true
			if f.Cell(hit.Rect.X-1, hit.Rect.Y-1).Content != "│" {
				t.Fatal("insertion line erased the guide")
			}
			for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
				c := f.Cell(x, hit.Rect.Y-1)
				switch gap {
				case 0:
					if c.Content != plain.Cell(x, hit.Rect.Y-1).Content || c.Style.UnderlineColor != f.Palette.Accent {
						t.Fatal("insertion underline lost or obscured preceding card", x, hit, c)
					}
				case 1:
					if c.Content != "─" || c.Style.Fg != f.Palette.Accent {
						t.Fatal("insertion line is not on preceding card gap", x, hit, c)
					}
				}
				if *f.Cell(x, hit.Rect.Y) != *plain.Cell(x, hit.Rect.Y) {
					t.Fatal("insertion indicator obscured destination card", x, hit)
				}
			}
		}
		if !found {
			t.Fatal("target workspace missing")
		}
	}
}

func TestMachineInputStallAppearsBelowHeadingAndOnActivePane(t *testing.T) {
	in := Input{State: testState(160, 45)}
	const reason = "remote ikesu is not reading input (3 queued)"
	sidebar := MachineSidebar{
		Active: "remote", PaneStatus: []string{reason}, PaneStatusInline: true,
		Groups: []MachineGroup{
			{ID: "local", Label: "Local", Status: "online", Input: &in},
			{ID: "remote", Label: "Mini", Status: "online", Input: &in, Reason: reason, InputStalled: true},
		},
	}
	out := ComposeMachines(in, &sidebar)
	var headingText strings.Builder
	for _, hit := range sidebar.Hits {
		if !hit.Right && hit.Machine == "remote" && hit.Header {
			for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
				headingText.WriteString(out.Frame.Cell(x, hit.Rect.Y).Content)
			}
		}
	}
	if !strings.Contains(headingText.String(), reason) {
		t.Fatalf("sidebar reason missing: %q", headingText.String())
	}
	pane := in.State.PanesArea()
	y := pane.Y + pane.H - 1
	var status strings.Builder
	for x := pane.X; x < pane.X+pane.W; x++ {
		status.WriteString(out.Frame.Cell(x, y).Content)
	}
	if !strings.Contains(status.String(), reason) {
		t.Fatalf("active pane reason missing: %q", status.String())
	}
	sidebar.PaneStatus = nil
	plain := ComposeMachines(in, &sidebar)
	for row := pane.Y; row < y; row++ {
		for x := pane.X; x < pane.X+pane.W; x++ {
			if !reflect.DeepEqual(out.Frame.Cell(x, row), plain.Frame.Cell(x, row)) {
				t.Fatalf("stall status overwrote pane content at %d,%d", x, row)
			}
		}
	}
}

func TestMachineRulesSidebarScrollRetainsHeadingsAndFullCardWidth(t *testing.T) {
	for _, style := range []string{"", "rules"} {
		t.Run("style="+style, func(t *testing.T) {
			local, remote, second := Input{ServerUI: true, State: testState(160, 23)}, Input{ServerUI: true, State: testState(160, 23)}, Input{ServerUI: true, State: testState(160, 23)}
			local.SidebarConfig.UI.MachineSidebarStyle = style
			for i := 0; i < 5; i++ {
				remote.State.Apply(model.CmdNewWorkspace{Cwd: t.TempDir(), NoFocus: true})
			}
			m := MachineSidebar{Active: "local", Groups: []MachineGroup{{ID: "local", Input: &local}, {ID: "remote", Label: "Mini test", Input: &remote}, {ID: "second", Label: "Second mini", Input: &second}}}
			for _, scenario := range []struct{ offset, remoteHeader, firstCard, secondHeader int }{{0, 8, 0, -1}, {3, 5, 0, -1}, {12, 5, 3, 17}} {
				m.Scroll = scenario.offset
				out := ComposeMachines(local, &m)
				if out.Frame.Cell(0, 2).Content != "▾" {
					t.Fatal("Local section heading scrolled out")
				}
				found := false
				for _, hit := range m.Hits {
					area := SidebarViewForInput(local).Workspace.Rect
					if hit.Rect.X != area.X || hit.Rect.Y >= area.Y+area.H {
						continue
					}
					if !hit.New && hit.Rect.W != 25 {
						t.Fatal("scrollbar narrowed machine hit area", hit)
					}
					if hit.Header && hit.Machine == "remote" && hit.Rect.Y != scenario.remoteHeader {
						t.Fatal("machine heading moved with cards", hit, scenario)
					}
					if hit.Workspace != 0 && hit.Row.Kind == RowWorkspace && hit.Machine == "remote" && !found {
						if hit.Row.Ws != scenario.firstCard {
							t.Fatal("wrong first visible card", hit, scenario)
						}
						found = true
					}
					if hit.Header && hit.Machine == "second" && hit.Rect.Y != scenario.secondHeader {
						t.Fatal("next group clipped or misplaced", hit, scenario)
					}
				}
				if !found {
					t.Fatal("remote cards disappeared")
				}
				if scenario.secondHeader >= 0 {
					if out.Frame.Cell(0, scenario.secondHeader).Content != "▾" {
						t.Fatal("second machine heading missing")
					}
				}
			}
		})
	}
}
