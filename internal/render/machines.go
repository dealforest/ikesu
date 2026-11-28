package render

import (
	"fmt"
	"image/color"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
)

// Group inputs retain their own workspace and pane IDs. They are composed
// in the client and never merged into a server's session state.
type MachineGroup struct {
	ID, Label, Status, Reason string
	Input                     *Input
}

func (g MachineGroup) isCollapsed(folded map[string]bool) bool {
	return folded[g.ID] || g.Status == "disconnected"
}

type MachineHit struct {
	Machine       string
	Workspace     int
	Row           SidebarRow
	Rect          layout.Rect
	Header, New   bool
	Connect       bool
	Disconnect    bool
	Right         bool
	Oyagoi        bool
	OfflineOyagoi bool
	OyagoiHeading bool
	// Fold is the right list's ▾/▸ heading; a left click folds the machine.
	Fold bool
	// Rule is a right-list separator: it takes a row and swallows clicks.
	Rule bool
}

func (h MachineHit) IsHeaderButton() bool {
	return h.New || h.Connect || h.Disconnect
}

type MachineSidebar struct {
	Oyagoi         *Oyagoi
	Groups         []MachineGroup
	Active         string
	Scroll         int
	MaxScroll      int
	RightScroll    int
	RightMaxScroll int
	Hits           []MachineHit
	PaneStatus     []string
	DropMachine    string
	DropIndex      *int
	DropSection    model.Section
	// Collapsed hides a machine's space rows; only the client remembers it.
	Collapsed map[string]bool
	// RightCollapsed hides a machine's agent or job rows in the right list.
	RightCollapsed map[string]bool
}

type Oyagoi struct {
	Machine        string
	Workspace      int
	WorkspaceIndex *int
	Offline        bool
	HideOriginal   bool
	Collapsed      bool
}

type machineRow struct {
	group        int
	row          SidebarRow
	header       bool
	gap          bool
	indented     bool
	oyagoi       bool
	offline      bool
	offlineLabel string
	hqWorkspace  bool
}

func (r machineRow) fixed() bool {
	return r.header || r.gap || r.oyagoi || r.row.Kind == RowSection || r.row.Kind == RowRule
}

