package cli

import (
	"encoding/json"
	"fmt"
	"path/filepath"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/sidebarplugin"
)

const sidebarHelp = `Usage:
  ikesu sidebar [<name>] [--json]

Reads the server's latest cached sidebar plugin outputs (left and right,
including folded sections) without executing scripts.
<name> matches a plugin's title, file name, or stem (for example "マシン" or "resources").
`

func (r *runner) sidebarCLI(args []string) int {
	var name string
	rawJSON := false
	for _, arg := range args {
		switch arg {
		case "help", "--help", "-h":
			if name == "" && !rawJSON {
				fmt.Fprint(r.out(), sidebarHelp)
				return 0
			}
			return usageErr(r, "usage: ikesu sidebar [<name>] [--json]")
		case "--json":
			rawJSON = true
		default:
			if strings.HasPrefix(arg, "-") {
				return usageErr(r, "usage: ikesu sidebar [<name>] [--json]")
			}
			if name != "" {
				return usageErr(r, "usage: ikesu sidebar [<name>] [--json]")
			}
			name = arg
		}
	}

	raw, err := r.request("cli:sidebar", api.MethodSidebarList, api.EmptyParams{})
	if err != nil {
		raw = r.serverNotRunning("cli:sidebar")
	}
	var resp api.Response
	if err := json.Unmarshal(raw, &resp); err != nil {
		fmt.Fprintf(r.errOut(), "ikesu: invalid server response: %v\n", err)
		return 1
	}
	if resp.Err != nil {
		fmt.Fprintln(r.errOut(), string(raw))
		return 1
	}
	var res api.SidebarListResult
	if err := json.Unmarshal(resp.Result, &res); err != nil {
		fmt.Fprintf(r.errOut(), "ikesu: invalid sidebar response: %v\n", err)
		return 1
	}
	if res.Plugins == nil {
		res.Plugins = []api.SidebarPluginItem{}
	}

	if !res.Enabled {
		if rawJSON {
			b, _ := json.Marshal(res)
			fmt.Fprintln(r.out(), string(b))
		} else {
			fmt.Fprintln(r.errOut(), "sidebar plugins are disabled (set [ui.sidebar_plugins] enabled = true in config.toml)")
		}
		return 1
	}

	selected := res.Plugins
	if name != "" {
		matched := matchSidebarPlugins(res.Plugins, name)
		switch len(matched) {
		case 0:
			if len(res.Plugins) > 0 {
				fmt.Fprintf(r.errOut(), "sidebar plugin %q not found (available: %s)\n", name, formatSidebarCandidates(res.Plugins))
			} else {
				fmt.Fprintf(r.errOut(), "sidebar plugin %q not found (no sidebar plugins loaded)\n", name)
			}
			return 1
		case 1:
			selected = matched
		default:
			fmt.Fprintf(r.errOut(), "sidebar plugin %q matched multiple plugins: %s\n", name, formatSidebarCandidates(matched))
			return 1
		}
	}

	hasErr := false
	for _, p := range selected {
		if p.Error != "" {
			hasErr = true
			break
		}
	}

	if rawJSON {
		out := api.SidebarListResult{
			Type:    "sidebar_list",
			Enabled: res.Enabled,
			Plugins: selected,
		}
		b, _ := json.Marshal(out)
		fmt.Fprintln(r.out(), string(b))
		if hasErr {
			return 1
		}
		return 0
	}

	if len(selected) == 0 {
		fmt.Fprintln(r.out(), "No sidebar plugins found.")
		return 0
	}
	for i, p := range selected {
		if i > 0 {
			fmt.Fprintln(r.out())
		}
		interval := sidebarplugin.FormatInterval(time.Duration(p.IntervalSeconds) * time.Second)
		if interval != "" {
			fmt.Fprintf(r.out(), "%s (%s, %s, %s)\n", p.Title, p.File, p.Position, interval)
		} else {
			fmt.Fprintf(r.out(), "%s (%s, %s)\n", p.Title, p.File, p.Position)
		}
		switch {
		case !p.Ran:
			fmt.Fprintln(r.out(), "(not run yet)")
		case p.Error != "":
			fmt.Fprintf(r.out(), "error: %s\n", p.Error)
			if len(p.Lines) > 0 {
				if p.UpdatedAt != nil {
					fmt.Fprintf(r.out(), "last output (%s):\n", *p.UpdatedAt)
				} else {
					fmt.Fprintln(r.out(), "last output:")
				}
				for _, line := range p.Lines {
					fmt.Fprintln(r.out(), line)
				}
			}
		case len(p.Lines) == 0:
			fmt.Fprintln(r.out(), "(no output)")
		default:
			for _, line := range p.Lines {
				fmt.Fprintln(r.out(), line)
			}
		}
	}
	if hasErr {
		return 1
	}
	return 0
}

func matchSidebarPlugins(plugins []api.SidebarPluginItem, query string) []api.SidebarPluginItem {
	var matched []api.SidebarPluginItem
	for _, p := range plugins {
		base := filepath.Base(p.File)
		stem, _, hasStem := sidebarplugin.ParseName(base)
		if p.Title == query || p.File == query || base == query || (hasStem && stem == query) {
			matched = append(matched, p)
		}
	}
	return matched
}

func formatSidebarCandidates(plugins []api.SidebarPluginItem) string {
	parts := make([]string, 0, len(plugins))
	for _, p := range plugins {
		parts = append(parts, fmt.Sprintf("%s (%s)", p.Title, p.File))
	}
	return strings.Join(parts, ", ")
}
