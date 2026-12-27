package client

import (
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
)

// A cross-machine press selects its viewer first. Drop requests wait for that
// selection's snapshot, so a delayed switch cannot reorder a hidden viewer.
type machineDrag struct {
	id                string
	workspace, source int
	pressHit          render.MachineHit
	pressEvent        input.Event
	selected          bool
	x, y              int
	drop              int
	section           model.Section
	targetSection     model.Section
	started, released bool
	divider           bool
}

func (m *machineClient) dragInput(event input.Event) error {
	d := m.drag
	if d.divider {
		if event.Kind == input.KindMouseRelease {
			m.drag = nil
		}
		return m.sendInput(d.id, eventBytes(event))
	}
	if d.released {
		return nil // The release position is final even if the viewer switch is still pending.
	}
	if event.Kind == input.KindMouseRelease {
		m.suppressRelease = false
		if !d.started {
			m.drag = nil
			if d.selected && event.Mouse.Y == d.y && contains(d.pressHit.Rect.X, d.pressHit.Rect.Y, d.pressHit.Rect.W, d.pressHit.Rect.H, event.Mouse.X, event.Mouse.Y) {
				if handled, err := m.openWorkspaceMenu(d.pressHit, event); handled || err != nil {
					return err
				}
				press, err := m.sidebarBytes(d.pressHit, d.pressEvent)
				if err != nil {
					return err
				}
				release, err := m.sidebarBytes(d.pressHit, event)
				if err != nil {
					return err
				}
				return m.sendInput(d.id, append(press, release...))
			}
			return nil
		}
		d.released = true
		// A release commits only a target at this position, never the hover preview.
		d.drop, d.targetSection = -1, ""
	} else if !d.started && (event.Mouse.X != d.x || event.Mouse.Y != d.y) {
		d.started = true
	}
	if !d.started {
		return nil
	}
	d.drop, d.targetSection = -1, ""
	var matched *render.MachineHit
	onOtherMachine := false
	for i := range m.sidebar.Hits {
		hit := &m.sidebar.Hits[i]
		if hit.Right || hit.Check || !contains(hit.Rect.X, hit.Rect.Y, hit.Rect.W, hit.Rect.H, event.Mouse.X, event.Mouse.Y) {
			continue
		}
		if hit.Machine != d.id {
			onOtherMachine = true
			continue
		}
		if hit.Header || hit.Resources || hit.IsHeaderButton() {
			continue
		}
		matched = hit
		break
	}
	needsSnap := matched == nil || matched.Rule || matched.Row.Kind == render.RowRule || (matched.Row.Kind == render.RowBlank && matched.Row.Section == "")
	if needsSnap && !onOtherMachine {
		if snapped := m.snapSidebarDropHit(d.id, event.Mouse.X, event.Mouse.Y); snapped != nil {
			matched = snapped
		}
	}
	if matched != nil && !matched.Rule && matched.Row.Kind != render.RowRule {
		state := m.endpoints[d.id].snapshot.State
		switch matched.Row.Kind {
		case render.RowSection:
			if matched.Row.Section != d.section {
				d.targetSection = matched.Row.Section
			} else if first := firstWorkspaceInSection(state, matched.Row.Section); first >= 0 {
				d.drop = first
			}
		case render.RowBlank:
			if matched.Row.Section != "" {
				if matched.Row.Section != d.section {
					d.targetSection = matched.Row.Section
				} else if last := lastWorkspaceInSection(state, matched.Row.Section); last >= 0 {
					d.drop = last + 1
				}
			}
		case render.RowWorkspace, render.RowGit, render.RowCardBlank:
			d.drop = matched.Row.Ws
			if section := state.Workspaces[matched.Row.Ws].SidebarSection(); section != d.section {
				d.targetSection = section
			} else if !matched.Oyagoi && matched.Row.Ws > d.source {
				// HQ is always drawn above the machine sections.
				d.drop++
			}
		case render.RowAgent, render.RowSep, render.RowTitle, render.RowRule, render.RowJob,
			render.RowMobileSpaces, render.RowMobileNewWorkspace, render.RowMobileTabs,
			render.RowMobileNewTab, render.RowMobileTab, render.RowMobileMenu, render.RowMobileMenuItem,
			render.RowMobileOyagoi, render.RowMobileForeignOyagoi:
		}
	}
	if !d.released {
		return m.paint()
	}
	if d.released {
		if d.workspace == 0 || (d.drop < 0 && d.targetSection == "") {
			m.drag = nil
		} else if err := m.flushDrag(); err != nil {
			return err
		}
		return m.paint()
	}
	return nil
}

