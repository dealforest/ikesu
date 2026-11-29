package tui

import (
	"fmt"
	"slices"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/machine"
	"github.com/kazuph/ikesu/internal/render"
)

const upgradeMenuAction = "upgrade_machines"

func (a *App) SetUpgradeHook(start func() error) { a.upgradeHook = start }

func enabledUpgradeMachines(catalog machine.Catalog) ([]machine.Profile, error) {
	profiles, err := catalog.Read()
	if err != nil {
		return nil, err
	}
	return slices.DeleteFunc(profiles, func(p machine.Profile) bool { return !p.Enabled }), nil
}

func (a *App) openUpgradeDialog() {
	profiles, err := enabledUpgradeMachines(a.machines())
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
			current, err := enabledUpgradeMachines(a.machines())
			if err == nil && !slices.Equal(current, profiles) {
				err = fmt.Errorf("enabled machines changed; reopen %s", api.UpgradeJobLabel)
			}
			if err == nil {
				err = a.upgradeHook()
			}
			if err != nil {
				a.machineError(err)
			}
		}
		a.dialog = d
		a.dirty = true
	}
	show(0)
}
