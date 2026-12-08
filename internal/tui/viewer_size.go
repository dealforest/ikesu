package tui

import (
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
)

// A zoomed pane uses the whole area; its hidden siblings still receive their
// normal split rectangles at resize, rather than catching up on unzoom.
func (a *App) ptyPaneRects(tab *model.Tab, area layout.Rect) []layout.PaneRect {
	base := *tab
	base.Zoomed = 0
	rects := a.st.PaneRectsForDisplay(&base, area)
	for i := range rects {
		if rects[i].ID == tab.Zoomed {
			rects[i].Rect = area
		}
	}
	return rects
}

// withPTYGeometry keeps each viewer's render viewport independent of the
// attachment which determines the shared terminals' dimensions.
type ptySizeBasis struct {
	viewer                   *Viewer
	cols, rows, cellW, cellH int
	display                  displayState
	provisional              bool
	inputOrder               uint64
}

func (v *Viewer) sizeBasis() ptySizeBasis {
	return ptySizeBasis{viewer: v, cols: v.cols, rows: v.rows, cellW: v.app.cellW, cellH: v.app.cellH, display: v.display}
}

func (a *App) withTabPTYGeometry(tab *model.Tab, fn func()) {
	root := a
	if a.viewerOwner != nil {
		root = a.viewerOwner
	}
	basis, ok := root.sizeOwners[tab]
	if !ok && root.sizeViewer != nil {
		basis = root.sizeViewer.sizeBasis()
		basis.provisional = true
		root.sizeOwners[tab] = basis
		ok = true
	}
	if !ok {
		fn()
		return
	}
	cols, rows := a.st.Cols, a.st.Rows
	display := captureDisplay(a.st)
	cw, ch := a.cellW, a.cellH
	a.st.Cols, a.st.Rows = basis.cols, basis.rows
	if basis.viewer == nil || a.viewerContext != basis.viewer || tab != a.currentSizeTab() {
		basis.display.apply(a.st)
	} else {
		basis.display = display
		basis.cellW, basis.cellH = cw, ch
		root.sizeOwners[tab] = basis
	}
	a.cellW, a.cellH = basis.cellW, basis.cellH
	defer func() { a.st.Cols, a.st.Rows = cols, rows; display.apply(a.st); a.cellW, a.cellH = cw, ch }()
	fn()
}

func (a *App) ptyRectForPane(pid int) (r layout.Rect) {
	tab := a.currentSizeTab()
	for _, ws := range a.st.Workspaces {
		for _, candidate := range ws.Tabs {
			if candidate.Layout.HasPane(pid) {
				tab = candidate
			}
		}
	}
	a.withTabPTYGeometry(tab, func() { r = a.rectForPane(pid) })
	return r
}

// mobileAutoFit reports whether this viewer is an embedded phone client
// (ui.native_menus = true, set by the Android bridge). Phone screens are much
// narrower than desktop windows and do not emit terminal Focus-In (\x1b[I])
// events, so claiming PTY size on open, pinch-zoom resize, tap, and tab entry
// prevents desktop-wide panes from being hard-clipped at the right edge.
func (v *Viewer) mobileAutoFit() bool {
	return v != nil && v.app != nil && v.app.sidebarConfig.UI.NativeMenus
}

// Do not recompute recorded geometry on navigation for desktop viewers. Even
// the same owner may have resized while visiting a different tab. Mobile
// viewers immediately fit the entered tab to the phone viewport and release
// the previous tab back to any desktop viewer displaying it.
func (v *Viewer) sizeOnTabEntry(ui *App, previous *model.Tab) {
	root := ui.viewerOwner
	if v.mobileAutoFit() {
		if previous != nil && previous != ui.currentSizeTab() {
			v.releaseSizeTab(root, previous)
		}
		v.takeSize(root)
		ui.syncLayout()
		return
	}
	if basis, recorded := root.sizeOwners[ui.currentSizeTab()]; !recorded || basis.provisional {
		v.takeSize(root)
		ui.syncLayout()
	}
}

func (v *Viewer) takeSizeIfAvailable(a *App) {
	if v.mobileAutoFit() {
		v.takeSize(a)
		return
	}
	if basis, recorded := a.sizeOwners[a.currentSizeTab()]; !recorded || basis.viewer == v {
		v.takeSize(a)
	}
}

func (v *Viewer) takeSize(a *App) {
	a.sizeViewer = v
	if a.sizeOwners == nil {
		a.sizeOwners = make(map[*model.Tab]ptySizeBasis)
	}
	basis := v.sizeBasis()
	basis.display = captureDisplay(a.st)
	tab := a.currentSizeTab()
	basis.inputOrder = a.sizeOwners[tab].inputOrder
	a.sizeOwners[tab] = basis
}

// Detach replaces a departing size owner with the first remaining display
// of that tab. A non-owner disconnect does not steal the current ownership.
func (v *Viewer) Detach(a *App) {
	for i, attached := range a.sizeViewers {
		if attached != v {
			continue
		}
		a.sizeViewers = append(a.sizeViewers[:i], a.sizeViewers[i+1:]...)
		for tab, basis := range a.sizeOwners {
			if basis.viewer == v {
				v.releaseSizeTab(a, tab)
			}
		}
		if a.sizeViewer == v {
			a.sizeViewer = nil
			if len(a.sizeViewers) > 0 {
				a.sizeViewer = a.sizeViewers[0]
			}
		}
		if len(a.sizeViewers) == 1 {
			remaining := a.sizeViewers[0]
			a.st.Cols, a.st.Rows = remaining.cols, remaining.rows
		}
		return
	}
}

func (v *Viewer) sizeTab(a *App) *model.Tab {
	for _, ws := range a.st.Workspaces {
		if ws.ID != v.workspace {
			continue
		}
		for _, tab := range ws.Tabs {
			if tab.ID == v.tabs[ws.ID] {
				return tab
			}
		}
	}
	return nil
}

func (v *Viewer) releaseSizeTab(a *App, tab *model.Tab) {
	if a.sizeOwners[tab].viewer != v {
		return
	}
	for _, remaining := range a.sizeViewers {
		if remaining != v && remaining.sizeTab(a) == tab {
			remaining.with(a, func(ui *App) { remaining.takeSize(a); ui.syncLayout(); ui.dirty = true })
			return
		}
	}
	basis := a.sizeOwners[tab]
	basis.viewer = nil
	basis.provisional = v.mobileAutoFit()
	a.sizeOwners[tab] = basis
}

func (a *App) currentSizeTab() *model.Tab {
	if ws := a.st.ActiveWorkspace(); ws != nil {
		return ws.TabRef()
	}
	return nil
}

func (a *App) forgetClosedSizeTabs() {
	if a.viewerOwner != nil {
		a = a.viewerOwner
	}
	for tab := range a.sizeOwners {
		present := false
		for _, ws := range a.st.Workspaces {
			for _, live := range ws.Tabs {
				if live == tab {
					present = true
				}
			}
		}
		if !present {
			delete(a.sizeOwners, tab)
		}
	}
}
