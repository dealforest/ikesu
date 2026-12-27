package client

import (
	"fmt"
	"os"
	"testing"

	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/machine"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/tui"
)

func hasRowInEndpointViewport(in render.Input, target render.SidebarRow) bool {
	for _, pos := range render.SidebarViewForInput(in).Rows {
		if !pos.Right && pos.Row == target {
			return true
		}
	}
	return false
}

func newScrolledSidebarClient(t *testing.T) (*machineClient, *endpointConnection, *endpointConnection, *model.AppState, *model.AppState) {
	t.Helper()
	out, err := os.CreateTemp(t.TempDir(), "viewer")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = out.Close() })

	makeState := func(prefix string) *model.AppState {
		st := model.New(t.TempDir(), 120, 24)
		st.Workspaces[0].Section = model.SectionPersonal
		for i := 1; i <= 15; i++ {
			st.Apply(model.CmdNewWorkspace{Name: fmt.Sprintf("%s-%d", prefix, i), Section: model.SectionPersonal})
		}
		st.Apply(model.CmdSelectWorkspace{Index: 0})
		return st
	}

	localState := makeState("local")
	remoteState := makeState("remote")
	peer := endpoint.Current()
	localConn := &endpointConnection{writer: &writer{available: peer.Generation, methods: peer.Methods}, wake: make(chan struct{}, 16)}
	remoteConn := &endpointConnection{writer: &writer{available: peer.Generation, methods: peer.Methods}, wake: make(chan struct{}, 16)}

	localSnap := &render.Input{State: localState, ServerUI: true, Panes: map[int]*render.PaneSnap{}}
	remoteSnap := &render.Input{State: remoteState, ServerUI: true, Panes: map[int]*render.PaneSnap{}}

	m := &machineClient{
		active:   "local",
		order:    []string{"local", "remote"},
		out:      out,
		settings: &localSettings{},
		size:     tui.Winsize{Cols: 120, Rows: 24},
		endpoints: map[string]*managedEndpoint{
			"local":  {profile: machine.Profile{ID: "local", Label: "Local", Enabled: true}, snapshot: localSnap, connection: localConn},
			"remote": {profile: machine.Profile{ID: "remote", Label: "Remote", Enabled: true}, snapshot: remoteSnap, connection: remoteConn},
		},
	}
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}
	return m, localConn, remoteConn, localState, remoteState
}

func clearQueue(conn *endpointConnection) {
	conn.queueMu.Lock()
	conn.queue = conn.queue[:0]
	conn.queueMu.Unlock()
}

func snapshotQueue(conn *endpointConnection) []msg {
	conn.queueMu.Lock()
	defer conn.queueMu.Unlock()
	return append([]msg(nil), conn.queue...)
}

func TestMachineSidebarRightClickOutsideEndpointViewportOpensWorkspaceMenu(t *testing.T) {
	m, localConn, _, localState, _ := newScrolledSidebarClient(t)

	// Scroll the composed sidebar so a local workspace outside the endpoint's
	// own SidebarScroll=0 viewport becomes visible in client Hits.
	var target *render.MachineHit
	for scroll := 0; scroll <= m.sidebar.MaxScroll && target == nil; scroll++ {
		m.sidebar.Scroll = scroll
		if err := m.paint(); err != nil {
			t.Fatal(err)
		}
		for i := range m.sidebar.Hits {
			h := &m.sidebar.Hits[i]
			if !h.Right && h.Machine == "local" && h.Workspace != 0 && h.Row.Kind == render.RowWorkspace &&
				!hasRowInEndpointViewport(*m.endpoints["local"].snapshot, h.Row) {
				cp := *h
				target = &cp
				break
			}
		}
	}
	if target == nil {
		t.Fatal("could not find a visible local workspace row outside endpoint viewport")
	}

	clearQueue(localConn)
	ev := mouseEvent(t, fmt.Sprintf("\x1b[<2;%d;%dM", target.Rect.X+2, target.Rect.Y+1))
	if err := m.input(ev); err != nil {
		t.Fatalf("right-click on scrolled local space failed: %v", err)
	}
	wantWS := localState.Workspaces[target.Row.Ws]
	msgs := snapshotQueue(localConn)
	if len(msgs) != 1 || msgs[0].Type != "workspace_menu" || msgs[0].Workspace != wantWS.ID || msgs[0].WorkspaceGeneration != wantWS.Generation || msgs[0].MenuX != target.Rect.X+1 || msgs[0].MenuY != target.Rect.Y {
		t.Fatalf("got queued=%+v, want workspace_menu for ws=%d gen=%q at (%d,%d)", msgs, wantWS.ID, wantWS.Generation, target.Rect.X+1, target.Rect.Y)
	}
	if !m.suppressRelease {
		t.Fatal("expected suppressRelease after opening workspace menu via RPC")
	}
}

