package render

import (
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
)

// RightAgentRows is the full endpoint card sequence before viewport clipping.
func RightAgentRows(in Input) []SidebarRow {
	cfg := in.SidebarConfig
	if in.ServerUI && len(cfg.UI.Sidebar.Agents.Rows) == 0 {
		cfg.UI.Sidebar.Agents.Rows = [][]config.SidebarToken{{{Token: "workspace"}}, {{Token: "agent"}}}
	}
	rows := SidebarRows(in.State, in.Panes, cfg)
	for i, row := range rows {
		if row.Kind == RowSep {
			return rows[i+1:]
		}
	}
	return nil
}

type machineRightRow struct {
	group     int
	row       SidebarRow
	header    bool
	fold      bool // the ▾/▸ heading, not an approval line under it
	separator bool
	text      string
}

func (m *MachineSidebar) rightRows(active Input) []machineRightRow {
	rows := []machineRightRow{{separator: true, row: SidebarRow{Kind: RowRule}}}
	limit := max(model.SidebarMinDefault, active.State.RightSidebarArea().W) - 1

	for gi, group := range m.Groups {
		if gi > 0 {
			rows = append(rows, machineRightRow{group: gi, separator: true, row: SidebarRow{Kind: RowBlank}})
		}
		rows = append(rows, machineRightRow{group: gi, header: true, fold: true, text: group.Label + ": " + group.Status})
		if group.Reason != "" && (group.Status == "awaiting approval" || group.Status == "承認待ち。クリックで承認ページを開く") {
			for _, text := range []string{group.Status, group.Reason} {
				line, width := "", 0
				for _, r := range text {
					w := ansi.StringWidth(string(r))
					if width+w > limit || r == '\n' {
						rows = append(rows, machineRightRow{group: gi, header: true, text: line})
						line, width = "", 0
					}
					if r != '\n' {
						line += string(r)
						width += w
					}
				}
				rows = append(rows, machineRightRow{group: gi, header: true, text: line})
			}
		}
		if group.Input == nil || group.isCollapsed(m.RightCollapsed) {
			continue
		}
		var source []SidebarRow
		if active.JobsPanel {
			for i := range group.Input.Jobs {
				source = append(source, SidebarRow{Kind: RowJob, Line: i})
			}
		} else {
			source = RightAgentRows(*group.Input)
		}
		for _, row := range source {
			rows = append(rows, machineRightRow{group: gi, row: row})
		}
	}
	return rows
}
func (m *MachineSidebar) drawRight(f *Frame, active Input) {
	area := RightSidebarListRect(active.State, active.RightSidebarPanel)
	if active.State.RightSidebarArea().W == 0 {
		return
	}
	// Keep the sidebar's top rule aligned with the pane's top border.
	// The rows keep these places at every width; where a narrow agents header
	// wraps its sort button onto that row, the button is drawn over the row and
	// the row's hit stops short of it, so the button still takes its clicks.
	area.Y--
	area.H++
	// A narrow sidebar shows a copy of the default-width one, so the header
	// that is seen is the default-width header.
	shown := active.State
	if shown.RightSidebarArea().W < model.SidebarMinDefault {
		shown = sidebarReferenceInput(active).State
	}
	sort := RightSidebarHeaderFor(active.State, active.State.RightSidebarArea().Y).Sort
	if seen := RightSidebarHeaderFor(shown, shown.RightSidebarArea().Y).Sort; active.JobsPanel || seen.Y != area.Y || seen.W == 0 {
		sort = layout.Rect{}
	}
	rows := m.rightRows(active)
	m.RightMaxScroll = max(0, len(rows)-area.H)
	m.RightScroll = max(0, min(m.RightScroll, m.RightMaxScroll))
	f.Fill(area.X, area.Y, area.W, area.H, " ", uv.Style{Fg: f.Palette.Text, Bg: f.Palette.PopupBG})
	for n := 0; n < area.H && n+m.RightScroll < len(rows); n++ {
		entry := rows[n+m.RightScroll]
		group := m.Groups[entry.group]
		y := area.Y + n
		hit := MachineHit{Machine: group.ID, Row: entry.row, Header: entry.header, Fold: entry.fold, Rule: entry.separator, Right: true, Rect: layout.Rect{X: area.X, Y: y, W: area.W, H: 1}}
		if sort.W > 0 && y == sort.Y {
			hit.Rect.W = max(0, sort.X-area.X)
		}
		m.Hits = append(m.Hits, hit)
		if entry.separator {
			if entry.row.Kind == RowRule {
				f.Fill(area.X, y, area.W, 1, "─", uv.Style{Fg: f.Palette.Dim, Bg: f.Palette.PopupBG})
			}
			continue
		}
		if entry.header {
			if entry.fold {
				drawMachineHeader(f, hit.Rect, hit.Rect.X+hit.Rect.W, entry.text, group.isCollapsed(m.RightCollapsed))
			} else {
				f.Text(area.X, y, entry.text, uv.Style{Fg: f.Palette.Text, Bg: f.Palette.PopupBG}, area.X+area.W)
			}
			continue
		}
		in := *group.Input

		drawSidebarRow(f, in.State, in, entry.row, area.X, y, area.W, false)
		machineRowBackground(f, area.X, y, area.W)
		if in.SidebarConfig.UI.TransparentSidebarCards {
			clearSidebarCardBackground(f, in.State, entry.row, area.X, y, area.W)
		}
	}
	if sort.W > 0 {
		// The wrapped sort button stays on top of the row it shares.
		f.Fill(sort.X-1, sort.Y, sort.W+1, 1, " ", uv.Style{Fg: f.Palette.Text, Bg: f.Palette.PopupBG})
		f.Text(sort.X, sort.Y, SidebarAgentSortLabel(active.State), uv.Style{Fg: f.Palette.Dim, Attrs: uv.AttrBold}, sort.X+sort.W)
	}
}
