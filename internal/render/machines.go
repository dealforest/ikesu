package render

import (
	"fmt"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
	"strings"
)

// Group inputs retain their own workspace and pane IDs. They are composed
// in the client and never merged into a server's session state.
type MachineGroup struct {
	ID, Label, Status, Reason string
	Input                     *Input
	InputStalled              bool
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
	// Rule is a right-list rule: it takes a row and swallows clicks.
	Rule bool
}

func (h MachineHit) IsHeaderButton() bool {
	return h.New || h.Connect || h.Disconnect
}

type MachineSidebar struct {
	Oyagoi           *Oyagoi
	Groups           []MachineGroup
	Active           string
	Scroll           int
	MaxScroll        int
	RightScroll      int
	RightMaxScroll   int
	Hits             []MachineHit
	PaneStatus       []string
	PaneStatusInline bool
	DropMachine      string
	DropIndex        *int
	DropSection      model.Section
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
	oyagoi       bool
	offline      bool
	offlineLabel string
	statusLine   string
	hqWorkspace  bool
}

// Lay out the warning in the visible left sidebar, before drawing either frame.
func (m *MachineSidebar) leftStallLines(width int) map[int][]string {
	var lines map[int][]string
	if width > 0 {
		for i, group := range m.Groups {
			if group.InputStalled {
				if lines == nil {
					lines = make(map[int][]string)
				}
				lines[i] = strings.Split(ansi.Hardwrap(group.Reason, width, true), "\n")
			}
		}
	}
	return lines
}

