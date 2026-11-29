package tui

import (
	"fmt"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/render"
)

const upgradeMenuAction = "upgrade_machines"

func (a *App) SetUpgradeHook(start func([]api.UpgradeMachine) error) { a.upgradeHook = start }

func (a *App) openUpgradeDialog() {
	profiles, err := a.machines().UpgradeMachines()
	if err != nil {
		a.machineError(err)
		return
	}
	lines := make([]string, 0, len(profiles)+1)
	for _, p := range profiles {
		lines = append(lines, fmt.Sprintf("%s (%s)", p.Label, p.Target))
	}
	lines = append(lines, "Local")
	// Ordinary confirmations have room for ten rows. Step through the whole
	// list before enabling the final confirmation.
	const pageSize = 10
	pages := (len(lines) + pageSize - 1) / pageSize
	var show func(int)
	show = func(page int) {
		dialog := render.Dialog{
			Title: "Update & auto reload?", Detail: "Update these machines in order:",
			Lines:   lines[page*pageSize : min((page+1)*pageSize, len(lines))],
			Confirm: "update", Cancel: "cancel", Width: 60, PreserveTitleCase: true,
		}
		if pages > 1 {
			dialog.Detail = fmt.Sprintf("Machines in update order (%d/%d):", page+1, pages)
		}
		if page+1 < pages {
			dialog.Confirm = "next"
		}
		d := &uiDialog{d: dialog}
		if page > 0 {
			d.back = func() { show(page - 1) }
		}
		d.run = func(a *App) {
			if page+1 < pages {
				show(page + 1)
				return
			}
			if err := a.upgradeHook(profiles); err != nil {
				a.machineError(err)
			}
		}
		a.dialog = d
		a.dirty = true
	}
	show(0)
}
