package render

import (
	"fmt"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
	"image/color"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

// --- sidebar ---

type SidebarRowKind int

const (
	RowWorkspace SidebarRowKind = iota
	RowAgent
	RowSep
	RowTitle
	RowSection
	RowRule
	RowBlank
	RowGit
	RowCardBlank
	RowJob
	RowMobileSpaces
	RowMobileNewWorkspace
	RowMobileTabs
	RowMobileNewTab
	RowMobileTab
	RowMobileMenu
	RowMobileMenuItem
	RowMobileOyagoi
	RowMobileForeignOyagoi
)

type SidebarRow struct {
	Kind         SidebarRowKind
	Ws, Pane     int
	Section      model.Section
	Line         int
	Continuation bool
}

func foldGlyph(collapsed bool) string {
	if collapsed {
		return "▸"
	}
	return "▾"
}

// foldedDots uses the same leftmost-tab status as the workspace card.
// An empty section selects the entire machine.
type foldedDots [3]int

func collectFoldedDots(in *Input, section model.Section, collapsed bool) (counts foldedDots) {
	if !collapsed || in == nil || in.State == nil {
		return counts
	}
	for i, ws := range in.State.Workspaces {
		if (section != "" && ws.SidebarSection() != section) || in.State.WorktreeHidden(i) {
			continue
		}
		if rank := agentRank(wsGlyph(in.State, i, *in).Key); rank < len(counts) {
			counts[rank]++
		}
	}
	return counts
}

// Leave room for at least the most urgent dot without moving the button.
func (counts foldedDots) label(label string, width int) string {
	if counts != (foldedDots{}) && width >= 5 {
		return truncate(label, width-2)
	}
	return label
}

func (counts foldedDots) draw(f *Frame, end, y, limit int, bg color.Color) int {
	x := end + 1
	for rank, fg := range [...]color.Color{f.Palette.Red, f.Palette.Yellow, f.Palette.Blue} {
		for n := 0; n < counts[rank] && x < limit; n++ {
			f.Set(x, y, "●", uv.Style{Fg: fg, Bg: bg})
			x++
			end = x
		}
	}
	return end
}

func drawSectionHeading(f *Frame, x, y, width int, label string, collapsed, dragging, showNew bool) {
	style := uv.Style{Fg: f.Palette.Dim, Attrs: uv.AttrBold}
	arrow := foldGlyph(collapsed)
	if dragging {
		style = uv.Style{Fg: f.Palette.Accent, Attrs: uv.AttrBold}
	}
	limit := width
	if showNew && width >= 6 {
		limit -= 6
	}
	if dragging {
		f.Text(x, y, truncate(arrow+" "+label, limit), style, x+limit)
	} else {
		f.Text(x, y, arrow, uv.Style{Fg: f.Palette.Accent}, x+limit)
		f.Text(x+2, y, truncate(label, max(0, limit-2)), style, x+limit)
	}
	if showNew {
		nr := SectionNewRect(x, y, width)
		if nr.W > 0 {
			f.Text(nr.X, y, "[new]", uv.Style{Fg: f.Palette.Text, Bg: style.Bg, Attrs: uv.AttrBold, Underline: uv.UnderlineSingle}, x+width)
		}
	}
}

// WorkspaceCardRows is one space's card: the name, then (slim and full) the
// tabs and git line, then (full) a preview of the first tab's first pane.
// "oneline" keeps only the name; a linked worktree stays one indented line.
func WorkspaceCardRows(s *model.AppState, cfg config.Config, wi int) []SidebarRow {
	rows := []SidebarRow{{Kind: RowWorkspace, Ws: wi}}
	w := s.Workspaces[wi]
	if w.Worktree != nil && w.Worktree.IsLinkedWorktree {
		return rows
	}
	count := 2
	if cfg.UI.Sidebar.Spaces.Rows != nil {
		count = len(cfg.UI.Sidebar.Spaces.Rows)
	}
	if s.WorkspaceDensity == "oneline" {
		count = 1
	}
	for line := 1; line < count; line++ {
		rows = append(rows, SidebarRow{Kind: RowGit, Ws: wi, Line: line})
	}
	if s.WorkspaceDensity != "slim" && s.WorkspaceDensity != "oneline" && cfg.UI.Sidebar.Spaces.Rows == nil {
		rows = append(rows, SidebarRow{Kind: RowCardBlank, Ws: wi})
	}
	for gap := 0; gap < cfg.UI.Sidebar.Spaces.RowGap; gap++ {
		rows = append(rows, SidebarRow{Kind: RowBlank})
	}
	return rows
}

// NextWorkspaceDensity is the [full]/[slim]/[oneline] button's cycle.
func NextWorkspaceDensity(v string) string {
	switch v {
	case "slim":
		return "oneline"
	case "oneline":
		return "full"
	}
	return "slim"
}

// WorkspaceDensityLabel is the clickable title button text.
func WorkspaceDensityLabel(density string) string {
	if density != "slim" && density != "oneline" {
		density = "full"
	}
	return "[" + density + "]"
}

// WorkspaceCardHeight is the default card's line count, used as the wheel step.
func WorkspaceCardHeight(density string) int {
	switch density {
	case "slim":
		return 2
	case "oneline":
		return 1
	}
	return 3
}

func SidebarRows(s *model.AppState, panes map[int]*PaneSnap, configs ...config.Config) []SidebarRow {
	var cfg config.Config
	if len(configs) > 0 {
		cfg = configs[0]
	}
	return sidebarRows(s, panes, cfg, nil)
}

func sidebarRows(s *model.AppState, panes map[int]*PaneSnap, cfg config.Config, selected *int) []SidebarRow {
	rows := []SidebarRow{{Kind: RowTitle}, {Kind: RowRule}}
	for _, sec := range model.SectionOrder {
		var cards []SidebarRow
		count := 0
		for wi, w := range s.Workspaces {
			if w.SidebarSection() != sec || (s.WorktreeHidden(wi) && (selected == nil || *selected != wi)) {
				continue
			}
			count++
			if !s.CollapsedSections[sec] {
				cards = append(cards, WorkspaceCardRows(s, cfg, wi)...)
			}
		}
		if count == 0 {
			continue
		}
		if len(rows) > 2 {
			rows = append(rows, SidebarRow{Kind: RowRule})
		}
		rows = append(rows, SidebarRow{Kind: RowSection, Section: sec}, SidebarRow{Kind: RowRule, Section: sec})
		rows = append(rows, cards...)
	}
	agents := sidebarAgentTargets(s, panes, cfg)
	rows = append(rows, SidebarRow{Kind: RowSep})
	for _, r := range agents {
		panel := cfg.UI.Sidebar.Agents
		configured := panel.Rows
		if specific, ok := panel.RowsByAgent[panes[r.Pane].Agent]; ok {
			configured = specific
		}
		custom := hasConfiguredAgentRows(cfg, panes[r.Pane].Agent)
		if custom {
			configured = visibleAgentRows(s, panes, r, configured)
		}
		count := max(1, len(configured))
		if custom {
			count = len(configured)
		}
		for line := 0; line < count; line++ {
			r.Line = line
			rows = append(rows, r)
		}
		for i := 0; i < panel.RowGap; i++ {
			rows = append(rows, SidebarRow{Kind: RowBlank})
		}
	}
	return rows
}
func agentRank(key string) int {
	switch key {
	case "blocked":
		return 0
	case "working":
		return 1
	case "done":
		return 2
	case "idle":
		return 3
	}
	return 4
}

// SidebarContent returns the interior rect of the (expanded) sidebar box and
// how many rows are visible. Rows scroll inside it; the last interior row is
// the fixed controls below the scrollable area.
func SidebarContent(area layout.Rect) (x, y, w, rows int) {
	x = area.X
	y = area.Y
	w = area.W - 1
	rows = area.H - 2 // minus top border, footer row, bottom border
	if rows < 0 {
		rows = 0
	}
	return
}

// SidebarFooter returns the rect of the fixed footer row inside the box.
func SidebarFooter(s *model.AppState) layout.Rect {
	area := s.SidebarArea()
	return layout.Rect{X: area.X, Y: SidebarSplitY(s) - 1, W: max(0, area.W-1), H: 1}
}

// SidebarToggleRect returns the cell of the « / » collapse-expand button.
func SidebarToggleRect(s *model.AppState) layout.Rect {
	area := s.SidebarArea()
	if s.SidebarVisible {
		return layout.Rect{X: area.X + area.W - 2, Y: area.Y + area.H - 1, W: 1, H: 1}
	}
	return layout.Rect{X: area.X + (area.W-1)/2, Y: area.Y + area.H - 1, W: 1, H: 1}
}

// SidebarMenuRect locates the menu at the bottom-left of the expanded sidebar.
func SidebarMenuRect(s *model.AppState, serverUI bool) layout.Rect {
	return sidebarMenuRect(s, serverUI, false)
}

// RightSidebarMenuRect is the menu position used by ikesu 0.4.180.
func RightSidebarMenuRect(s *model.AppState, serverUI bool) layout.Rect {
	return sidebarMenuRect(s, serverUI, true)
}

func sidebarMenuRect(s *model.AppState, serverUI, right bool) layout.Rect {
	area := s.SidebarArea()
	end := area.X + area.W - 1 // divider
	if !serverUI {
		end-- // collapse button
	}
	const width = len("[menu]")
	if !s.SidebarVisible || end-area.X < width || area.H < 4 {
		return layout.Rect{}
	}
	x := area.X
	if right {
		x = end - width
	}
	return layout.Rect{X: x, Y: area.Y + area.H - 1, W: width, H: 1}
}

// LegacySidebarMenuRect locates the menu on endpoints using the former footer.
func LegacySidebarMenuRect(s *model.AppState) layout.Rect {
	fr := SidebarFooter(s)
	return layout.Rect{X: fr.X, Y: fr.Y, W: len("[menu]"), H: 1}
}

// LegacySidebarNewRect locates the former global [new] control.
func LegacySidebarNewRect(s *model.AppState) layout.Rect {
	fr := SidebarFooter(s)
	return layout.Rect{X: fr.X + fr.W - len("[new]"), Y: fr.Y, W: len("[new]"), H: 1}
}

// LegacySidebarPresetRect locates the old width preset on the sidebar's last row.
func LegacySidebarPresetRect(s *model.AppState) layout.Rect {
	a := s.SidebarArea()
	if !s.SidebarVisible || a.W-1 < 8 || a.H < 1 {
		return layout.Rect{}
	}
	return layout.Rect{X: a.X, Y: a.Y + a.H - 1, W: 8, H: 1}
}

func drawSidebarMenu(f *Frame, s *model.AppState, serverUI, right bool) {
	r := sidebarMenuRect(s, serverUI, right)
	if r.W == 0 {
		return
	}
	style := uv.Style{Fg: f.Palette.Dim}
	if serverUI {
		style.Bg = f.Palette.PopupBG
	}
	f.Text(r.X, r.Y, "[menu]", style, r.X+r.W)
}

func drawSidebar(f *Frame, s *model.AppState, in Input) {
	area := s.SidebarArea()
	if area.W == 0 || area.H == 0 {
		return
	}
	if area.W < model.SidebarMinDefault {
		drawNarrowSidebar(f, s, in, false)
		return
	}
	if in.ServerUI {
		f.Fill(area.X, area.Y, area.W, area.H, " ", uv.Style{Fg: f.Palette.Text, Bg: f.Palette.PopupBG})
	}
	border := uv.Style{Fg: f.Palette.Dim}
	if in.ServerUI {
		border.Bg = f.Palette.PopupBG
	}
	boundary := border
	if in.SelectedWorkspace != nil {
		boundary.Fg = f.Palette.Accent
	}
	for y := area.Y; y < area.Y+area.H; y++ {
		f.Set(area.X+area.W-1, y, "│", boundary)
	}
	ix, _, iw, _ := SidebarContent(area)
	if iw < 1 {
		return
	}

	view := SidebarViewForInput(in)
	ranks := spaceRanks(in)
	maxNumber := 0
	for _, row := range view.workspaceRows {
		if in.groupedSidebars && row.Kind == RowWorkspace {
			maxNumber = max(maxNumber, ranks.number(s, row))
		}
	}
	numberWidth := len(strconv.Itoa(maxNumber))
	for _, pos := range view.Rows {
		if pos.Right || in.bandedSidebars && pos.Row.Kind == RowRule {
			continue
		}
		width := iw
		bar := !in.ServerUI && pos.Y >= view.Workspace.Rect.Y && pos.Y < view.Workspace.Rect.Y+view.Workspace.Rect.H && view.Workspace.Total > view.Workspace.Rect.H
		number := sidebarSpaceNumber{value: ranks.number(s, pos.Row), width: numberWidth}
		drawSidebarRow(f, s, in, pos.Row, ix, pos.Y, width, bar, number)
	}
	drawCommandHints(f, s, in, view, ix, iw)
	if !in.ServerUI {
		drawSidebarScrollbar(f, view.Workspace, (s.WorkspaceDensity == "slim" || s.WorkspaceDensity == "oneline") && in.SidebarConfig.UI.Sidebar.Spaces.Rows == nil)
	}
	drawSidebarCheck(f, view.CheckAbove, "↑", nil)
	drawSidebarCheck(f, view.CheckBelow, "↓", nil)

	drop := in.DropIndex
	if drop == nil && in.Dragging {
		drop = sectionDropIndex(in)
	}
	if in.Dragging && (drop != nil || in.DragSection != "") {
		boundary := -1
		beforeCard := false
		targetSection := in.DragSection
		if targetSection == "" && in.DraggedWorkspace >= 0 && in.DraggedWorkspace < len(s.Workspaces) {
			targetSection = s.Workspaces[in.DraggedWorkspace].SidebarSection()
		}
		if drop != nil {
			for _, pos := range view.Rows {
				if !pos.Row.isWorkspaceCard() || pos.Row.Ws < 0 || pos.Row.Ws >= len(s.Workspaces) {
					continue
				}
				if targetSection != "" && s.Workspaces[pos.Row.Ws].SidebarSection() != targetSection {
					continue
				}
				if pos.Row.Kind == RowWorkspace && pos.Row.Ws == *drop {
					boundary = pos.Y
					beforeCard = true
					break
				}
				if pos.Row.Ws == *drop-1 {
					boundary = pos.Y + 1
				}
			}
		}
		if boundary < 0 && targetSection != "" {
			for _, pos := range view.Rows {
				if !pos.Right && pos.Row.Kind == RowSection && pos.Row.Section == targetSection {
					boundary = pos.Y + 1
					beforeCard = false
					break
				}
			}
		}
		if boundary >= view.Workspace.Rect.Y && boundary <= view.Workspace.Rect.Y+view.Workspace.Rect.H {
			drawMachineInsertion(f, layout.Rect{X: ix, Y: view.Workspace.Rect.Y, W: iw, H: view.Workspace.Rect.H}, ix, boundary, beforeCard)
		}
	}

	drawSidebarPanel(f, s, in)
	if in.LegacySidebarControls {
		fr := SidebarFooter(s)
		if fr.W > 1 && fr.Y >= area.Y {
			style := uv.Style{Fg: f.Palette.Dim}
			f.Text(fr.X, fr.Y, "[menu]", style, fr.X+fr.W)
			n := LegacySidebarNewRect(s)
			f.Text(n.X, n.Y, "[new]", style, fr.X+fr.W)
		}
		preset := LegacySidebarPresetRect(s)
		if preset.W > 0 {
			f.Text(preset.X, preset.Y, s.PresetLabel(), uv.Style{Fg: f.Palette.Accent, Attrs: uv.AttrBold, Underline: uv.UnderlineSingle}, preset.X+preset.W)
		}
	}
	if !in.ServerUI {
		f.Set(area.X+area.W-2, area.Y+area.H-1, "«", uv.Style{Fg: f.Palette.Dim})
	}
	if in.ServerUI {
		for y := area.Y; y < area.Y+area.H; y++ {
			for x := area.X; x < area.X+area.W; x++ {
				if c := f.Cell(x, y); c != nil && c.Style.Bg == nil {
					c.Style.Bg = f.Palette.PopupBG
				}
			}
		}
	}
	if in.ServerUI && in.SidebarConfig.UI.TransparentSidebarCards {
		for _, pos := range view.Rows {
			if pos.Right {
				continue
			}
			clearSidebarCardBackground(f, s, pos.Row, ix, pos.Y, iw)
		}
	}

	if !in.ServerUI {
		drawSidebarCopyFeedback(f, in)
	}
}

func sectionDropIndex(in Input) *int {
	if in.DropIndex != nil || !in.ServerUI || !in.Dragging || in.DragSection == "" {
		return in.DropIndex
	}
	for _, row := range SidebarRows(in.State, in.Panes, in.SidebarConfig) {
		if row.Kind == RowWorkspace && in.State.Workspaces[row.Ws].SidebarSection() == in.DragSection {
			index := row.Ws
			return &index
		}
	}
	return nil
}

func SectionNewRect(x, y, w int) layout.Rect {
	if w < 6 {
		return layout.Rect{}
	}
	return layout.Rect{X: x + w - 5, Y: y, W: 5, H: 1}
}
func drawSidebarRowContent(f *Frame, s *model.AppState, in Input, r SidebarRow, ix, y, iw int, machineAligned bool, number sidebarSpaceNumber) {
	if iw <= 0 {
		return
	}
	border := uv.Style{Fg: f.Palette.Dim}
	switch r.Kind {
	case RowTitle:
		border.Attrs = uv.AttrBold
		if in.ServerUI {
			f.Text(ix, y, " spaces", uv.Style{Fg: f.Palette.Text, Bg: f.Palette.PopupBG}, ix+iw)
			border.Fg, border.Bg = f.Palette.Text, f.Palette.PopupBG
		} else {
			f.Text(ix, y, " spaces", border, ix+iw)
		}
		label := WorkspaceDensityLabel(s.WorkspaceDensity)
		f.Text(ix+iw-len(label), y, label, border, ix+iw)
	case RowRule:
		for x := ix; x < ix+iw; x++ {
			f.Set(x, y, "─", border)
		}
	case RowSection:
		collapsed := s.CollapsedSections[r.Section]
		dots := collectFoldedDots(&in, r.Section, collapsed)
		label := dots.label(r.Section.Label(), iw-8)
		drawSectionHeading(f, ix, y, iw, label, collapsed, in.DragSection == r.Section, true)
		dots.draw(f, ix+2+ansi.StringWidth(label), y, ix+iw-6, nil)
		if in.SectionKeyFocus != "" && in.SectionKeyFocus == r.Section {
			drawMachineSelection(f, ix, y, iw)
		}
	case RowSep:
		drawRightSidebarHeader(f, s, in, y)
	case RowJob:
		drawJobRow(f, in, r.Line, ix, y, iw, false)
	case RowWorkspace, RowGit, RowCardBlank:
		if rows := in.SidebarConfig.UI.Sidebar.Spaces.Rows; len(rows) > 0 {
			line := 0
			if r.Kind == RowGit {
				line = r.Line
			}
			if line < len(rows) {
				drawConfiguredSpace(f, s, in, r, rows[line], ix, y, iw, number)
			}
			return
		}
		ws := s.Workspaces[r.Ws]
		active := r.Ws == s.Active
		dragged := in.Dragging && r.Ws == in.DraggedWorkspace
		sty := uv.Style{Fg: f.Palette.Subtle}
		selected := in.SelectedWorkspace != nil && *in.SelectedWorkspace == r.Ws
		if in.ServerUI && !active && !dragged && !selected {
			sty.Bg = f.Palette.Surface
			f.Fill(ix, y, iw, 1, " ", uv.Style{Fg: f.Palette.Text, Bg: sty.Bg})
			if r.Kind == RowWorkspace {
				f.Set(ix, y, " ", sty)
			} else if r.Kind == RowGit {
				f.Fill(ix, y, min(3, iw), 1, " ", sty)
			}
		}
		if active || dragged || selected {
			sty.Fg = f.Palette.Text
			sty.Bg = highlighted(f.Palette.PanelBG)
			if selected && !in.ServerUI {
				sty.Bg = f.Palette.Surface
			}
			if dragged && !in.ServerUI {
				sty.Bg = f.Palette.NavigatorDivider
			}
			sty.Attrs = uv.AttrBold
			fill := uv.Style{Bg: sty.Bg}
			if in.ServerUI {
				sty.Attrs = 0
				fill.Fg = f.Palette.Text
			}
			f.Fill(ix, y, iw, 1, " ", fill)
			if active || selected {
				f.Set(ix, y, "▌", uv.Style{Fg: f.Palette.Accent, Bg: sty.Bg})
			}
		}
		if r.Kind == RowCardBlank {
			if text := in.WorkspacePreviews[ws.ID]; text != "" {
				f.Text(ix+3, y, truncate(text, max(0, iw-3)), uv.Style{Fg: f.Palette.Dim, Bg: sty.Bg}, ix+iw)
			}
			return
		}
		if r.Kind == RowGit {
			gitStyle := sty
			if !active {
				gitStyle.Attrs &^= uv.AttrBold
			}
			gitX := ix + 3
			if in.ServerUI {
				for _, d := range in.JobDots[r.Ws] {
					gitX = f.Text(gitX, y, "●", uv.Style{Fg: f.ThemeColor(d.Color), Bg: sty.Bg}, ix+iw)
				}
				if len(in.JobDots[r.Ws]) > 0 {
					gitX = f.Text(gitX, y, " ", sty, ix+iw)
				}
			}
			gitX = drawTabNames(f, ws, in, gitX, y, ix+iw, gitStyle)
			g := in.Git[r.Ws]
			if in.ServerUI {
				g.Ahead, g.Behind, g.Added, g.Deleted = 0, 0, 0, 0
			}
			drawGitRow(f, gitX, y, max(0, ix+iw-gitX), g, gitStyle)
			return
		}
		x := ix + 1
		nameIndent := 0
		if ws.Worktree != nil && ws.Worktree.IsLinkedWorktree {
			if machineAligned {
				nameIndent = 2
			} else {
				x += 2
			}
		}
		g := wsGlyph(s, r.Ws, in)
		if g.Rune == " " {
			g.Rune = "·"
		}
		x = f.Text(x, y, g.Rune, uv.Style{Fg: f.ThemeColor(g.Color), Bg: sty.Bg}, ix+iw)
		idSpace := uv.Style{Fg: f.Palette.Dim, Bg: sty.Bg, Attrs: uv.AttrFaint}
		padding, digits := number.parts()
		x = f.Text(x, y, " "+padding, idSpace, ix+iw)
		x = f.Text(x, y, digits, uv.Style{Fg: f.Palette.Dim, Bg: sty.Bg, Attrs: uv.AttrBold}, ix+iw)
		x = f.Text(x, y, " ", idSpace, ix+iw)
		name := in.WorkspaceNames[r.Ws]
		if name == "" || ws.CustomName {
			name = WorkspaceDisplayName(ws, in.Panes)
		}
		dots := in.JobDots[r.Ws]
		if in.ServerUI {
			dots = nil
		}
		x += nameIndent
		nameEnd := ix + in.numberedSpaceWidth(ix, iw-len(dots), number.width)
		nameEnd = in.drawBrowserIndicators(f, ws.ID, x+1, nameEnd, y, sty)
		f.Text(x, y, truncate(name, nameEnd-x), sty, nameEnd)
		for i, d := range dots {
			f.Set(ix+iw-len(dots)+i, y, "●", uv.Style{Fg: f.ThemeColor(d.Color), Bg: sty.Bg})
		}
	case RowAgent:
		panel := in.SidebarConfig.UI.Sidebar.Agents
		rows := panel.Rows
		if specific, ok := panel.RowsByAgent[in.Panes[r.Pane].Agent]; ok {
			rows = specific
		}
		if hasConfiguredAgentRows(in.SidebarConfig, in.Panes[r.Pane].Agent) {
			rows = visibleAgentRows(s, in.Panes, r, rows)
		}
		if len(rows) > 0 {
			if r.Line < len(rows) {
				drawConfiguredAgent(f, s, in, r, rows[r.Line], ix, y, iw)
			}
			return
		}
		sn := in.Panes[r.Pane]
		if sn == nil {
			return
		}
		if in.ServerUI {
			base := uv.Style{Fg: f.Palette.Subtle, Bg: f.Palette.Surface}
			if r.Ws == s.Active && s.Workspaces[r.Ws].TabRef().Layout.Focused() == r.Pane {
				base.Fg, base.Bg = f.Palette.Text, highlighted(f.Palette.PanelBG)
			}
			f.Fill(ix, y, iw, 1, " ", uv.Style{Fg: f.Palette.Text, Bg: base.Bg})
			f.Set(ix, y, " ", base)
			if r.Line == 0 {
				name := in.WorkspaceNames[r.Ws]
				if name == "" || s.Workspaces[r.Ws].CustomName {
					name = WorkspaceDisplayName(s.Workspaces[r.Ws], in.Panes)
				}
				ws := s.Workspaces[r.Ws]
				tabLabel := ""
				for _, tab := range ws.Tabs {
					if tab.Layout.HasPane(r.Pane) && (len(ws.Tabs) > 1 || tab.Name != "") {
						label := tab.Name
						if label == "" {
							label = fmt.Sprint(tab.ID)
						}
						tabLabel = label
						break
					}
				}
				f.Text(ix+1, y, sn.Status.Rune, uv.Style{Fg: f.ThemeColor(sn.Status.Color), Bg: base.Bg}, ix+iw)
				f.Text(ix+2, y, " ", uv.Style{Fg: f.Palette.Dim, Bg: base.Bg, Attrs: uv.AttrFaint}, ix+iw)
				drawTokens(f, ix+3, y, max(0, iw-3), []styledToken{
					{name: "workspace", text: name, style: base},
					{name: "tab", text: tabLabel, style: uv.Style{Fg: f.Palette.Dim, Bg: base.Bg}},
				})
			} else {
				name := sn.DisplayAgent
				if name == "" {
					name = sn.Agent
				}
				f.Text(ix+1, y, truncate(name, max(0, iw-1)), uv.Style{Fg: f.Palette.Dim, Bg: base.Bg}, ix+iw)
			}
			return
		}

		drawConfiguredAgent(f, s, in, r, []config.SidebarToken{{Token: "workspace"}, {Token: "tab"}, {Token: "agent"}}, ix, y, iw)

	case RowBlank, RowMobileSpaces, RowMobileNewWorkspace, RowMobileTabs, RowMobileNewTab,
		RowMobileTab, RowMobileMenu, RowMobileMenuItem, RowMobileOyagoi, RowMobileForeignOyagoi:
	}
}
func WorkspaceDisplayName(ws *model.Workspace, panes map[int]*PaneSnap) string {
	if ws.CustomName && ws.Name != "" {
		return ws.Name
	}
	name := filepath.Base(ws.Cwd)
	if name == "." || name == "" {
		name = ws.Name
	}
	if ws.Worktree != nil {
		name = ws.Worktree.RepoName
	}
	if len(ws.Tabs) > 0 {
		ids := ws.Tabs[0].Layout.PaneIDs()
		if len(ids) > 0 {
			if p := panes[ids[0]]; p != nil && p.Agent != "" && paneTaskOrOSC(p) != "" && paneTaskOrOSC(p) != name {
				name += "-" + paneTaskOrOSC(p)
			}
		}
	}
	return name
}

// BudgetLabels reserves separator cells and apportions remaining display cells evenly.
func BudgetLabels(labels []string, width int) string {
	budget := make([]int, len(labels))
	remaining := width - 3*(len(labels)-1)
	if remaining < len(labels) {
		var out []string
		for i := len(labels) - 1; i >= 0; i-- {
			w := ansi.StringWidth(labels[i])
			if w <= width {
				out = append([]string{labels[i]}, out...)
				width -= w + 3
			}
		}
		return strings.Join(out, " · ")
	}
	for i := range budget {
		budget[i] = 1
		remaining--
	}
	for remaining > 0 {
		grew := false
		for i, label := range labels {
			if budget[i] < ansi.StringWidth(label) && remaining > 0 {
				budget[i]++
				remaining--
				grew = true
			}
		}
		if !grew {
			break
		}
	}
	var out []string
	for i, label := range labels {
		out = append(out, truncate(label, budget[i]))
	}
	return strings.Join(out, " · ")
}

// truncate cuts s to at most w display cells, ending with "…" when cut.
func truncate(s string, w int) string {
	if w <= 0 {
		return ""
	}
	if ansi.StringWidth(s) <= w {
		return s
	}
	var b strings.Builder
	cur := 0
	for s != "" {
		// Cut between grapheme clusters so a ZWJ sequence or a base with its
		// combining marks is kept or dropped whole.
		cluster, cw := ansi.FirstGraphemeCluster(s, ansi.GraphemeWidth)
		if cluster == "" {
			break
		}
		if cur+cw+1 > w {
			break
		}
		b.WriteString(cluster)
		cur += cw
		s = s[len(cluster):]
	}
	return b.String() + "…"
}

// wsGlyph aggregates the pane glyphs of a workspace into one attention glyph.
func wsGlyph(s *model.AppState, wi int, in Input) StatusGlyph {
	return aggregateGlyph(s.Workspaces[wi], in)
}

// aggregateGlyph uses the leftmost tab's pane aggregation for the workspace.
func aggregateGlyph(ws *model.Workspace, in Input) StatusGlyph {
	if len(ws.Tabs) == 0 {
		return StatusGlyph{Rune: " ", Color: Dim}
	}
	return tabGlyph(ws.Tabs[0], in)
}

// workingRune returns the spinner frame for the working aggregate glyph
// (SPEC G6: working indicators spin instead of a fixed dot).
func workingRune(spin int) string {
	frames := []string{"⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"}
	if spin < 0 {
		spin = 0
	}
	return frames[spin%len(frames)]
}

// glyphRank orders display attention: blocked > sudo > working > done > idle > unknown.
func glyphRank(g StatusGlyph) int {
	if g.Key == "blocked" {
		return 5
	}
	if g.Rune == "◆" {
		return 4
	}
	switch g.Key {
	case "blocked":
		return 4
	case "working":
		return 3
	case "done":
		return 2
	case "idle":
		return 1
	}
	return 0
}

func sidebarAgentTargets(s *model.AppState, panes map[int]*PaneSnap, cfg config.Config) []SidebarRow {
	var agents []SidebarRow
	for wi, w := range s.Workspaces {
		if s.CollapsedSections[w.SidebarSection()] {
			continue
		}
		for _, t := range w.Tabs {
			for _, pid := range t.Layout.PaneIDs() {
				if sn := panes[pid]; sn != nil && sn.Agent != "" {
					agents = append(agents, SidebarRow{Kind: RowAgent, Ws: wi, Pane: pid})
				}
			}
		}
	}
	if s.AgentScope == "sort" {
		sort.SliceStable(agents, func(i, j int) bool {
			left, right := panes[agents[i].Pane], panes[agents[j].Pane]
			if rank := agentRank(left.Status.Key); rank != agentRank(right.Status.Key) {
				return rank < agentRank(right.Status.Key)
			}
			if cfg.UI.AgentPanelSort == "priority" {
				return left.StateChangeSeq > right.StateChangeSeq
			}
			return false
		})
	}
	agents = projectAgentRows(s, panes, agents)

	return agents
}

// drawTabNames lists the space's tab names before the git status, as plain
// text on the row's own background. It returns the next free column.
func drawTabNames(f *Frame, ws *model.Workspace, in Input, x, y, limit int, row uv.Style) int {
	for i, t := range ws.Tabs {
		if x >= limit {
			break
		}
		name := t.Name
		style := uv.Style{Fg: f.Palette.Text, Bg: row.Bg, Attrs: row.Attrs}
		if name == "" {
			name = fmt.Sprint(i + 1)
			style.Fg = f.Palette.Dim
		}
		g := tabGlyph(t, in)
		if g.Rune == " " {
			g.Rune = "·"
		}
		x = f.Text(x, y, g.Rune, uv.Style{Fg: f.ThemeColor(g.Color), Bg: row.Bg, Attrs: boldIf(g.Bold)}, limit)
		x = f.Text(x, y, " "+name, style, limit)
		x = f.Text(x, y, "  ", uv.Style{Bg: row.Bg}, limit)
	}
	return x
}

const browserOpenIcon = "🌐"

// Reserve complete two-cell glyphs from the right. Keep playback visible first.
func (in Input) drawBrowserIndicators(f *Frame, id, minEnd, end, y int, style uv.Style) int {
	if in.BrowserPlaying[id] && end-minEnd >= 2 {
		end -= 2
		f.Text(end, y, "🔊", style, end+2)
	}
	if in.BrowserOpen[id] && end-minEnd >= 2 {
		end -= 2
		f.Text(end, y, browserOpenIcon, style, end+2)
	}
	return end
}