func TestMachineSidebarLeftClickActiveSpaceOutsideEndpointViewportOpensWorkspaceMenu(t *testing.T) {
	m, localConn, _, localState, _ := newScrolledSidebarClient(t)

	// Select the last local workspace while endpoint snapshot still has SidebarScroll=0.
	lastIdx := len(localState.Workspaces) - 1
	localState.Apply(model.CmdSelectWorkspace{Index: lastIdx})
	wantWS := localState.Workspaces[lastIdx]
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}

	var target *render.MachineHit
	for scroll := 0; scroll <= m.sidebar.MaxScroll && target == nil; scroll++ {
		m.sidebar.Scroll = scroll
		if err := m.paint(); err != nil {
			t.Fatal(err)
		}
		for i := range m.sidebar.Hits {
			h := &m.sidebar.Hits[i]
			if !h.Right && h.Machine == "local" && h.Workspace == wantWS.ID &&
				!hasRowInEndpointViewport(*m.endpoints["local"].snapshot, h.Row) {
				cp := *h
				target = &cp
				break
			}
		}
	}
	if target == nil {
		t.Fatal("could not find active workspace row outside endpoint viewport")
	}

	clearQueue(localConn)
	press := mouseEvent(t, fmt.Sprintf("\x1b[<0;%d;%dM", target.Rect.X+2, target.Rect.Y+1))
	release := mouseEvent(t, fmt.Sprintf("\x1b[<0;%d;%dm", target.Rect.X+2, target.Rect.Y+1))
	if err := m.input(press); err != nil {
		t.Fatalf("left-press on active space failed: %v", err)
	}
	if err := m.input(release); err != nil {
		t.Fatalf("left-release on active space outside endpoint viewport failed: %v", err)
	}
	msgs := snapshotQueue(localConn)
	if len(msgs) != 1 || msgs[0].Type != "workspace_menu" || msgs[0].Workspace != wantWS.ID || msgs[0].WorkspaceGeneration != wantWS.Generation || msgs[0].MenuX != target.Rect.X+1 || msgs[0].MenuY != target.Rect.Y {
		t.Fatalf("got queued=%+v, want workspace_menu for ws=%d gen=%q at (%d,%d)", msgs, wantWS.ID, wantWS.Generation, target.Rect.X+1, target.Rect.Y)
	}
}

