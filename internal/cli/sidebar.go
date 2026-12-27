package cli

import (
	"encoding/json"
	"fmt"
	"path/filepath"
	"strings"
	"time"
	"unicode"

	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/sidebarplugin"
)

const sidebarHelp = `Usage:
  ikesu sidebar [<name>] [--json]

Reads the server's latest cached sidebar plugin outputs (left and right,
including folded sections) without executing scripts.
<name> matches a plugin's title, file name, or stem (for example "マシン" or "resources").
Exits with status 1 if sidebar plugins are disabled, a lookup fails, or any shown section has an error.
`

func (r *runner) sidebarCLI(args []string) int {
	var name string
	hasName := false
	rawJSON := false
	for _, arg := range args {
		switch arg {
		case "help", "--help", "-h":
			if !hasName && !rawJSON {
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
			if hasName {
				return usageErr(r, "usage: ikesu sidebar [<name>] [--json]")
			}
			name = arg
			hasName = true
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
	if hasName {
		matched := matchSidebarPlugins(res.Plugins, name)
		switch len(matched) {
		case 0:
			if len(res.Plugins) > 0 {
				fmt.Fprintf(r.errOut(), "sidebar plugin %q not found (available: %s)\n", sanitizeSidebarText(name), formatSidebarCandidates(res.Plugins))
			} else {
				fmt.Fprintf(r.errOut(), "sidebar plugin %q not found (no sidebar plugins loaded)\n", sanitizeSidebarText(name))
			}
			return 1
		case 1:
			selected = matched
		default:
			fmt.Fprintf(r.errOut(), "sidebar plugin %q matched multiple plugins: %s\n", sanitizeSidebarText(name), formatSidebarCandidates(matched))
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
		fmt.Fprintln(r.out(), formatSidebarHeading(p))
		switch {
		case !p.Ran:
			fmt.Fprintln(r.out(), "(not run yet)")
		case p.Error != "":
			fmt.Fprintf(r.out(), "error: %s\n", sanitizeSidebarText(p.Error))
			if len(p.Lines) > 0 {
				fmt.Fprintln(r.out(), "last output:")
				for _, line := range p.Lines {
					fmt.Fprintln(r.out(), sanitizeSidebarText(line))
				}
			}
		case len(p.Lines) == 0:
			fmt.Fprintln(r.out(), "(no output)")
		default:
			for _, line := range p.Lines {
				fmt.Fprintln(r.out(), sanitizeSidebarText(line))
			}
		}
	}
	if hasErr {
		return 1
	}
	return 0
}

func formatSidebarHeading(p api.SidebarPluginItem) string {
	meta := []string{sanitizeSidebarText(p.File), sanitizeSidebarText(p.Position)}
	if interval := sidebarplugin.FormatInterval(time.Duration(p.IntervalSeconds) * time.Second); interval != "" {
		meta = append(meta, interval)
	}
	if p.UpdatedAt != nil && *p.UpdatedAt != "" {
		if t, err := time.Parse(time.RFC3339, *p.UpdatedAt); err == nil {
			meta = append(meta, "updated "+t.Local().Format("15:04:05"))
		} else {
			meta = append(meta, "updated "+sanitizeSidebarText(*p.UpdatedAt))
		}
	}
	return fmt.Sprintf("%s (%s)", sanitizeSidebarText(p.Title), strings.Join(meta, ", "))
}

func sanitizeSidebarText(s string) string {
	stripped := ansi.Strip(s)
	return strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return -1
		}
		return r
	}, stripped)
}

func matchSidebarPlugins(plugins []api.SidebarPluginItem, query string) []api.SidebarPluginItem {
	if query == "" {
		return nil
	}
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
		parts = append(parts, fmt.Sprintf("%s (%s)", sanitizeSidebarText(p.Title), sanitizeSidebarText(p.File)))
	}
	return strings.Join(parts, ", ")
}
