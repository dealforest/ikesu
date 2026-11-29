package client

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/machine"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/tui"
)

func TestMachineDisplayOrderAndDrag(t *testing.T) {
	root := t.TempDir()
	t.Setenv("IKESU_STATE_DIR", root)
	configPath := filepath.Join(root, "config.toml")
	requestPath := filepath.Join(root, "request.json")
	ssh := `#!/bin/sh
IFS= read -r request || exit 1
printf '%s\n' "$request" > "$IKESU_TEST_DRAG_REQUEST"
printf '%s\n' '{"id":"sidebar-move","result":{}}'
`
	if err := os.WriteFile(filepath.Join(root, "ssh"), []byte(ssh), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(configPath, []byte("[remote]\nmanage_ssh_config = false\n"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", root+string(os.PathListSeparator)+os.Getenv("PATH"))
	t.Setenv("IKESU_TEST_DRAG_REQUEST", requestPath)
	t.Setenv(config.EnvVar, configPath)
	out, err := os.CreateTemp(root, "viewer")
	if err != nil {
		t.Fatal(err)
	}
	defer out.Close()
	m := cycleFixture(t)
	var cfg config.Config
	cfg.UI.MachineSidebarStyle = "bands"
	m.settings = &localSettings{config: &cfg}
	m.session, m.out = "display-order", out
	m.events = make(chan endpointEvent, 4)
	m.size = tui.Winsize{Cols: 160, Rows: 70}
	mini := m.endpoints["mini"]
	local := m.endpoints["local"]
	mini.snapshot.State.Workspaces[0].Section = model.SectionFavorite
	mini.snapshot.State.Apply(model.CmdNewWorkspace{NoFocus: true})
	mini.snapshot.State.Active = 1
	local.profile.Label = "Local"
	local.snapshot.State.Cols, local.snapshot.State.Rows = m.size.Cols, m.size.Rows
	mini.snapshot.State.Cols, mini.snapshot.State.Rows = m.size.Cols, m.size.Rows
	local.snapshot.State.SidebarSize, mini.snapshot.State.SidebarSize = 30, 30
	var profiles []machine.Profile
	savedOrder := []string{"local"}
	for _, entry := range []struct {
		id, status string
		connected  bool
	}{
		{"cut-z", "disconnected", false},
		{"trying", "connecting", false},
		{"approval", "awaiting approval", true}, // A separate SSH action can await approval during a viewer session.
		{"ready-z", "online", true},
		{"retry", "reconnecting", false},
		{"cut-a", "disconnected", false},
		{"mini", "online", true},
		{"attention", "needs attention", false},
		{"stale", "online", false},
	} {
		profile := machine.Profile{ID: entry.id, Label: entry.id, Target: entry.id, Session: "default", Enabled: entry.status != "disconnected"}
		e := m.endpoints[entry.id]
		if e == nil {
			e = &managedEndpoint{}
			if entry.connected {
				e.connection = &endpointConnection{writer: mini.connection.writer}
				e.snapshot = local.snapshot
			}
			m.endpoints[entry.id] = e
		}
		e.profile, e.status = profile, entry.status
		profiles = append(profiles, profile)
		savedOrder = append(savedOrder, entry.id)
	}
	if err := os.MkdirAll(filepath.Dir(m.catalogPath()), 0700); err != nil {
		t.Fatal(err)
	}
	saved, err := json.Marshal(profiles)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(m.catalogPath(), saved, 0600); err != nil {
		t.Fatal(err)
	}
	if err := m.syncMachineCatalog(); err != nil {
		t.Fatal(err)
	}
	assertOrder := func(want, wantCycle []string) {
		t.Helper()
		screen := emulatedScreen(t, m, out.Name())
		var left, right, cycle []string
		for _, hit := range m.sidebar.Hits {
			if !hit.Header {
				continue
			}
			var row strings.Builder
			for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
				row.WriteString(screen.CellAt(x, hit.Rect.Y).Content)
			}
			e := m.endpoints[hit.Machine]
			var prefix string
			switch {
			case hit.Machine == "local":
				prefix = "▾     "
			case e.status == "disconnected":
				prefix = "▸  ○  "
			case e.status == "connecting" || e.status == "reconnecting" || e.status == "online":
				prefix = "▾  ●  "
			default:
				prefix = "▾  !  "
			}
			if !strings.HasPrefix(row.String(), prefix+e.profile.Label) {
				t.Fatalf("header hit for %s points to %q", hit.Machine, row.String())
			}
			if hit.Right {
				right = append(right, hit.Machine)
			} else {
				left = append(left, hit.Machine)
			}
		}
		for _, target := range m.workspaceCycleTargets() {
			if len(cycle) == 0 || cycle[len(cycle)-1] != target.machine {
				cycle = append(cycle, target.machine)
			}
		}
		if !slices.Equal(left, want) || !slices.Equal(right, want) || !slices.Equal(cycle, wantCycle) {
			t.Fatalf("left %v, right %v, keys %v; want %v, %v, %v", left, right, cycle, want, want, wantCycle)
		}
	}
	assertOrder([]string{"local", "ready-z", "mini", "trying", "approval", "retry", "attention", "stale", "cut-z", "cut-a"}, []string{"local", "ready-z", "mini", "approval"})
	m.active = "mini"
	workspaceHit := func(index int) render.MachineHit {
		t.Helper()
		for _, hit := range m.sidebar.Hits {
			if !hit.Right && hit.Machine == "mini" && hit.Workspace != 0 && hit.Row.Kind == render.RowWorkspace && hit.Row.Ws == index {
				return hit
			}
		}
		t.Fatalf("mini workspace %d is missing", index)
		return render.MachineHit{}
	}
	mouse := func(hit render.MachineHit, code int, suffix string) {
		t.Helper()
		raw := fmt.Sprintf("\x1b[<%d;%d;%d%s", code, hit.Rect.X+3, hit.Rect.Y+1, suffix)
		if err := m.input(mouseEvent(t, raw)); err != nil {
			t.Fatal(err)
		}
	}
	var rightHeader render.MachineHit
	for _, hit := range m.sidebar.Hits {
		if hit.Right && hit.Fold && hit.Machine == "mini" {
			rightHeader = hit
			break
		}
	}
	if rightHeader.Machine == "" {
		t.Fatal("right mini heading is missing")
	}
	mouse(rightHeader, 0, "M")
	mouse(rightHeader, 0, "m")
	if !m.sidebar.RightCollapsed["mini"] || m.sidebar.RightCollapsed["local"] || m.sidebar.Collapsed["mini"] {
		t.Fatal("right band click did not fold only the mini right list")
	}
	mouse(rightHeader, 0, "M")
	mouse(rightHeader, 0, "m")
	if m.sidebar.RightCollapsed["mini"] {
		t.Fatal("second right band click did not expand the mini right list")
	}
	source := workspaceHit(1)
	if source.Rect.X != 1 {
		t.Fatalf("workspace drag source is not on the indented card: %+v", source)
	}
	var machineBand render.MachineHit
	for _, hit := range m.sidebar.Hits {
		if !hit.Right && hit.Header && hit.Machine == "mini" {
			machineBand = hit
			break
		}
	}
	if machineBand.Machine == "" {
		t.Fatal("left mini heading is missing")
	}
	beforeClicks := len(mini.connection.queue)
	for _, spacer := range []struct {
		below   render.MachineHit
		offsets []int
	}{{source, []int{2}}, {machineBand, []int{1, 2}}, {rightHeader, []int{1, 2}}} {
		for _, offset := range spacer.offsets {
			gap := spacer.below
			gap.Rect.Y -= offset
			for _, button := range []int{0, 2} {
				mouse(gap, button, "M")
				if !m.suppressRelease || m.drag != nil || m.pending != nil || len(mini.connection.queue) != beforeClicks {
					t.Fatalf("click on spacer at y=%d reached a target: drag=%+v pending=%+v", gap.Rect.Y, m.drag, m.pending)
				}
				mouse(gap, button, "m")
			}
		}
	}
	for _, suffix := range []string{"M", "m"} {
		if err := m.input(mouseEvent(t, fmt.Sprintf("\x1b[<0;1;%d%s", source.Rect.Y+1, suffix))); err != nil {
			t.Fatal(err)
		}
	}
	if m.drag != nil || m.pending != nil {
		t.Fatalf("guide click selected a card: drag=%+v pending=%+v", m.drag, m.pending)
	}
	mouse(source, 0, "M")
	if m.drag == nil || m.drag.workspace != source.Workspace {
		t.Fatalf("press on %+v did not select the drag source: %+v", source, m.drag)
	}
	firstFavorite := workspaceHit(0)
	mouse(firstFavorite, 32, "M")
	if m.drag == nil || !m.drag.started || m.drag.drop != 0 || m.drag.targetSection != model.SectionFavorite {
		t.Fatalf("drag did not target the first card in favorites: %+v", m.drag)
	}
	screen := emulatedScreen(t, m, out.Name())
	x, y := firstFavorite.Rect.X, firstFavorite.Rect.Y-1
	fold := screen.CellAt(x+1, y)
	if fold.Content != "▾" || fold.Style.Underline != uv.UnderlineSingle || screen.CellAt(x-1, y).Content != "│" {
		t.Fatal("insertion line did not underline the group heading above the first card")
	}
	mouse(workspaceHit(2), 32, "M")
	if m.drag == nil || !m.drag.started || m.drag.drop != 3 {
		t.Fatalf("drag did not target the next workspace: %+v", m.drag)
	}
	m.event(endpointEvent{id: "ready-z", err: errors.New("connection lost")})
	assertOrder([]string{"local", "mini", "trying", "approval", "ready-z", "retry", "attention", "stale", "cut-z", "cut-a"}, []string{"local", "mini", "approval"})
	drop := workspaceHit(2)
	if drop.Rect.Y >= source.Rect.Y {
		t.Fatal("target should have moved above the original drag start")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	mini.ctx = ctx
	mouse(drop, 0, "m")
	m.workers.Wait()
	data, err := os.ReadFile(requestPath)
	if err != nil {
		t.Fatal(err)
	}
	var request api.Request
	var move struct {
		Workspace string `json:"workspace_id"`
		Index     int    `json:"insert_index"`
	}
	if err := json.Unmarshal(data, &request); err != nil {
		t.Fatal(err)
	}
	if err := request.DecodeParams(&move); err != nil {
		t.Fatal(err)
	}
	if request.Method != "workspace.move" || move.Workspace != api.FormatWorkspaceID(source.Workspace) || move.Index != 2 {
		t.Fatalf("unexpected workspace move: %s", data)
	}
	for _, hit := range m.sidebar.Hits {
		if !hit.Right && hit.Header && hit.Machine == "mini" {
			mouse(hit, 0, "M")
			mouse(hit, 0, "m")
			break
		}
	}
	if !m.sidebar.Collapsed["mini"] {
		t.Fatal("click on the moved header did not fold mini")
	}
	for _, hit := range m.sidebar.Hits {
		if !hit.Right && hit.Machine == "mini" && hit.Workspace != 0 {
			t.Fatalf("folded workspace kept a hit: %+v", hit)
		}
	}
	m.forms = tui.NewMachineForms(ctx, m.catalogPath(), func(fn func()) { fn() })
	found := false
	for _, hit := range m.sidebar.Hits {
		if !hit.Right && hit.Header && hit.Machine == "cut-z" {
			found = true
			mouse(hit, 2, "M")
			view := *mini.snapshot
			m.forms.Overlay(&view)
			if view.Menu == nil || view.Menu.Sel != 0 || view.Menu.Items[0].Label != "connect" {
				t.Fatalf("right-click on the disconnected band opened the wrong menu: %+v", view.Menu)
			}
			break
		}
	}
	if !found {
		t.Fatal("disconnected machine band missing after the reorder")
	}
	if got, err := os.ReadFile(m.catalogPath()); err != nil || !bytes.Equal(got, saved) || !slices.Equal(m.order, savedOrder) {
		t.Fatalf("saved machine order changed: %v, %s, %v", m.order, got, err)
	}
}
