package tui

import (
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
	"time"
)

type sidebarGesture struct {
	ws, x, y               int
	active, moved, divider bool
	right, double          bool
	gitRow                 bool
	expand                 bool
	section                model.Section
	drop                   int
}

func (a *App) sidebarRowAt(x, y int) (render.SidebarRow, bool) {
	area := a.st.SidebarArea()
	if x < area.X || x >= area.X+area.W-1 {
		return render.SidebarRow{}, false
	}
	view := a.sidebarView()
	for _, pos := range view.Rows {
		if y == pos.Y && !pos.Right {
			return pos.Row, true
		}
	}
	return render.SidebarRow{}, false
}
func (a *App) sidebarPress(m uv.Mouse) bool {
	s := a.st
	if s.SidebarArea().W > 0 && (m.X == s.SidebarArea().W-1 || m.X == s.SidebarArea().W) && m.Button == uv.MouseLeft {
		a.beginSidebarDivider(m, false, time.Now())
		return true
	}
	if s.SidebarArea().W == 0 {
		return false
	}

	if m.Button != uv.MouseLeft {
		return false
	}
	if pointIn(m.X, m.Y, render.CollapsedExpandRect(s)) {
		// The strip's top cell restores the sidebar once the press is released in place.
		a.sidebarGesture = &sidebarGesture{x: m.X, y: m.Y, expand: true, drop: -1}
		return true
	}
	if a.sidebarScrollbarPress(m) {
		return true
	}
	if a.legacySidebarControls && pointIn(m.X, m.Y, render.LegacySidebarPresetRect(s)) {
		a.sidebarPreset(s.CyclePreset())
		return true
	}
	r, ok := a.sidebarRowAt(m.X, m.Y)
	if !ok {
		return false
	}
	switch r.Kind {
	case render.RowTitle:
		_, _, w, _ := render.SidebarContent(s.SidebarArea())
		if m.X >= s.SidebarArea().X+w-len(render.WorkspaceDensityLabel(s.WorkspaceDensity)) {
			a.toggleSidebarSetting(true)
		}
		return true
	case render.RowSection:
		ix, _, w, _ := render.SidebarContent(s.SidebarArea())
		if pointIn(m.X, m.Y, render.SectionNewRect(ix, m.Y, w)) {
			a.newSectionWorkspace(r.Section)
		} else {
			a.toggleSection(r.Section)
		}
		return true
	case render.RowWorkspace:
		a.sidebarGesture = &sidebarGesture{ws: r.Ws, x: m.X, y: m.Y, active: r.Ws == s.Active, drop: -1}
		if a.snapshotSink != nil && r.Ws != s.Active {
			_ = a.exec(model.CmdSelectWorkspace{Index: r.Ws})
		}
		return true
	case render.RowGit, render.RowCardBlank:
		a.sidebarGesture = &sidebarGesture{ws: r.Ws, x: m.X, y: m.Y, active: r.Ws == s.Active, drop: -1, gitRow: r.Kind == render.RowGit}
		if a.snapshotSink != nil && r.Ws != s.Active {
			_ = a.exec(model.CmdSelectWorkspace{Index: r.Ws})
		}
		if a.serverUI && s.WorkspaceDensity == "slim" && r.Kind == render.RowGit {
			_ = a.exec(model.CmdSelectWorkspace{Index: r.Ws})
		}
		return true
	case render.RowRule, render.RowBlank:
		return true
	}
	return false
}
func (a *App) sidebarGestureMouse(ev input.Event) { a.sidebarGestureMouseAt(ev, time.Now()) }
func (a *App) sidebarGestureMouseAt(ev input.Event, now time.Time) {
	g := a.sidebarGesture
	if g == nil {
		return
	}
	m := ev.Mouse
	if ev.Kind == input.KindMouseMotion && m.Button == uv.MouseNone {
		a.sidebarGesture = nil
		if g.divider {
			a.finishSidebarDivider(g, now)
		}
		return
	}
	if g.expand {
		if ev.Kind == input.KindMouseRelease {
			a.sidebarGesture = nil
			if m.X == g.x && m.Y == g.y && !g.moved {
				a.expandCollapsedSidebar()
			}
		} else if ev.Kind == input.KindMouseMotion && (m.X != g.x || m.Y != g.y) {
			g.moved = true
		}
		return
	}
	if g.divider && ev.Kind == input.KindMouseRelease {
		rm := m
		rm.Button = uv.MouseLeft
		a.sidebarGestureMouseAt(input.Event{Kind: input.KindMouseMotion, Mouse: rm}, now)
	}
	if ev.Kind == input.KindMouseMotion {
		if m.X != g.x || m.Y != g.y {
			g.moved = true
		}
		if g.divider {
			if !g.moved || a.st.Mobile() || g.right && a.st.Portrait {
				return
			}
			s := a.st
			if s.SidebarPresetActive {
				// The landscape width keeps a hidden portrait right sidebar intact.
				left, right := s.SidebarArea().W, s.LandscapeRightSidebarWidth()
				s.SidebarPresetActive = false
				if left > 0 && (!g.right || s.SidebarVisible) {
					s.SidebarSize = left
				}
				if right > 0 && (g.right || s.RightSidebarMode == "") {
					s.RightSidebarSize = right
				}
			}
			lo, hi, _ := s.SidebarBounds()
			width, other := m.X+1, s.RightSidebarArea().W
			if g.right {
				width, other = s.Cols-m.X, s.SidebarArea().W
			}
			hi = min(hi, s.Cols-other-model.MinimumPaneAreaWidth)
			if hi < model.SidebarCollapsedWidth {
				return
			}
			width = max(model.SidebarCollapsedWidth, min(hi, width))
			if g.right {
				s.RightSidebarSize = width
				s.RightSidebarManual = true
				s.RightSidebarMode = ""
				if width < lo {
					s.RightSidebarMode = "compact"
				}
			} else {
				s.SidebarVisible = width >= lo
				s.SidebarHidden = false
				s.SidebarSize = width
				s.SidebarManual = true
			}

			a.syncLayout()
			a.changed()
			return
		}
		g.section = ""
		g.drop = -1
		r, ok := a.sidebarRowAt(m.X, m.Y)
		if !ok || r.Kind == render.RowRule || (r.Kind == render.RowBlank && r.Section == "") {
			if snapped, found := a.snapSidebarDropRow(m.X, m.Y); found {
				r, ok = snapped, true
			}
		}
		if !ok {
			return
		}
		source := a.st.Workspaces[g.ws].SidebarSection()
		if r.Kind == render.RowSection {
			if r.Section != source {
				g.section = r.Section
			} else {
				for i, w := range a.st.Workspaces {
					if w.SidebarSection() == r.Section {
						g.drop = i
						break
					}
				}
			}
			return
		}
		if r.Kind == render.RowBlank {
			if r.Section != source {
				g.section = r.Section
			} else {
				last := -1
				for i, w := range a.st.Workspaces {
					if w.SidebarSection() == r.Section {
						last = i
					}
				}
				if last >= 0 {
					g.drop = last + 1
				}
			}
			return
		}
		if r.Kind == render.RowWorkspace || r.Kind == render.RowGit || r.Kind == render.RowCardBlank {
			dest := a.st.Workspaces[r.Ws].SidebarSection()
			if dest != source {
				g.section = dest
				if a.snapshotSink != nil {
					g.drop = r.Ws
				}
			} else {
				g.drop = r.Ws
				if m.Y > g.y {
					g.drop++
				}
			}
		}
	}
	if ev.Kind == input.KindMouseRelease {
		a.sidebarGesture = nil
		if g.divider {
			a.finishSidebarDivider(g, now)
			return
		}

		if g.moved {
			if g.section != "" {
				a.setSection(g.ws, g.section)
			}
			if g.drop >= 0 && (g.section == "" || a.snapshotSink != nil) {
				to := g.drop
				if to > g.ws {
					to--
				}
				_ = a.exec(model.CmdMoveWorkspace{Index: g.ws, InsertIndex: to})
			}
			return
		}
		r, ok := a.sidebarRowAt(m.X, m.Y)
		// Any line of the card that a right-click opens the menu on also opens it
		// with a left click once the space is shown, slim or not, local or served.
		if !ok || m.Y != g.y || r.Ws != g.ws || (r.Kind != render.RowWorkspace && r.Kind != render.RowGit && r.Kind != render.RowCardBlank) {
			return
		}
		if g.active {
			a.openWorkspaceMenu(m.X, m.Y, g.ws)
			a.menu.justOpened = false
		} else {
			_ = a.exec(model.CmdSelectWorkspace{Index: g.ws})
		}
	}
}