func (m *MachineSidebar) drawExpanded(f *Frame, active Input) {
	m.Hits = m.Hits[:0]
	if len(m.Groups) == 0 || len(m.Groups) == 1 && m.Oyagoi == nil {
		return
	}
	grouped := len(m.Groups) > 1
	if grouped {
		defer m.drawRight(f, active)
	}
	s := active.State
	if s.SidebarArea().W == 0 {
		return
	}
	area := SidebarWorkspaceRect(s)
	indent := 0
	if grouped && s.SidebarArea().W > model.SidebarMinDefault {
		indent = 2
	}
	rows := []machineRow{}
	if m.Oyagoi != nil {
		rows = append(rows, machineRow{oyagoi: true}, machineRow{row: SidebarRow{Kind: RowRule}})
		if m.Oyagoi.Machine != "" && !m.Oyagoi.Collapsed {
			if m.Oyagoi.Offline {
				label := m.Oyagoi.Machine
				for _, group := range m.Groups {
					if group.ID == m.Oyagoi.Machine {
						label = group.Label
						break
					}
				}
				rows = append(rows, machineRow{offline: true, offlineLabel: fmt.Sprintf("s%d %s", m.Oyagoi.Workspace, label)})
			} else {
				for gi, group := range m.Groups {
					if group.ID != m.Oyagoi.Machine || group.Input == nil {
						continue
					}
					// The HQ card has the same lines as the space's card in its section.
					card := func(wi int) {
						for _, row := range WorkspaceCardRows(group.Input.State, group.Input.SidebarConfig, wi) {
							rows = append(rows, machineRow{group: gi, row: row, hqWorkspace: row.Kind != RowBlank})
						}
					}
					if wi := m.Oyagoi.WorkspaceIndex; wi != nil && *wi >= 0 && *wi < len(group.Input.State.Workspaces) && group.Input.State.Workspaces[*wi].ID == m.Oyagoi.Workspace {
						card(*wi)
					} else if wi == nil {
						for wi, ws := range group.Input.State.Workspaces {
							if ws.ID == m.Oyagoi.Workspace {
								card(wi)
								break
							}
						}
					}
				}
			}
		}
		if rows[len(rows)-1].row.Kind != RowRule {
			rows = append(rows, machineRow{row: SidebarRow{Kind: RowRule}})
		}
	}
	for gi, group := range m.Groups {
		if gi > 0 {
			rows = append(rows, machineRow{gap: true})
		}
		if grouped {
			rows = append(rows, machineRow{group: gi, header: true})
		}
		if group.Input == nil || grouped && group.isCollapsed(m.Collapsed) {
			continue
		}
		source := SidebarRows(group.Input.State, group.Input.Panes, group.Input.SidebarConfig)
		for _, row := range source[2:] {
			if row.Kind == RowSep {
				break
			}
			if m.Oyagoi != nil && m.Oyagoi.HideOriginal && group.ID == m.Oyagoi.Machine && (row.Kind == RowWorkspace || row.Kind == RowGit || row.Kind == RowCardBlank) && group.Input.State.Workspaces[row.Ws].ID == m.Oyagoi.Workspace {
				continue
			}
			rows = append(rows, machineRow{group: gi, row: row, indented: indent > 0})
		}
	}
	cards, lastCard := 0, 0
	for _, entry := range rows {
		if entry.fixed() {
			continue
		}
		if entry.row.Kind == RowWorkspace {
			lastCard = 0
		}
		cards++
		lastCard++
	}
	m.MaxScroll = min(max(0, len(rows)-area.H), max(0, cards-lastCard))
	m.Scroll = max(0, min(m.Scroll, m.MaxScroll))
	f.Fill(area.X, area.Y, area.W, area.H, " ", uv.Style{Fg: f.Palette.Text, Bg: f.Palette.PopupBG})
	dropX, dropBoundary := area.X, -1
	dropAtWorkspace := false
	skip, y := m.Scroll, area.Y
	for _, entry := range rows {
		if y >= area.Y+area.H {
			break
		}
		if entry.gap {
			y++
			continue
		}
		fixed := entry.fixed()
		if !fixed && skip > 0 {
			skip--
			continue
		}
		if !fixed && y == area.Y+area.H-1 {
			y++
			continue
		}
		group := m.Groups[entry.group]
		x, width := area.X, area.W
		if entry.indented {
			f.Set(x, y, "│", uv.Style{Fg: f.Palette.Dim, Bg: f.Palette.PopupBG})
			x, width = x+indent, width-indent
		}
		hit := MachineHit{Machine: group.ID, Row: entry.row, Rect: layout.Rect{X: x, Y: y, W: width, H: 1}, Header: entry.header, Oyagoi: entry.hqWorkspace}
		if entry.oyagoi {
			hit.OyagoiHeading = true
			hit.Row.Kind = RowMobileOyagoi
			drawSectionHeading(f, area.X, y, width, "🎏 HQ", m.Oyagoi.Collapsed, false, false)
			machineRowBackground(f, area.X, y, width)
		} else if entry.offline {
			hit.Machine, hit.Workspace, hit.Oyagoi, hit.OfflineOyagoi = m.Oyagoi.Machine, m.Oyagoi.Workspace, true, true
			suffix := " (offline)"
			label := truncate(entry.offlineLabel, max(0, width-ansi.StringWidth(suffix))) + suffix
			f.Text(area.X, y, label, uv.Style{Fg: f.Palette.Dim}, area.X+width)
			machineRowBackground(f, area.X, y, width)
		} else if entry.header {
			var button string
			buttonHit := MachineHit{Machine: group.ID}
			switch {
			case group.ID == "local":
				button, buttonHit.New = "[new]", true
			case group.Status == "disconnected":
				button, buttonHit.Connect = "[connect]", true
			case group.Status == "online" && group.Input != nil:
				button, buttonHit.New = "[new]", true
			default:
				button, buttonHit.Disconnect = "[disconnect]", true
			}
			labelEnd := x + width
			if width > len(button) {
				labelEnd -= len(button)
				buttonHit.Rect = layout.Rect{X: labelEnd, Y: y, W: len(button), H: 1}
			}
			label := group.Label
			if group.ID != "local" && group.Status != "" {
				status := group.Status
				if status == "online" {
					status = "● online"
				}
				label += " " + status
			}
			style := drawMachineHeader(f, hit.Rect, labelEnd, label, group.isCollapsed(m.Collapsed))
			if buttonHit.Rect.W > 0 {
				style.Underline = uv.UnderlineSingle
				f.Text(buttonHit.Rect.X, y, button, style, x+width)
				m.Hits = append(m.Hits, buttonHit)
			}
		} else if entry.row.Kind == RowRule {
			drawSidebarRow(f, active.State, active, entry.row, x, y, width, false)
			machineRowBackground(f, x, y, width)
		} else if group.Input != nil {
			in := *group.Input
			state := *in.State
			in.State = &state
			if group.ID != m.Active {
				state.Active = -1
				in.SelectedWorkspace = nil
				in.Dragging = false
				in.DragSection = ""
			}
			if group.ID == m.DropMachine && m.DropSection != "" {
				in.DragSection = m.DropSection
			}
			drawSidebarRow(f, &state, in, entry.row, x, y, width, false)
			machineRowBackground(f, x, y, width)
			if in.SidebarConfig.UI.TransparentSidebarCards {
				clearSidebarCardBackground(f, &state, entry.row, x, y, width)
			}
			switch entry.row.Kind {
			case RowWorkspace, RowGit, RowCardBlank:
				hit.Workspace = state.Workspaces[entry.row.Ws].ID
			}
		}
		m.Hits = append(m.Hits, hit)
		var dropIndex *int
		if group.ID == m.Active && group.Input != nil && group.Input.Dragging {
			dropIndex = sectionDropIndex(*group.Input)
		}
		if group.ID == m.DropMachine {
			dropIndex = m.DropIndex
			if dropIndex == nil && m.DropSection != "" && group.Input != nil {
				in := *group.Input
				in.Dragging, in.DragSection = true, m.DropSection
				dropIndex = sectionDropIndex(in)
			}
		}
		if dropIndex != nil && hit.Workspace != 0 && !entry.offline {
			drop := *dropIndex
			if entry.row.Kind == RowWorkspace && entry.row.Ws == drop {
				dropX, dropBoundary = x, y
				if group.ID == m.DropMachine && m.DropSection == "" && len(m.Hits) > 1 {
					previous := m.Hits[len(m.Hits)-2]
					if previous.Machine == group.ID && previous.Row.Kind == RowCardBlank && previous.Rect.Y == y-1 {
						dropBoundary = previous.Rect.Y
					}
				}
				dropAtWorkspace = true
			} else if !dropAtWorkspace && (entry.row.Kind == RowWorkspace || entry.row.Kind == RowGit || entry.row.Kind == RowCardBlank) && entry.row.Ws == drop-1 {
				dropX, dropBoundary = x, y+1
			}
		}
		y++
	}
	if dropBoundary >= area.Y && dropBoundary < area.Y+area.H {
		for x := dropX; x < area.X+area.W; x++ {
			if cell := f.Cell(x, dropBoundary); cell != nil {
				style := cell.Style
				style.Fg = f.Palette.Accent
				f.Set(x, dropBoundary, "─", style)
			}
		}
	}

}

