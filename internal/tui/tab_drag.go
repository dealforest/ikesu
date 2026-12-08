package tui

import (
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
)

type tabGesture struct {
	ws, tab, x, y, drop, target int
	moved                       bool
}

func (a *App) tabGestureMouse(ev input.Event) {
	g := a.tabGesture
	if g == nil {
		return
	}
	m := ev.Mouse
	if ev.Kind == input.KindMouseMotion && m.Button == uv.MouseNone {
		a.tabGesture = nil
		return
	}
	if ev.Kind == input.KindMouseMotion {
		if m.X != g.x || m.Y != g.y {
			g.moved = true
		}
		g.drop = -1
		if g.ws == a.st.Active {
			g.drop = render.TabDropIndex(a.tabHits, m.X, m.Y)
			g.target = g.drop
			if a.serverUI {
				g.target = render.TabDragIndex(a.tabHits, m.X)
			}
		}
	}
	if ev.Kind == input.KindMouseRelease {
		a.tabGesture = nil
		if g.ws != a.st.Active {
			return
		}
		if g.moved {
			if g.target >= 0 {
				_ = a.exec(model.CmdMoveTab{Workspace: g.ws, Index: g.tab, InsertIndex: g.target})
			}
			return
		}
		if g.tab < len(a.tabHits) && pointIn(m.X, m.Y, a.tabHits[g.tab]) {
			_ = a.exec(model.CmdSelectTab{Workspace: g.ws, Tab: g.tab})
		}
	}
}
