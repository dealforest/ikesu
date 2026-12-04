package tui

import (
	"fmt"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
)

func (a *App) OpenPluginPane(workspace, target int, placement, direction, cwd string, argv []string, env map[string]string, focus bool) (int, error) {
	if placement == "overlay" {
		return a.OpenOverlay(target, cwd, argv, env)
	}
	if workspace < 0 || workspace >= len(a.st.Workspaces) {
		return 0, fmt.Errorf("workspace not found")
	}
	before := map[int]bool{}
	for _, ws := range a.st.Workspaces {
		for _, tab := range ws.Tabs {
			for _, pid := range tab.Layout.PaneIDs() {
				before[pid] = true
			}
		}
	}
	a.lastSpawnError = nil
	switch placement {
	case "tab":
		if err := a.exec(model.CmdNewTab{Workspace: workspace, Cwd: cwd, Argv: argv, Env: env, NoFocus: !focus}); err != nil {
			return 0, err
		}
	case "split", "zoomed":
		dir := layout.Vertical
		switch direction {
		case "", "right", "vertical":
		case "down", "horizontal":
			dir = layout.Horizontal
		default:
			return 0, fmt.Errorf("invalid split direction %q", direction)
		}
		if err := a.exec(model.CmdSplitPane{Workspace: workspace, Pane: target, Dir: dir, Ratio: 0.5, Focus: focus, Cwd: cwd, Argv: argv, Env: env}); err != nil {
			return 0, err
		}
	default:
		return 0, fmt.Errorf("unsupported pane placement: %s", placement)
	}
	pid := 0
	for _, ws := range a.st.Workspaces {
		for _, tab := range ws.Tabs {
			for _, id := range tab.Layout.PaneIDs() {
				if !before[id] {
					pid = id
				}
			}
		}
	}
	if pid == 0 {
		return 0, fmt.Errorf("pane could not be created")
	}
	if a.lastSpawnError != nil {
		err := a.lastSpawnError
		_ = a.exec(model.CmdClosePane{Pane: pid})
		return 0, err
	}
	if focus {
		_ = a.exec(model.CmdFocusPane{Pane: pid})
	}
	if placement == "zoomed" {
		_ = a.exec(model.CmdZoomPane{Pane: pid, Mode: "on", NoFollow: !focus})
	}
	return pid, nil
}