// The common sidebar background pass preserves explicitly painted machine bands.
type machineHeaderBackground struct{ color.Color }

func drawMachineHeader(f *Frame, rect layout.Rect, labelEnd int, label string, collapsed bool) uv.Style {
	p := f.Palette
	bg, fg := p.Surface, p.Text
	marker := p.Accent
	if bg == nil || bg == p.PopupBG || bg == p.PanelBG || bg == (transparentSurfaceBackground{}) {
		// Solarized Light's Surface matches PanelBG. Use Overlay1 with
		// the sidebar background as its contrasting text color.
		bg, fg = p.Overlay1, p.PopupBG
		if fg == nil {
			// The terminal theme uses the host defaults for Text and Surface.
			bg, fg = p.Subtle, ansi.IndexedColor(0)
		}
		marker = fg
	}
	style := uv.Style{Fg: fg, Bg: machineHeaderBackground{bg}, Attrs: uv.AttrBold}
	f.Fill(rect.X, rect.Y, rect.W, 1, " ", style)
	x := rect.X
	if labelEnd-x >= 2 {
		f.Set(x, rect.Y, "▌", uv.Style{Fg: marker, Bg: style.Bg})
		x++
	}
	glyph := "▾"
	if collapsed {
		glyph = "▸"
	}
	f.Text(x, rect.Y, glyph, style, labelEnd)
	f.Text(x+2, rect.Y, truncate(label, labelEnd-x-2), style, labelEnd)
	return style
}

func (m *MachineSidebar) drawPaneStatus(f *Frame, in Input, out *Output) {
	if len(m.PaneStatus) == 0 {
		return
	}
	area := in.State.PanesArea()
	f.Fill(area.X, area.Y, area.W, area.H, " ", uv.Style{Fg: f.Palette.Text})
	y := area.Y
	for _, line := range m.PaneStatus {
		x := area.X
		for _, r := range line {
			w := ansi.StringWidth(string(r))
			if r == '\n' || x+w > area.X+area.W {
				y++
				x = area.X
				if r == '\n' {
					continue
				}
			}
			f.Set(x, y, string(r), uv.Style{Fg: f.Palette.Text})
			x += w
		}
		y++
	}
	out.AnchorVisible = false
}

func machineRowBackground(f *Frame, x, y, width int) {
	for col := x; col < x+width; col++ {
		if cell := f.Cell(col, y); cell != nil && cell.Style.Bg == nil {
			cell.Style.Bg = f.Palette.PopupBG
		}
	}
}
