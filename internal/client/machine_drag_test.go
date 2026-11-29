package client

import (
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"
	"slices"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/render"
)

func TestMachineDragTimeoutDiscardsDropWithoutChangingLocal(t *testing.T) {
	start := time.Unix(1, 0)
	m := &machineClient{active: "local", endpoints: map[string]*managedEndpoint{"local": {}, "remote": {}}, pending: &pendingMachine{id: "remote", deadline: start.Add(machineSwitchWait)}, drag: &machineDrag{id: "remote", started: true, released: true, workspace: 7, drop: 2}}
	m.advance(start.Add(machineSwitchWait - time.Nanosecond))
	if m.drag == nil || m.pending == nil || m.notice != "" {
		t.Fatal("drag expired before the switch deadline")
	}
	m.advance(start.Add(machineSwitchWait))
	if m.drag != nil || m.pending != nil || m.active != "local" || m.notice != "the space could not be moved: its machine is not ready" {
		t.Fatal("expired drag was retained or changed the Local view")
	}
}

func TestMachineDragReleaseWithoutValidTargetDoesNotFailClient(t *testing.T) {
	m := &machineClient{active: "local", endpoints: map[string]*managedEndpoint{"local": {}}, drag: &machineDrag{id: "remote", started: true}}
	if err := m.dragInput(input.Event{Kind: input.KindMouseRelease}); err != nil || m.drag != nil {
		t.Fatal("invalid target release failed the client or retained the gesture", err)
	}
}

func TestMachineDragReorderCancelsOnRuleAndCommitsOnWorkspace(t *testing.T) {
	h := newRightMachineHarnessPeers(t, nil, []string{"local", "remote", "second"})
	m := h.m
	t.Setenv("IKESU_STATE_DIR", filepath.Dir(h.dirs["local"]))
	local := m.endpoints["local"]
	section := string(local.snapshot.State.ActiveWorkspace().SidebarSection())
	h.api("local", api.MethodWorkspaceCreate, api.WorkspaceCreateParams{Label: new("Drop target"), Section: &section})
	h.until("drop target workspace", func() bool {
		for _, ws := range local.snapshot.State.Workspaces {
			if ws.Name == "Drop target" {
				return true
			}
		}
		return false
	})
	h.paintNow()

	target := func(match func(render.MachineHit) bool) render.MachineHit {
		t.Helper()
		for _, hit := range m.sidebar.Hits {
			if hit.Rect.W > 2 && match(hit) {
				return hit
			}
		}
		t.Fatal("missing drag hit")
		return render.MachineHit{}
	}
	workspace := func(index int) render.MachineHit {
		return target(func(hit render.MachineHit) bool {
			return !hit.Right && hit.Machine == "local" && hit.Workspace != 0 && hit.Row.Kind == render.RowWorkspace && hit.Row.Ws == index
		})
	}
	mouse := func(hit render.MachineHit, code int, action string) {
		t.Helper()
		if err := m.input(mouseEvent(t, fmt.Sprintf("\x1b[<%d;%d;%d%s", code, hit.Rect.X+3, hit.Rect.Y+1, action))); err != nil {
			t.Fatal(err)
		}
	}
	order := func() []string {
		t.Helper()
		response := h.request("local", api.MethodWorkspaceList, nil)
		var result api.WorkspaceListResult
		if err := json.Unmarshal(response.Result, &result); response.Err != nil || err != nil {
			t.Fatalf("workspace list: %+v, %v", response, err)
		}
		var ids []string
		for _, ws := range result.Workspaces {
			ids = append(ids, ws.WorkspaceID)
		}
		return ids
	}
	drag := func() {
		t.Helper()
		mouse(workspace(0), 0, "M")
		mouse(workspace(1), 32, "M")
		if m.drag == nil || !m.drag.started || m.drag.drop < 0 {
			t.Fatal("valid hover did not establish a drag preview")
		}
	}

	before := order()
	drag()
	if got := m.displayMachineOrder(); !slices.Equal(got, []string{"local", "remote", "second"}) {
		t.Fatal(got)
	}
	m.event(endpointEvent{id: "remote", err: errors.New("remote lost connection")})
	h.paintNow()
	if got := m.displayMachineOrder(); !slices.Equal(got, []string{"local", "second", "remote"}) {
		t.Fatal(got)
	}
	rule := target(func(hit render.MachineHit) bool { return hit.Right && hit.Rule && hit.Machine == "second" })
	mouse(rule, 0, "m")
	m.workers.Wait()
	if m.drag != nil || m.sidebar.DropMachine != "" || !slices.Equal(order(), before) {
		t.Fatal("release on the rule applied the previous hover or kept the preview")
	}

	drag()
	mouse(workspace(1), 0, "m")
	m.workers.Wait()
	want := slices.Clone(before)
	want[0], want[1] = want[1], want[0]
	if got := order(); !slices.Equal(got, want) {
		t.Fatalf("release on the workspace did not reorder the actual server: %v (was %v)", got, before)
	}
}
