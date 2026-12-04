package render

import (
	"fmt"
	"strconv"
	"strings"
	"time"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
)

// Group inputs retain their own workspace and pane IDs. They are composed
// in the client and never merged into a server's session state.
type MachineGroup struct {
	ID, Label, Status, Reason string
	Input                     *Input
	InputStalled              bool
	// Input may still hold a snapshot from a previous connection.
	AwaitingSnapshot bool
	// DisconnectedKoiSpaces holds last-known working spaces for the left band.
	DisconnectedKoiSpaces []int
}

const MachineConnectionBlinkInterval = 500 * time.Millisecond

const machineGapRows = 2

func (g MachineGroup) ConnectionPending() bool {
	if g.ID == "local" {
		return false
	}
	switch g.Status {
	case "connecting", "reconnecting":
		return true
	case "online":
		return g.Input == nil || g.AwaitingSnapshot
	}
	return false
}

func (g MachineGroup) isCollapsed(folded map[string]bool) bool {
	return folded[g.ID] || g.Status == "disconnected"
}

type MachineHit struct {
	Machine   string
	Workspace int
	Row       SidebarRow
	Rect      layout.Rect
	// SectionNew is the visible [new] button within a group heading.
	SectionNew    layout.Rect
	Header, New   bool
	Connect       bool
	Disconnect    bool
	Right         bool
	Oyagoi        bool
	OfflineOyagoi bool
	OyagoiHeading bool
	// Fold is the right list's ▾/▸ heading; a left click folds the machine.
	Fold bool
	// Rule marks a right-list spacer that swallows clicks.
	Rule bool
	// koiLane starts after the left heading text and extends to the right edge.
	koiLane layout.Rect
}

func (h MachineHit) IsHeaderButton() bool {
	return h.New || h.Connect || h.Disconnect
}

type MachineSidebar struct {
	Oyagoi            *Oyagoi
	Groups            []MachineGroup
	Active            string
	Scroll            int
	MaxScroll         int
	RightScroll       int
	RightMaxScroll    int
	Hits              []MachineHit
	PaneStatus        []string
	PaneStatusInline  bool
	DropMachine       string
	DropIndex         *int
	DropSection       model.Section
	DropSourceSection model.Section
	// ConnectionBlinkTime sets the blink phase for both sidebars.
	ConnectionBlinkTime time.Time
	// Collapsed hides a machine's space rows; only the client remembers it.
	Collapsed map[string]bool
	// RightCollapsed hides a machine's agent or job rows in the right list.
	RightCollapsed map[string]bool
}

func (m *MachineSidebar) connectionDim() bool {
	return time.Duration(m.ConnectionBlinkTime.Nanosecond()) >= MachineConnectionBlinkInterval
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
	statusLine   string
	hqWorkspace  bool
	spaceNumber  int
}

