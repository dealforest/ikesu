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
	ConnectFailed             bool
	// Input may still hold a snapshot from a previous connection.
	AwaitingSnapshot bool
	// DisconnectedKoiSpaces holds last-known working spaces for the left band.
	DisconnectedKoiSpaces []int
	// Resources is how busy the machine is, or nil to show no row for it.
	Resources *MachineResources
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
	SectionNew  layout.Rect
	Header, New bool
	// Resources marks a row of numbers under a machine's heading. A click on
	// it does what a click on the heading does.
	Resources     bool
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
	// Check is a "↑ check" or "↓ check" line; a click sets the left list's
	// scroll to Scroll.
	Check  bool
	Scroll int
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
	// KeyFocus is the heading ⌘J/⌘K stopped at; Enter folds it.
	KeyFocus *SidebarStop
	// CommandHints are the ⌘ keys drawn on stops while ⌘ is held.
	CommandHints map[SidebarStop]string
	followed     sidebarFollow
	resourceRows [][]resourceRow // by group, for the width and height drawn
}

// sidebarFollow is what the last draw showed of the active space. The list
// keeps following that space until the person scrolls away from it.
type sidebarFollow struct {
	machine   string
	workspace int
	scroll    int
	rows      int  // card rows to keep on screen
	away      bool // the person scrolled the space off the list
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
	resources    *resourceRow
	hqWorkspace  bool
	spaceNumber  int
}

// note reports whether the row is text that belongs to the machine's heading.
func (r machineRow) note() bool { return r.statusLine != "" || r.resources != nil }

func (r machineRow) fixed() bool {
	return r.header || r.note() || r.gap || r.oyagoi || r.row.Kind == RowSection || r.row.Kind == RowRule
}

