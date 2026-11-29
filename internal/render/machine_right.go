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
	rule      bool
	text      string
}

func (m *MachineSidebar) rightRows(active Input) []machineRightRow {
	var rows []machineRightRow
	limit := max(model.SidebarMinDefault, active.State.RightSidebarArea().W) - 1

	bands := active.SidebarConfig.MachineSidebarStyle() == config.MachineSidebarBands
	for gi, group := range m.Groups {
		if bands && gi > 0 {
			for range machineGapRows {
				rows = append(rows, machineRightRow{group: gi, separator: true, row: SidebarRow{Kind: RowBlank}})
			}
		}
		if !bands && (len(rows) == 0 || !rows[len(rows)-1].rule) {
			rows = append(rows, machineRightRow{group: gi, rule: true})
		}
		rows = append(rows, machineRightRow{group: gi, header: true, fold: true})
		if !bands {
			rows = append(rows, machineRightRow{group: gi, rule: true})
		}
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
	bands := active.SidebarConfig.MachineSidebarStyle() == config.MachineSidebarBands
	if !bands {
		area.Y--
		area.H++
	}
	fixed := layout.Rect{X: area.X, Y: area.Y - 1, W: area.W, H: 1}
	sortRow := area.Y
	if bands {
		sortRow = fixed.Y
	}
	// A narrow sidebar shows a copy of the default-width one, so the header
	// that is seen is the default-width header.
	shown := active.State
	if shown.RightSidebarArea().W < model.SidebarMinDefault {
		shown = sidebarReferenceInput(active).State
	}
	sort := RightSidebarHeaderFor(active.State, active.State.RightSidebarArea().Y).Sort
	rows := m.rightRows(active)
	m.RightMaxScroll = max(0, len(rows)-area.H)
	m.RightScroll = max(0, min(m.RightScroll, m.RightMaxScroll))
	if seen := RightSidebarHeaderFor(shown, shown.RightSidebarArea().Y).Sort; active.JobsPanel || seen.Y != sortRow || seen.W == 0 {
		sort = layout.Rect{}
	}
	if bands {
		f.Fill(fixed.X, fixed.Y, fixed.W, 1, " ", uv.Style{Fg: f.Palette.Text, Bg: f.Palette.PopupBG})
		if sort.W > 0 {
			fixed.W = max(0, sort.X-fixed.X)
		}
		m.Hits = append(m.Hits, MachineHit{Right: true, Rule: true, Row: SidebarRow{Kind: RowBlank}, Rect: fixed})
	}
	f.Fill(area.X, area.Y, area.W, area.H, " ", uv.Style{Fg: f.Palette.Text, Bg: f.Palette.PopupBG})
	aligned := bands && area.W >= model.SidebarMinDefault
	x, width := area.X, area.W
	if aligned {
		x, width = x+machineGuideWidth, width-machineGuideWidth
	}
	for n := 0; n < area.H && n+m.RightScroll < len(rows); n++ {
		entry := rows[n+m.RightScroll]
		group := m.Groups[entry.group]
		y := area.Y + n
		hit := MachineHit{Machine: group.ID, Row: entry.row, Header: entry.header, Fold: entry.fold, Rule: entry.separator || entry.rule, Right: true, Rect: layout.Rect{X: area.X, Y: y, W: area.W, H: 1}}
		if !bands && sort.W > 0 && y == sort.Y {
			hit.Rect.W = max(0, sort.X-area.X)
		}
		m.Hits = append(m.Hits, hit)
		if entry.rule {
			f.Fill(area.X, y, area.W, 1, "─", uv.Style{Fg: f.Palette.Dim, Bg: f.Palette.PopupBG})
			continue
		}
		if entry.separator {
			continue
		}
		if entry.header {
			if entry.fold {
				drawMachineHeader(f, active, hit, area.X+area.W, group, group.isCollapsed(m.RightCollapsed), m.connectionDim())
			} else {
				f.Text(area.X, y, entry.text, uv.Style{Fg: machineHeadingForeground{f.Palette.Text}, Bg: f.Palette.PopupBG}, area.X+area.W)
			}
			continue
		}
		in := *group.Input
		if entry.row.Kind == RowJob {
			compact := area.W+1 <= model.SidebarNormalDefault && (!bands || aligned)
			drawJobRow(f, in, entry.row.Line, x, y, width, compact)
		} else {
			drawSidebarRowContent(f, in.State, in, entry.row, x, y, width, aligned, sidebarSpaceNumber{})
		}
		machineRowBackground(f, x, y, width)
		if in.SidebarConfig.UI.TransparentSidebarCards {
			clearSidebarCardBackground(f, in.State, entry.row, x, y, width)
		}
	}
	if sort.W > 0 {
		if !bands {
			f.Fill(sort.X-1, sort.Y, sort.W+1, 1, " ", uv.Style{Fg: f.Palette.Text, Bg: f.Palette.PopupBG})
		}
		f.Text(sort.X, sort.Y, SidebarAgentSortLabel(active.State), uv.Style{Fg: f.Palette.Dim, Attrs: uv.AttrBold}, sort.X+sort.W)
	}
}