func firstWorkspaceInSection(s *model.AppState, sec model.Section) int {
	if s == nil {
		return -1
	}
	for i, w := range s.Workspaces {
		if w.SidebarSection() == sec {
			return i
		}
	}
	return -1
}

func lastWorkspaceInSection(s *model.AppState, sec model.Section) int {
	if s == nil {
		return -1
	}
	last := -1
	for i, w := range s.Workspaces {
		if w.SidebarSection() == sec {
			last = i
		}
	}
	return last
}

func (m *machineClient) snapSidebarDropHit(machineID string, x, y int) *render.MachineHit {
	var best *render.MachineHit
	bestDist := 1 << 30
	inSidebarX := false
	minY, maxY := 1<<30, -1
	for i := range m.sidebar.Hits {
		h := &m.sidebar.Hits[i]
		if h.Machine != machineID || h.Right || h.Header || h.Resources || h.IsHeaderButton() {
			continue
		}
		if x >= h.Rect.X && x < h.Rect.X+h.Rect.W {
			inSidebarX = true
		}
		if h.Rect.Y < minY {
			minY = h.Rect.Y
		}
		if h.Rect.Y > maxY {
			maxY = h.Rect.Y
		}
		if h.Rule || h.Row.Kind == render.RowRule || (h.Row.Kind == render.RowBlank && h.Row.Section == "") {
			continue
		}
		switch h.Row.Kind {
		case render.RowSection, render.RowBlank, render.RowWorkspace, render.RowGit, render.RowCardBlank:
		case render.RowAgent, render.RowSep, render.RowTitle, render.RowRule, render.RowJob,
			render.RowMobileSpaces, render.RowMobileNewWorkspace, render.RowMobileTabs,
			render.RowMobileNewTab, render.RowMobileTab, render.RowMobileMenu, render.RowMobileMenuItem,
			render.RowMobileOyagoi, render.RowMobileForeignOyagoi:
			fallthrough
		default:
			continue
		}
		dist := y - h.Rect.Y
		if dist < 0 {
			dist = -dist
		}
		if dist < bestDist {
			bestDist = dist
			best = h
		}
	}
	if !inSidebarX || maxY < 0 || y < minY || y > maxY+1 {
		return nil
	}
	return best
}

func (m *machineClient) flushDrag() error {
	d := m.drag
	if d == nil || m.pending != nil || m.active != d.id {
		return nil
	}
	if !d.released {
		return nil
	}
	m.drag = nil
	var requests []api.Request
	if d.targetSection != "" {
		requests = append(requests, api.Request{ID: "sidebar-section", Method: api.MethodWorkspaceSetSection, Params: api.MarshalParams(api.WorkspaceSetSectionParams{WorkspaceID: api.FormatWorkspaceID(d.workspace), Section: string(d.targetSection)})})
	}
	if d.drop >= 0 {
		index := d.drop
		if index > d.source {
			index--
		}
		requests = append(requests, api.Request{ID: "sidebar-move", Method: "workspace.move", Params: api.MarshalParams(map[string]any{"workspace_id": api.FormatWorkspaceID(d.workspace), "insert_index": index})})
	}
	if len(requests) > 0 {
		m.sidebarRequests(d.id, requests)
	}
	return nil
}