// Lay out the warning in the visible left sidebar, before drawing either frame.
func (m *MachineSidebar) leftStallLines(width int) map[int][]string {
	var lines map[int][]string
	if width > 0 {
		for i, group := range m.Groups {
			if group.InputStalled || (group.ConnectFailed && group.Reason != "") {
				if lines == nil {
					lines = make(map[int][]string)
				}
				wrapped := strings.Split(ansi.Hardwrap(group.Reason, width, true), "\n")
				if group.ConnectFailed && !group.InputStalled && len(wrapped) > 2 {
					wrapped = wrapped[:2]
				}
				lines[i] = wrapped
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
	if !bands && m.localResources() != nil {
		// The list's title is the heading of Local, so the rule below the
		// title moves under the numbers. buildRows starts with both.
		area.Y, area.H = area.Y-1, area.H+1
	}
	rows := m.buildRows(active, stallLines, bands, indent)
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
	// The check lines take the list's first or last row; reserving one only
	// hides more spaces on either side, so the reservations settle quickly.
	full := area
	var top, bottom int
	var ys []int
	var above, below SidebarCheck
	place := func() {
		top, bottom = 0, 0
		for pass := 0; ; pass++ {
			area = layout.Rect{X: full.X, Y: full.Y + top, W: full.W, H: max(0, full.H-top-bottom)}
			m.MaxScroll = min(max(0, len(rows)-area.H), max(0, cards-lastCard))
			var scrolledAbove []bool
			ys, scrolledAbove = placeMachineRows(rows, max(0, min(m.Scroll, m.MaxScroll)), area.Y, area.H, bands)
			above, below = SidebarCheck{}, SidebarCheck{}
			if full.H < sidebarCheckMinRows {
				return
			}
			above, below = m.hiddenAttention(rows, ys, scrolledAbove)
			nextTop, nextBottom := top, bottom
			if above.shows() {
				nextTop = 1
			}
			if below.shows() {
				nextBottom = 1
			}
			if nextTop == top && nextBottom == bottom || pass >= 2 {
				return
			}
			top, bottom = nextTop, nextBottom
		}
	}
	place()
	m.followActive(rows, ys, full.H, func() []int { place(); return ys })
	m.Scroll = max(0, min(m.Scroll, m.MaxScroll))
	f.Fill(full.X, full.Y, full.W, full.H, " ", uv.Style{Fg: f.Palette.Text, Bg: f.Palette.PopupBG})
	for _, check := range []struct {
		c     SidebarCheck
		arrow string
		y     int
		on    bool
	}{{above, "↑", full.Y, top > 0}, {below, "↓", area.Y + area.H, bottom > 0}} {
		if !check.on || !check.c.shows() {
			continue
		}
		check.c.Rect = layout.Rect{X: full.X, Y: check.y, W: full.W, H: 1}
		check.c.Scroll = min(check.c.Scroll, m.MaxScroll)
		drawSidebarCheck(f, check.c, check.arrow, nil)
		machineRowBackground(f, full.X, check.y, full.W)
		m.Hits = append(m.Hits, MachineHit{Rect: check.c.Rect, Check: true, Scroll: check.c.Scroll})
	}
	dropX, dropBoundary := area.X, -1
	dropAtWorkspace := false
	dropSectionX, dropSectionBoundary := area.X, -1
	for i, entry := range rows {
		y := ys[i]
		if y < 0 {
			continue
		}
		group := m.Groups[entry.group]
		x, width := area.X, area.W
		if entry.indented {
			f.Set(x, y, "│", uv.Style{Fg: f.Palette.Dim, Bg: f.Palette.PopupBG})
			x, width = x+indent, width-indent
		}
		if entry.gap {
			continue
		}
		hit := MachineHit{Machine: group.ID, Row: entry.row, Rect: layout.Rect{X: x, Y: y, W: width, H: 1}, Header: entry.header, Oyagoi: entry.hqWorkspace}
		// A ⌘ hint ends before a heading's button ([new], [connect], ...).
		hintWidth := width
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
		} else if entry.resources != nil {
			hit.Resources = true
			hit.Row.Kind = RowBlank // the zero value is a space
			entry.resources.draw(f, area.X, y, width)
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
				hintWidth = beforeButton(buttonHit.Rect, x, width)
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
		if m.KeyFocus != nil {
			if stop, ok := entry.headingStop(m.Groups); ok && stop == *m.KeyFocus {
				drawMachineSelection(f, area.X, y, area.W)
			}
		}
		if len(m.CommandHints) > 0 {
			if stop, ok := entry.hintStop(m.Groups); ok {
				if stop.Kind == StopSection {
					hintWidth = beforeButton(SectionNewRect(x, y, width), x, width)
				}
				drawCommandHint(f, x, y, hintWidth, m.CommandHints[stop])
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
	}
	if dropBoundary < 0 && dropSectionBoundary >= 0 {
		dropX, dropBoundary, dropAtWorkspace = dropSectionX, dropSectionBoundary, false
	}
	if dropBoundary >= area.Y && dropBoundary <= area.Y+area.H {
		drawMachineInsertion(f, area, dropX, dropBoundary, dropAtWorkspace)
	}
}

// followActive scrolls the list as little as possible to show the active
// space's whole card (its name alone when the card is taller than the list)
// when another space becomes active, or when the list shrank or grew rows
// and pushed the space it was showing out. place lays the list out at
// m.Scroll, and ys is that layout now. A space the person scrolled away from
// is left alone.
func (m *MachineSidebar) followActive(rows []machineRow, ys []int, height int, place func() []int) {
	first, end := m.activeCard(rows)
	if first < 0 && !m.followed.away {
		m.followed = sidebarFollow{} // folded away: show it when it opens again
		return
	}
	if first < 0 || height < 2 {
		// Go on from the last draw that had room for the card.
		return
	}
	last := m.followed
	group := m.Groups[rows[first].group]
	now := sidebarFollow{machine: group.ID, workspace: group.Input.State.Workspaces[rows[first].row.Ws].ID}
	// drawn counts the card's rows on screen; without its name row, none.
	drawn := func(ys []int) int {
		n := 0
		for _, y := range ys[first:end] {
			if y >= 0 {
				n++
			}
		}
		if ys[first] < 0 {
			return 0
		}
		return n
	}
	moved := last.machine != now.machine || last.workspace != now.workspace
	if !moved {
		now.away = last.away
		if m.Scroll != last.scroll {
			now.away = drawn(ys) == 0
		}
	}
	pushed := !now.away && m.Scroll == last.scroll && m.KeyFocus == nil && drawn(ys) < min(last.rows, end-first)
	if moved && drawn(ys) < end-first || pushed {
		before := 0 // rows the scroll counts before the card
		for _, row := range rows[:first] {
			if !row.fixed() {
				before++
			}
		}
		ys = m.scrollToCard(before, end-first, place, drawn)
	}
	now.scroll, now.rows = max(0, min(m.Scroll, m.MaxScroll)), drawn(ys)
	if moved || pushed {
		// Show the rest of the card once the list has room for it again.
		now.rows = end - first
	}
	m.followed = now
}

// scrollToCard moves m.Scroll toward the card, which starts at scroll row at,
// until all its rows are drawn. A card taller than the list stops where most
// of it shows.
func (m *MachineSidebar) scrollToCard(at, height int, place func() []int, drawn func([]int) int) []int {
	start := max(0, min(m.Scroll, m.MaxScroll))
	dir := 1
	if at < start {
		dir = -1
	}
	best, most := start, 0
	// The list's end depends on the check lines, so it is read per layout.
	for scroll := start; scroll >= 0; scroll += dir {
		m.Scroll = scroll
		ys := place()
		n := drawn(ys)
		if n == height {
			return ys
		}
		if n > most {
			best, most = scroll, n
		}
		if dir > 0 && scroll >= min(at, m.MaxScroll) || dir < 0 && scroll <= at {
			break
		}
	}
	m.Scroll = best
	return place()
}

// activeCard is the range of rows of the active space's card. A space that
// is also under HQ is followed at its own row, where ⌘J/⌘K stop.
func (m *MachineSidebar) activeCard(rows []machineRow) (first, end int) {
	first = -1
	for i, entry := range rows {
		if entry.row.Kind != RowWorkspace || entry.fixed() || entry.offline {
			continue
		}
		group := m.Groups[entry.group]
		if group.ID != m.Active || group.Input == nil || group.Input.State == nil || entry.row.Ws != group.Input.State.Active {
			continue
		}
		if first < 0 || rows[first].hqWorkspace {
			first = i
		}
	}
	if first < 0 {
		return -1, -1
	}
	end = first + 1
	for end < len(rows) && !rows[end].fixed() && rows[end].group == rows[first].group && rows[end].row.isWorkspaceCard() && rows[end].row.Kind != RowWorkspace {
		end++
	}
	return first, end
}

// placeMachineRows returns the row each entry is drawn on, or -1, and
// which entries the scroll skipped above the list. Headings stay; the last
// row is left blank rather than holding a card row.
func placeMachineRows(rows []machineRow, scroll, top, height int, bands bool) (ys []int, above []bool) {
	ys, above = make([]int, len(rows)), make([]bool, len(rows))
	for i := range ys {
		ys[i] = -1
	}
	skip, y, end := scroll, top, top+height
	for i, entry := range rows {
		if y >= end {
			break
		}
		fixed := entry.fixed()
		if !fixed && skip > 0 {
			skip--
			above[i] = true
			continue
		}
		if !bands && entry.row.Kind == RowRule && i+1 < len(rows) && rows[i+1].header && y+3 > end {
			break
		}
		if !fixed && y == end-1 {
			y++
			continue
		}
		ys[i] = y
		y++
	}
	return ys, above
}

// hiddenAttention collects the spaces that wait for the human or play but have no
// drawn name row, split by the side they are hidden on, in list order. A
// space shown twice (its HQ card and its own row) counts once.
func (m *MachineSidebar) hiddenAttention(rows []machineRow, ys []int, scrolledAbove []bool) (above, below SidebarCheck) {
	type key struct {
		group, ws int
	}
	seen := map[key]bool{}
	for i, entry := range rows {
		if entry.row.Kind == RowWorkspace && !entry.fixed() && !entry.offline && ys[i] >= 0 {
			seen[key{entry.group, entry.row.Ws}] = true
		}
	}
	scrolled := 0 // card rows the scroll counts before this one
	for i, entry := range rows {
		at := scrolled
		if !entry.fixed() {
			scrolled++
		}
		if entry.row.Kind != RowWorkspace || entry.fixed() || entry.offline || ys[i] >= 0 {
			continue
		}
		in := m.Groups[entry.group].Input
		k := key{entry.group, entry.row.Ws}
		if in == nil || in.State == nil || entry.row.Ws < 0 || entry.row.Ws >= len(in.State.Workspaces) || seen[k] {
			continue
		}
		seen[k] = true
		side := &below
		if scrolledAbove[i] {
			side = &above
		}
		side.add(wsGlyph(in.State, entry.row.Ws, *in), in.BrowserPlaying[in.State.Workspaces[entry.row.Ws].ID], at)
	}
	return above, below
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

// localResources are the rows of the first machine, whose heading in the
// rules style is the title of the whole list.
func (m *MachineSidebar) localResources() []resourceRow {
	if len(m.resourceRows) == 0 || len(m.resourceRows[0]) == 0 {
		return nil
	}
	return m.resourceRows[0]
}

// buildRows lists the left sidebar entries in drawing order: the HQ
// heading and card, then each machine's heading, section headings and
// space cards. Both the drawing and the keyboard stops use it.
func (m *MachineSidebar) buildRows(active Input, stallLines map[int][]string, bands bool, indent int) []machineRow {
	rows := []machineRow{}
	resources := func(gi int) {
		if gi < len(m.resourceRows) {
			for i := range m.resourceRows[gi] {
				rows = append(rows, machineRow{group: gi, resources: &m.resourceRows[gi][i]})
			}
		}
	}
	if !bands && m.localResources() != nil {
		resources(0)
		rows = append(rows, machineRow{row: SidebarRow{Kind: RowRule}})
	}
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
			)
			resources(gi)
			rows = append(rows, machineRow{group: gi, row: SidebarRow{Kind: RowRule}})
		}
		for _, line := range stallLines[gi] {
			rows = append(rows, machineRow{group: gi, statusLine: line})
		}
		if bands {
			resources(gi)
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
				case RowAgent, RowSep, RowTitle, RowGit, RowJob, RowMobileSpaces,
					RowMobileNewWorkspace, RowMobileTabs, RowMobileNewTab, RowMobileTab,
					RowMobileMenu, RowMobileMenuItem, RowMobileOyagoi, RowMobileForeignOyagoi:
				}
			}
			rows = append(rows, machineRow{group: gi, row: row, indented: indent > 0})
		}
	}
	return rows
}

// SidebarStopKind names what a keyboard stop in the left sidebar is.
type SidebarStopKind int

const (
	// StopWorkspace is a space card. Moving onto it switches to the space.
	StopWorkspace SidebarStopKind = iota
	// StopOyagoi is the 🎏 HQ heading.
	StopOyagoi
	// StopMachine is a machine heading (local, mini, ...).
	StopMachine
	// StopSection is a section heading (⭐ favorites, 💼 work, ...).
	StopSection
	// StopPanel is a plugin heading at the bottom of a sidebar (マシン,
	// usage, ...). Panel is its Key.
	StopPanel
)

// SidebarStop is one place ⌘J/⌘K (next_workspace / previous_workspace)
// stops at. Headings are stops so they can be folded with Enter.
type SidebarStop struct {
	Kind    SidebarStopKind
	Machine string
	Section model.Section
	// Workspace is the space ID of a StopWorkspace.
	Workspace int
	// Oyagoi marks the HQ card of a StopWorkspace.
	Oyagoi bool
	// Panel is the plugin Key of a StopPanel.
	Panel string
}

// IsHeading reports whether the stop is a heading rather than a space.
func (s SidebarStop) IsHeading() bool { return s.Kind != StopWorkspace }

// KeyboardStops lists the left sidebar stops in drawing order. Folded
// headings stay, and the spaces they hide are left out.
func (m *MachineSidebar) KeyboardStops(active Input) []SidebarStop {
	if len(m.Groups) == 0 || len(m.Groups) == 1 && m.Oyagoi == nil || active.State == nil {
		return nil
	}
	s := active.State
	indent := 0
	bands := len(m.Groups) > 1 && active.SidebarConfig.MachineSidebarStyle() == config.MachineSidebarBands
	if bands && s.SidebarArea().W > model.SidebarMinDefault {
		indent = machineGuideWidth
	}
	m.layoutResources(s)
	var stops []SidebarStop
	for _, entry := range m.buildRows(active, nil, bands, indent) {
		if stop, ok := entry.headingStop(m.Groups); ok {
			stops = append(stops, stop)
			continue
		}
		switch {
		case entry.offline, entry.gap, entry.note(), entry.header, entry.oyagoi:
		case entry.row.Kind == RowWorkspace:
			group := m.Groups[entry.group]
			if group.Input == nil || group.Input.State == nil || entry.row.Ws < 0 || entry.row.Ws >= len(group.Input.State.Workspaces) {
				continue
			}
			if entry.hqWorkspace && m.Oyagoi != nil && !m.Oyagoi.HideOriginal {
				// The space also has its own row below; stop there only.
				continue
			}
			stops = append(stops, SidebarStop{Kind: StopWorkspace, Machine: group.ID, Workspace: group.Input.State.Workspaces[entry.row.Ws].ID, Oyagoi: entry.hqWorkspace})
		}
	}
	return stops
}

// headingStop is the keyboard stop of a heading row.
func (r machineRow) headingStop(groups []MachineGroup) (SidebarStop, bool) {
	switch {
	case r.oyagoi:
		return SidebarStop{Kind: StopOyagoi}, true
	case r.offline, r.gap, r.note():
		return SidebarStop{}, false
	case r.header:
		return SidebarStop{Kind: StopMachine, Machine: groups[r.group].ID}, true
	case r.row.Kind == RowSection:
		return SidebarStop{Kind: StopSection, Machine: groups[r.group].ID, Section: r.row.Section}, true
	}
	return SidebarStop{}, false
}

// ScrollToShow returns a left list scroll that places the heading stop on
// screen, changing the current scroll as little as possible. The two rows
// the "check" lines may take are kept free.
func (m *MachineSidebar) ScrollToShow(active Input, stop SidebarStop) int {
	if active.State == nil || !stop.IsHeading() {
		return m.Scroll
	}
	s := active.State
	indent := 0
	bands := len(m.Groups) > 1 && active.SidebarConfig.MachineSidebarStyle() == config.MachineSidebarBands
	if bands && s.SidebarArea().W > model.SidebarMinDefault {
		indent = machineGuideWidth
	}
	m.layoutResources(s)
	rows := m.buildRows(active, nil, bands, indent)
	target, cards := -1, 0
	for i, entry := range rows {
		if got, ok := entry.headingStop(m.Groups); ok && got == stop {
			target = i
		}
		if !entry.fixed() {
			cards++
		}
	}
	if target < 0 {
		return m.Scroll
	}
	height := max(1, SidebarWorkspaceRect(s).H-2)
	shown := func(scroll int) bool {
		ys, _ := placeMachineRows(rows, scroll, 0, height, bands)
		return ys[target] >= 0
	}
	current := max(0, min(m.Scroll, cards))
	if shown(current) {
		return m.Scroll
	}
	for scroll := current + 1; scroll <= cards; scroll++ {
		if shown(scroll) {
			return scroll
		}
	}
	for scroll := current - 1; scroll >= 0; scroll-- {
		if shown(scroll) {
			return scroll
		}
	}
	return m.Scroll
}