func TestMachineSidebarRemoteRightClickOutsideEndpointViewportOpensWorkspaceMenu(t *testing.T) {
	m, _, remoteConn, _, remoteState := newScrolledSidebarClient(t)

	// Scroll to the bottom so a remote workspace outside remote's SidebarScroll=0 viewport is visible.
	var target *render.MachineHit
	for scroll := m.sidebar.MaxScroll; scroll >= 0 && target == nil; scroll-- {
		m.sidebar.Scroll = scroll
		if err := m.paint(); err != nil {
			t.Fatal(err)
		}
		for i := range m.sidebar.Hits {
			h := &m.sidebar.Hits[i]
			if !h.Right && h.Machine == "remote" && h.Workspace != 0 && h.Row.Kind == render.RowGit &&
				!hasRowInEndpointViewport(*m.endpoints["remote"].snapshot, h.Row) {
				cp := *h
				target = &cp
				break
			}
		}
	}
	if target == nil {
		t.Fatal("could not find remote RowGit outside endpoint viewport")
	}

	clearQueue(remoteConn)
	ev := mouseEvent(t, fmt.Sprintf("\x1b[<2;%d;%dM", target.Rect.X+2, target.Rect.Y+1))
	if err := m.input(ev); err != nil {
		t.Fatalf("remote right-click failed: %v", err)
	}
	if m.pending == nil || m.pending.id != "remote" || m.pending.workspace != target.Workspace {
		t.Fatalf("unexpected pending switch: %+v", m.pending)
	}

	// Release the right button before the remote switch completes; finishSwitch
	// must not re-arm suppressRelease for a release that already occurred.
	if err := m.input(mouseEvent(t, fmt.Sprintf("\x1b[<2;%d;%dm", target.Rect.X+2, target.Rect.Y+1))); err != nil {
		t.Fatalf("remote right-release failed: %v", err)
	}
	if m.suppressRelease {
		t.Fatal("expected release to clear suppressRelease")
	}

	// Simulate remote finishing workspace_select (with its SidebarScroll still leaving RowGit outside viewport).
	remoteState.Apply(model.CmdSelectWorkspace{Index: target.Row.Ws})
	m.endpoints["remote"].processedInput = m.pending.inputSequence
	clearQueue(remoteConn)
	m.notice = ""
	m.finishSwitch()

	if m.suppressRelease {
		t.Fatal("finishSwitch re-armed suppressRelease after the button was already released")
	}
	if m.notice != "" {
		t.Fatalf("finishSwitch produced error notice: %q", m.notice)
	}
	wantWS := remoteState.Workspaces[target.Row.Ws]
	msgs := snapshotQueue(remoteConn)
	found := false
	for _, queued := range msgs {
		if queued.Type == "workspace_menu" && queued.Workspace == wantWS.ID && queued.WorkspaceGeneration == wantWS.Generation && queued.MenuX == target.Rect.X+1 && queued.MenuY == target.Rect.Y {
			found = true
			break
		}
	}
	if !found {
		t.Fatalf("finishSwitch did not enqueue workspace_menu: %+v", msgs)
	}
}

func TestMachineSidebarNonWorkspaceRowsAndRightClicksDoNotError(t *testing.T) {
	m, localConn, _, localState, _ := newScrolledSidebarClient(t)
	hq := localState.Workspaces[0]
	m.oyagoi = &oyagoiSelection{Machine: "local", Workspace: hq.ID, Generation: hq.Generation}
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}

	// Right-clicking HQ heading, section heading, or clicking a left-sidebar RowRule
	// must not fall through to sidebarBytes and error with "outside endpoint viewport".
	checked := map[string]bool{}
	for scroll := 0; scroll <= m.sidebar.MaxScroll; scroll++ {
		m.sidebar.Scroll = scroll
		if err := m.paint(); err != nil {
			t.Fatal(err)
		}
		for _, h := range m.sidebar.Hits {
			if h.Right {
				continue
			}
			var label string
			var button int
			switch {
			case h.OyagoiHeading && !checked["oyagoi_heading_right"]:
				label, button = "oyagoi_heading_right", 2
			case h.Row.Kind == render.RowSection && !hasRowInEndpointViewport(*m.endpoints[h.Machine].snapshot, h.Row) && !checked["section_right"]:
				label, button = "section_right", 2
			case h.Row.Kind == render.RowRule && !checked["rule_click"]:
				label, button = "rule_click", 0
			case h.New && h.Machine == "local" && !checked["local_new_right"]:
				label, button = "local_new_right", 2
			default:
				continue
			}
			clearQueue(localConn)
			ev := mouseEvent(t, fmt.Sprintf("\x1b[<%d;%d;%dM", button, h.Rect.X+1, h.Rect.Y+1))
			if err := m.input(ev); err != nil {
				t.Fatalf("%s returned error: %v", label, err)
			}
			if msgs := snapshotQueue(localConn); len(msgs) != 0 {
				t.Fatalf("%s unexpectedly sent messages: %+v", label, msgs)
			}
			checked[label] = true
		}
	}
	for _, want := range []string{"oyagoi_heading_right", "rule_click"} {
		if !checked[want] {
			t.Fatalf("did not exercise %s", want)
		}
	}

	// A release on a left-sidebar RowRule from a gesture that started elsewhere
	// must not error and must be forwarded to the active endpoint.
	for _, h := range m.sidebar.Hits {
		if !h.Right && h.Row.Kind == render.RowRule {
			m.suppressRelease = false
			clearQueue(localConn)
			rel := mouseEvent(t, fmt.Sprintf("\x1b[<0;%d;%dm", h.Rect.X+1, h.Rect.Y+1))
			if err := m.input(rel); err != nil {
				t.Fatalf("release on RowRule returned error: %v", err)
			}
			msgs := snapshotQueue(localConn)
			if len(msgs) != 1 || msgs[0].Type != "input" {
				t.Fatalf("expected release on RowRule to forward input, got %+v", msgs)
			}
			break
		}
	}
}

