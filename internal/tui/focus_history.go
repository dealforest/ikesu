package tui

import (
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/model"
)

func (a *App) SetPaneKeybinds(c config.Config) {
	a.renameKeys = c.RenamePaneKeys()
	a.editKeys = c.EditScrollbackKeys()
	a.historyBackKeys = c.FocusHistoryBackKeys()
	a.historyForwardKeys = c.FocusHistoryForwardKeys()
}

func (a *App) recordFocus(before, after int) {
	if before != after && after >= 0 {
		a.invalidateDetection(after)
	}
	if before != after && before >= 0 && after >= 0 {
		a.lastPane = before
	}
	if a.traversingHistory || before == after || after < 0 {
		return
	}
	if len(a.focusHistory) == 0 && before >= 0 {
		a.focusHistory = append(a.focusHistory, before)
	}
	if len(a.focusHistory) > 0 {
		a.focusHistory = a.focusHistory[:a.focusHistoryAt+1]
	}
	a.focusHistory = append(a.focusHistory, after)
	a.focusHistoryAt = len(a.focusHistory) - 1
}

func (a *App) forgetPaneFocus(pid int) {
	if a.lastPane == pid {
		a.lastPane = 0
	}
	oldAt := a.focusHistoryAt
	kept := a.focusHistory[:0]
	newAt := -1
	for i, id := range a.focusHistory {
		if id == pid {
			continue
		}
		kept = append(kept, id)
		if i <= oldAt {
			newAt = len(kept) - 1
		}
	}
	a.focusHistory = kept
	a.focusHistoryAt = max(0, newAt)
}

func (a *App) focusHistoryStep(forward bool) {
	delta := -1
	if forward {
		delta = 1
	}
	for i := a.focusHistoryAt + delta; i >= 0 && i < len(a.focusHistory); i += delta {
		pid := a.focusHistory[i]
		if pid == a.focusedPane() {
			continue
		}
		for wi, w := range a.st.Workspaces {
			for ti, tab := range w.Tabs {
				if !tab.Layout.HasPane(pid) {
					continue
				}
				a.traversingHistory = true
				_ = a.exec(model.CmdSelectWorkspace{Index: wi})
				_ = a.exec(model.CmdSelectTab{Workspace: wi, Tab: ti})
				_ = a.exec(model.CmdFocusPane{Pane: pid})
				a.traversingHistory = false
				a.focusHistoryAt = i
				return
			}
		}
	}
}