func (m *MachineSidebar) drawExpanded(f *Frame, active Input, stallLines map[int][]string) {
	m.Hits = m.Hits[:0]
	if len(m.Groups) == 1 && m.Oyagoi == nil {
		return
	}
	if len(m.Groups) > 1 {
		defer m.drawRight(f, active)
	}
	s := active.State
	if s.SidebarArea().W == 0 {
		return
	}
	view := SidebarViewForInput(active)
	area := view.Workspace.Rect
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
			rows = append(rows, machineRow{group: gi, row: SidebarRow{Kind: RowRule}}, machineRow{group: gi, header: true}, machineRow{group: gi, row: SidebarRow{Kind: RowRule}})
		}
		for _, line := range stallLines[gi] {
			rows = append(rows, machineRow{group: gi, statusLine: line})
		}
		if group.Input == nil || gi > 0 && m.Collapsed[group.ID] {
			continue
		}
		source := SidebarRows(group.Input.State, group.Input.Panes, group.Input.SidebarConfig)
		skipRule := false
		for _, row := range source[2:] {
			if row.Kind == RowSep {
				break
			}
			if m.Oyagoi != nil && m.Oyagoi.HideOriginal && group.ID == m.Oyagoi.Machine && (row.Kind == RowWorkspace || row.Kind == RowGit || row.Kind == RowCardBlank) && group.Input.State.Workspaces[row.Ws].ID == m.Oyagoi.Workspace {
				continue
			}
			if gi > 0 && row.Kind == RowSection && row.Section == model.SectionNone {
				skipRule = true
				continue
			}
			if skipRule && row.Kind == RowRule {
				skipRule = false
				continue
			}
			rows = append(rows, machineRow{group: gi, row: row})
		}
	}
	view.Workspace.Total = len(rows)
	cards, lastCard := 0, 0
	for _, entry := range rows {
		if entry.oyagoi || entry.header || entry.statusLine != "" || entry.row.Kind == RowSection || entry.row.Kind == RowRule {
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
	view.Workspace.Offset = m.Scroll
	f.Fill(area.X, area.Y, area.W, area.H, " ", uv.Style{Fg: f.Palette.Text, Bg: f.Palette.PopupBG})
	width := area.W
	dropBoundary := -1
	dropAtWorkspace := false
	skip, y := m.Scroll, area.Y
	for i := 0; i < len(rows) && y < area.Y+area.H; i++ {
		entry := rows[i]
		heading := entry.oyagoi || entry.header || entry.statusLine != "" || entry.row.Kind == RowSection || entry.row.Kind == RowRule
		if !heading && skip > 0 {
			skip--
			continue
		}
		if entry.row.Kind == RowRule && i+1 < len(rows) && rows[i+1].header && y+3 > area.Y+area.H {
			break
		}
		if !heading && y == area.Y+area.H-1 {
			y++
			continue
		}
		group := m.Groups[entry.group]
		hit := MachineHit{Machine: group.ID, Row: entry.row, Rect: layout.Rect{X: area.X, Y: y, W: width, H: 1}, Header: entry.header, Oyagoi: entry.hqWorkspace}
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
		} else if entry.statusLine != "" {
			hit.Header = true
			f.Text(area.X, y, entry.statusLine, uv.Style{Fg: f.Palette.Dim}, area.X+width)
			machineRowBackground(f, area.X, y, width)
		} else if entry.header {
			style := uv.Style{Fg: f.Palette.Dim, Attrs: uv.AttrBold}
			glyph := "▾"
			if m.Collapsed[group.ID] {
				glyph = "▸"
			}
			f.Text(area.X, y, glyph, uv.Style{Fg: f.Palette.Accent}, area.X+width)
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
			labelEnd := area.X + width
			if width > len(button) {
				labelEnd -= len(button)
				buttonHit.Rect = layout.Rect{X: labelEnd, Y: y, W: len(button), H: 1}
			}
			f.Text(area.X+2, y, truncate(group.Label, max(0, labelEnd-area.X-2)), style, labelEnd)
			if buttonHit.Rect.W > 0 {
				f.Text(buttonHit.Rect.X, y, button, uv.Style{Fg: f.Palette.Text, Attrs: uv.AttrBold, Underline: uv.UnderlineSingle}, area.X+width)
				m.Hits = append(m.Hits, buttonHit)
			}
			machineRowBackground(f, area.X, y, width)
		} else if entry.row.Kind == RowRule {
			drawSidebarRow(f, active.State, active, entry.row, area.X, y, width, false)
			machineRowBackground(f, area.X, y, width)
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
			drawSidebarRow(f, &state, in, entry.row, area.X, y, width, false)
			machineRowBackground(f, area.X, y, width)
			if in.SidebarConfig.UI.TransparentSidebarCards {
				clearSidebarCardBackground(f, &state, entry.row, area.X, y, width)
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
		if dropIndex != nil {
			drop := *dropIndex
			if entry.row.Kind == RowWorkspace && entry.row.Ws == drop {
				dropBoundary = y
				if group.ID == m.DropMachine && m.DropSection == "" && len(m.Hits) > 1 {
					previous := m.Hits[len(m.Hits)-2]
					if previous.Machine == group.ID && previous.Row.Kind == RowCardBlank && previous.Rect.Y == y-1 {
						dropBoundary = previous.Rect.Y
					}
				}
				dropAtWorkspace = true
			} else if !dropAtWorkspace && (entry.row.Kind == RowWorkspace || entry.row.Kind == RowGit || entry.row.Kind == RowCardBlank) && entry.row.Ws == drop-1 {
				dropBoundary = y + 1
			}
		}
		y++
	}
	if dropBoundary >= area.Y && dropBoundary < area.Y+area.H {
		for x := area.X; x < area.X+width; x++ {
			if cell := f.Cell(x, dropBoundary); cell != nil {
				style := cell.Style
				style.Fg = f.Palette.Accent
				f.Set(x, dropBoundary, "─", style)
			}
		}
	}

}

func (m *MachineSidebar) drawPaneStatus(f *Frame, in Input, out *Output) {
	if len(m.PaneStatus) == 0 {
		return
	}
	area := in.State.PanesArea()
	if m.PaneStatusInline {
		if area.W > 0 && area.H > 0 {
			y := area.Y + area.H - 1
			style := uv.Style{Fg: f.Palette.Text, Attrs: uv.AttrBold}
			f.Fill(area.X, y, area.W, 1, " ", style)
			f.Text(area.X, y, m.PaneStatus[0], style, area.X+area.W)
			if area.Contains(out.AnchorX, out.AnchorY) && out.AnchorY == y {
				out.AnchorVisible = false
			}
		}
		return
	}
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
