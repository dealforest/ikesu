package tui

import (
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
)

func (a *App) mobileMouse(ev input.Event) bool {
	if !a.st.Mobile() {
		return false
	}
	m := ev.Mouse
	if pointIn(m.X, m.Y, render.MobileSwitchRect(a.st)) {
		if ev.Kind == input.KindMouseClick && m.Button == uv.MouseLeft {
			a.mobileSwitcher = !a.mobileSwitcher
			if a.mobileSwitcher {
				a.mobileScroll = 0
			}
		}
		return true
	}
	if !a.mobileSwitcher {
		return m.Y < 2
	}
	if ev.Kind == input.KindMouseWheel {
		if m.Button == uv.MouseWheelUp {
			a.mobileScroll -= 2
		} else if m.Button == uv.MouseWheelDown {
			a.mobileScroll += 2
		}
		rows := render.MobileRowsWithCollapsedOyagoi(a.st, a.mainMenuItems(), a.oyagoiWorkspace, a.oyagoiForeignName, a.oyagoiCollapsed, a.oyagoiGeneration)
		a.mobileScroll = max(0, min(a.mobileScroll, max(0, len(rows)-render.MobileViewport(a.st).H)))
	}
	if ev.Kind == input.KindMouseClick && m.Button == uv.MouseLeft {
		viewport := render.MobileViewport(a.st)
		if pointIn(m.X, m.Y, viewport) {
			rows := render.MobileRowsWithCollapsedOyagoi(a.st, a.mainMenuItems(), a.oyagoiWorkspace, a.oyagoiForeignName, a.oyagoiCollapsed, a.oyagoiGeneration)
			index := m.Y - viewport.Y + max(0, min(a.mobileScroll, max(0, len(rows)-viewport.H)))
			if index < len(rows) {
				row := rows[index]
				switch row.Kind {
				case render.RowMobileOyagoi:
					if a.machineRequest != nil {
						if err := a.machineRequest("oyagoi:toggle"); err != nil {
							a.worktreeError(err)
						}
					}
				case render.RowMobileForeignOyagoi:
					if a.oyagoiForeignOnline && a.machineRequest != nil {
						if err := a.machineRequest("oyagoi:select"); err != nil {
							a.worktreeError(err)
						} else {
							a.mobileSwitcher = false
						}
					}
				case render.RowMobileNewWorkspace:
					a.mobileSwitcher = false
					a.newWorkspace()
				case render.RowMobileNewTab:
					a.mobileSwitcher = false
					a.newTabNameDialog()
				case render.RowMobileTab:
					a.mobileSwitcher = false
					_ = a.exec(model.CmdSelectTab{Workspace: a.st.Active, Tab: row.Line})
				case render.RowMobileMenuItem:
					item := a.mainMenuItems()[row.Line]
					if !item.Separator && !item.Disabled {
						a.mobileSwitcher = false
						a.openMainMenu(0, 0)
						a.activateMenu(row.Line)
					}
				case render.RowSection:
					a.toggleSection(row.Section)
				case render.RowWorkspace, render.RowGit:
					// As in the sidebar: a tap on the space already shown opens its menu.
					active := row.Ws == a.st.Active
					a.mobileSwitcher = false
					if active {
						a.openWorkspaceMenu(m.X, m.Y, row.Ws)
					} else {
						_ = a.exec(model.CmdSelectWorkspace{Index: row.Ws})
					}
				}
			}
		}
	}
	return true
}