func TestMachineSidebarScrolledRealServerOpensAndActivatesWorkspaceMenu(t *testing.T) {
	h := newRightMachineHarness(t)
	m := h.m
	h.modes(0, 0, 120, 14)
	local := m.endpoints["local"]
	for i := 0; i < 4; i++ {
		h.api("local", "workspace.create", map[string]any{"label": fmt.Sprintf("scrolled-%02d", i)})
	}
	h.until("created local spaces", func() bool { return len(local.snapshot.State.Workspaces) >= 6 })
	h.paintNow()

	// Find a local workspace visible in the scrolled composed sidebar that is
	// outside the endpoint's own sidebar viewport.
	var target *render.MachineHit
	for scroll := 0; scroll <= m.sidebar.MaxScroll && target == nil; scroll++ {
		m.sidebar.Scroll = scroll
		h.paintNow()
		for i := range m.sidebar.Hits {
			hit := &m.sidebar.Hits[i]
			if !hit.Right && hit.Machine == "local" && hit.Workspace != 0 && hit.Row.Kind == render.RowWorkspace &&
				!hasRowInEndpointViewport(*local.snapshot, hit.Row) {
				cp := *hit
				target = &cp
				break
			}
		}
	}
	if target == nil {
		t.Fatal("could not find scrolled local workspace outside endpoint viewport")
	}
	wantName := render.WorkspaceDisplayName(local.snapshot.State.Workspaces[target.Row.Ws], local.snapshot.Panes)

	// Right-click press + release must open the workspace menu without error.
	if err := m.input(mouseEvent(t, fmt.Sprintf("\x1b[<2;%d;%dM", target.Rect.X+2, target.Rect.Y+1))); err != nil {
		t.Fatalf("right-click press failed: %v", err)
	}
	if err := m.input(mouseEvent(t, fmt.Sprintf("\x1b[<2;%d;%dm", target.Rect.X+2, target.Rect.Y+1))); err != nil {
		t.Fatalf("right-click release failed: %v", err)
	}
	h.until("workspace menu opened on real server", func() bool { return local.snapshot.Menu != nil })

	// First mouse click (press + release) on "Rename" must activate immediately.
	menuRect := render.MenuRect(local.snapshot.Menu, local.snapshot.State.Cols, local.snapshot.State.Rows)
	renameRow := -1
	for i, item := range local.snapshot.Menu.Items {
		if item.Label == "Rename" {
			renameRow = i
			break
		}
	}
	if renameRow < 0 {
		t.Fatal("workspace menu missing Rename item")
	}
	scroll := render.MenuScroll(local.snapshot.Menu, local.snapshot.State.Rows)
	clickX := menuRect.X + 2
	clickY := menuRect.Y + 1 + renameRow - scroll
	if err := m.input(mouseEvent(t, fmt.Sprintf("\x1b[<0;%d;%dM", clickX+1, clickY+1))); err != nil {
		t.Fatalf("menu item press failed: %v", err)
	}
	if err := m.input(mouseEvent(t, fmt.Sprintf("\x1b[<0;%d;%dm", clickX+1, clickY+1))); err != nil {
		t.Fatalf("menu item release failed: %v", err)
	}
	h.until("Rename dialog opened for target workspace", func() bool {
		return local.snapshot.Dialog != nil && local.snapshot.Dialog.Title == "Rename workspace" && local.snapshot.Dialog.Input == wantName
	})
}