func (a *App) snapSidebarDropRow(x, y int) (render.SidebarRow, bool) {
	area := a.st.SidebarArea()
	if x < area.X || x >= area.X+area.W-1 {
		return render.SidebarRow{}, false
	}
	view := a.sidebarView()
	if y < view.Workspace.Rect.Y || y >= view.Workspace.Rect.Y+view.Workspace.Rect.H {
		return render.SidebarRow{}, false
	}
	bestDist := 1 << 30
	var best render.SidebarRow
	found := false
	for _, pos := range view.Rows {
		if pos.Right || (pos.Row.Kind == render.RowBlank && pos.Row.Section == "") {
			continue
		}
		switch pos.Row.Kind {
		case render.RowSection, render.RowBlank, render.RowWorkspace, render.RowGit, render.RowCardBlank:
		default:
			continue
		}
		dist := y - pos.Y
		if dist < 0 {
			dist = -dist
		}
		if dist < bestDist {
			bestDist = dist
			best = pos.Row
			found = true
		}
	}
	return best, found
}

// expandCollapsedSidebar returns the two-cell strip to its remembered width.
func (a *App) expandCollapsedSidebar() {
	s := a.st
	s.SidebarVisible = true
	s.SidebarHidden = false
	s.SidebarSize = s.ExpandedSidebarWidth()
	a.syncLayout()
	a.saveViewPreferences()
	a.changed()
}