func (r machineRow) fixed() bool {
	return r.header || r.statusLine != "" || r.gap || r.oyagoi || r.row.Kind == RowSection || r.row.Kind == RowRule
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
	bands := grouped && active.SidebarConfig.MachineSidebarStyle() == config.MachineSidebarBands
	if bands && s.SidebarArea().W > model.SidebarMinDefault {
		indent = machineGuideWidth
	}
	rows := []machineRow{}
	if m.Oyagoi != nil {
		rows = append(rows, machineRow{oyagoi: true})
		if !bands {
			rows = append(rows, machineRow{row: SidebarRow{Kind: RowRule}})
		}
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
					// The HQ card uses the endpoint's configured card density.
					card := func(wi int) {
						for _, row := range WorkspaceCardRows(group.Input.State, group.Input.SidebarConfig, wi) {
							if bands && row.Kind == RowBlank {
								continue
							}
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
		if bands {
			for range machineGapRows {
				rows = append(rows, machineRow{gap: true})
			}
		} else if rows[len(rows)-1].row.Kind != RowRule {
			rows = append(rows, machineRow{row: SidebarRow{Kind: RowRule}})
		}
	}
	for gi, group := range m.Groups {
		if bands {
			if gi > 0 {
				for range machineGapRows {
					rows = append(rows, machineRow{gap: true})
				}
			}
			rows = append(rows, machineRow{group: gi, header: true})
		} else if gi > 0 {
			rows = append(rows,
				machineRow{group: gi, row: SidebarRow{Kind: RowRule}},
				machineRow{group: gi, header: true},
				machineRow{group: gi, row: SidebarRow{Kind: RowRule}},
			)
		}
		for _, line := range stallLines[gi] {
			rows = append(rows, machineRow{group: gi, statusLine: line})
		}
		if group.Input == nil || (bands || gi > 0) && group.isCollapsed(m.Collapsed) {
			continue
		}
		in := group.Input
		source := SidebarRows(in.State, in.Panes, in.SidebarConfig)
		cardGaps := 0
		skipRule := false
		for _, row := range source[2:] {
			if row.Kind == RowSep {
				break
			}
			if m.Oyagoi != nil && m.Oyagoi.HideOriginal && group.ID == m.Oyagoi.Machine && row.isWorkspaceCard() && in.State.Workspaces[row.Ws].ID == m.Oyagoi.Workspace {
				continue
			}
			if !bands && gi > 0 && row.Kind == RowSection && row.Section == model.SectionNone {
				skipRule = true
				continue
			}
			if skipRule && row.Kind == RowRule {
				skipRule = false
				continue
			}
			if bands {
				switch row.Kind {
				case RowRule:
					continue
				case RowSection:
					cardGaps = 0
					rows = append(rows, machineRow{group: gi, gap: true, indented: indent > 0})
				case RowCardBlank:
					// Preview updates must not move the following cards or their hit targets.
					continue
				case RowBlank:
					// Keep configured spacing only between visible cards.
					if rows[len(rows)-1].row.isWorkspaceCard() {
						cardGaps = in.SidebarConfig.UI.Sidebar.Spaces.RowGap
					}
					continue
				case RowWorkspace:
					for range cardGaps {
						rows = append(rows, machineRow{group: gi, row: SidebarRow{Kind: RowBlank}, indented: indent > 0})
					}
					cardGaps = 0
				}
			}
			rows = append(rows, machineRow{group: gi, row: row, indented: indent > 0})
		}
	}
	cards, lastCard, maxNumber := 0, 0, 0
	rankGroup := -1
	var ranks sidebarSpaceRanks
	for i := range rows {
		entry := &rows[i]
		if entry.fixed() {
			continue
		}
		if entry.row.isWorkspaceCard() {
			group := m.Groups[entry.group]
			if rankGroup != entry.group {
				in := *group.Input
				state := *in.State
				if group.ID != m.Active {
					state.Active = -1
				}
				in.State = &state
				ranks, rankGroup = spaceRanks(in), entry.group
			}
			entry.spaceNumber = ranks.number(group.Input.State, entry.row)
		}
		if entry.row.Kind == RowWorkspace {
			maxNumber = max(maxNumber, entry.spaceNumber)
			lastCard = 0
		}
		cards++
		lastCard++
	}
	numberWidth := len(strconv.Itoa(maxNumber))
	m.MaxScroll = min(max(0, len(rows)-area.H), max(0, cards-lastCard))
	m.Scroll = max(0, min(m.Scroll, m.MaxScroll))
	f.Fill(area.X, area.Y, area.W, area.H, " ", uv.Style{Fg: f.Palette.Text, Bg: f.Palette.PopupBG})
	dropX, dropBoundary := area.X, -1
	dropAtWorkspace := false
	dropSectionX, dropSectionBoundary := area.X, -1
	skip, y := m.Scroll, area.Y
	for i, entry := range rows {
		if y >= area.Y+area.H {
			break
		}
		fixed := entry.fixed()
		if !fixed && skip > 0 {
			skip--
			continue
		}
		if !bands && entry.row.Kind == RowRule && i+1 < len(rows) && rows[i+1].header && y+3 > area.Y+area.H {
			break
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
		if entry.gap {
			y++
			continue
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
		} else if entry.statusLine != "" {
			hit.Header = true
			f.Text(area.X, y, entry.statusLine, uv.Style{Fg: f.Palette.Dim}, area.X+width)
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
				if width >= model.SidebarMinDefault {
					labelEnd--
				}
			}
			style, contentEnd := drawMachineHeader(f, active, hit, labelEnd, group, group.isCollapsed(m.Collapsed), m.connectionDim())
			if buttonHit.Rect.W > 0 {
				style.Underline = uv.UnderlineSingle
				f.Text(buttonHit.Rect.X, y, button, style, x+width)
				m.Hits = append(m.Hits, buttonHit)
			}
			koiStart := contentEnd + 1
			hit.koiLane = layout.Rect{X: koiStart, Y: y, W: max(0, x+width-koiStart), H: 1}
		} else if entry.row.Kind == RowRule {
			drawSidebarRowContent(f, active.State, active, entry.row, x, y, width, false, sidebarSpaceNumber{})
			machineRowBackground(f, x, y, width)
		} else if group.Input != nil {
			in := *group.Input
			in.leftSidebarCrop = active.leftSidebarCrop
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
			row := entry.row
			if bands && row.Kind == RowSection {
				hit.SectionNew, hit.koiLane = drawMachineSection(f, in, row.Section, x, y, width, entry.indented)
			} else {
				number := sidebarSpaceNumber{value: entry.spaceNumber}
				if grouped {
					number.width = numberWidth
				}
				if entry.hqWorkspace && numberWidth > 1 {
					// Match the guided cards' number column while keeping the HQ status column.
					number.width += indent
				}
				drawSidebarRowContent(f, &state, in, row, x, y, width, entry.indented, number)
				if row.Kind == RowSection {
					hit.SectionNew = SectionNewRect(x, y, width)
					start := x + 3 + ansi.StringWidth(row.Section.Label())
					hit.koiLane = layout.Rect{X: start, Y: y, W: max(0, x+width-start), H: 1}
				}
			}
			machineRowBackground(f, x, y, width)
			if in.SidebarConfig.UI.TransparentSidebarCards {
				clearSidebarCardBackground(f, &state, row, x, y, width)
			}
			if row.isWorkspaceCard() {
				hit.Workspace = state.Workspaces[row.Ws].ID
				selected := row.Ws == state.Active || in.SelectedWorkspace != nil && *in.SelectedWorkspace == row.Ws
				dragged := in.Dragging && in.DraggedWorkspace == row.Ws
				if bands && !entry.hqWorkspace && (selected || dragged) {
					drawMachineSelection(f, x, y, width)
				}
			}
		}
		m.Hits = append(m.Hits, hit)
		if entry.row.Kind == RowSection {
			var targetSection model.Section
			if group.ID == m.DropMachine && m.DropSection != "" {
				targetSection = m.DropSection
			} else if m.DropMachine == "" && group.ID == m.Active && group.Input != nil && group.Input.Dragging && group.Input.DragSection != "" {
				targetSection = group.Input.DragSection
			}
			if targetSection != "" && entry.row.Section == targetSection {
				dropSectionX, dropSectionBoundary = x, y+1
			}
		}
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
		if dropIndex != nil && hit.Workspace != 0 && !entry.offline && group.Input != nil && group.Input.State != nil {
			drop := *dropIndex
			groupState := group.Input.State
			rowSection := groupState.Workspaces[entry.row.Ws].SidebarSection()
			sectionAllowed := true
			if group.ID == m.DropMachine && m.DropSection != "" {
				sectionAllowed = rowSection == m.DropSection
			} else if group.ID == m.DropMachine && m.DropSourceSection != "" {
				sectionAllowed = rowSection == m.DropSourceSection
			} else if group.ID == m.Active && group.Input.Dragging && group.Input.DragSection != "" {
				sectionAllowed = rowSection == group.Input.DragSection
			} else if group.ID == m.Active && group.Input.Dragging && group.Input.DraggedWorkspace >= 0 && group.Input.DraggedWorkspace < len(groupState.Workspaces) {
				sectionAllowed = rowSection == groupState.Workspaces[group.Input.DraggedWorkspace].SidebarSection()
			}
			if sectionAllowed {
				if entry.row.Kind == RowWorkspace && entry.row.Ws == drop {
					dropX, dropBoundary = x, y
					dropAtWorkspace = true
				} else if !dropAtWorkspace && entry.row.isWorkspaceCard() && entry.row.Ws == drop-1 {
					dropX, dropBoundary = x, y+1
				}
			}
		}
		y++
	}
	if dropBoundary < 0 && dropSectionBoundary >= 0 {
		dropX, dropBoundary, dropAtWorkspace = dropSectionX, dropSectionBoundary, false
	}
	if dropBoundary >= area.Y && dropBoundary <= area.Y+area.H {
		drawMachineInsertion(f, area, dropX, dropBoundary, dropAtWorkspace)
	}
}

func (r SidebarRow) isWorkspaceCard() bool {
	return r.Kind == RowWorkspace || r.Kind == RowGit || r.Kind == RowCardBlank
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
