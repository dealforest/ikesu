package render

import (
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/model"
)

// Narrow panels retain the v0.2.5 expanded layout at width 18. Only its
// visible columns are copied. Multi-digit cards budget names to the crop.
func sidebarReferenceInput(in Input) Input {
	s := *in.State
	s.SidebarMin = min(s.SidebarMin, model.SidebarMinDefault)
	if s.SidebarMax > 0 {
		s.SidebarMax = max(s.SidebarMax, model.SidebarMinDefault)
	}
	if s.SidebarArea().W > 0 && s.SidebarArea().W < model.SidebarMinDefault {
		in.leftSidebarCrop = s.SidebarArea().W
		s.SidebarVisible, s.SidebarSize = true, model.SidebarMinDefault
	}
	if s.RightSidebarArea().W > 0 && s.RightSidebarArea().W < model.SidebarMinDefault {
		if s.RightSidebarCompact() {
			in.RightSidebarPanel = nil
		}
		s.RightSidebarMode, s.RightSidebarSize = "", model.SidebarMinDefault
	}
	s.Cols = max(s.Cols, s.ExpandedSidebarWidth()+s.ExpandedRightSidebarWidth()+model.MinimumPaneAreaWidth)
	in.State = &s
	return in
}

func copyNarrowSidebar(dst, src *Frame, actual, reference Input, right bool, rows map[int]SidebarRow, keepRows map[int]bool) {
	area, ref := actual.State.SidebarArea(), reference.State.SidebarArea()
	if right {
		area, ref = actual.State.RightSidebarArea(), reference.State.RightSidebarArea()
	}
	if area.W == 0 || area.W >= model.SidebarMinDefault {
		return
	}
	x, sx := area.X, ref.X
	if right {
		x++
		sx++
	}
	border, refBorder := area.X+area.W-1, ref.X+ref.W-1
	if right {
		border, refBorder = area.X, ref.X
	}
	for y := area.Y; y < area.Y+area.H; y++ {
		*dst.Cell(border, y) = *src.Cell(refBorder, y)
		if keepRows[y] {
			continue
		}
		start := sx
		if area.W == 2 {
			row, ok := rows[y]
			if ok && (row.Kind == RowWorkspace || row.Kind == RowAgent && row.Line == 0 || row.Kind == RowJob) {
				// Only the one-cell interior drops its leading blank or selection rail.
				// The existing state character and selected background remain.
				if cell := src.Cell(start, y); cell != nil && (cell.Content == " " || cell.Content == "▌") {
					start++
				}
			}
		}
		for dx := 0; dx < area.W-1; dx++ {
			cell := *src.Cell(start+dx, y)
			if cell.Width == 2 && dx+cell.Width > area.W-1 || cell.Width == 0 && dx == 0 {
				cell = uv.Cell{Content: " ", Width: 1, Style: uv.Style{Bg: cell.Style.Bg}}
			} else if cell.Width == 0 {
				// The preceding wide head paints both cells; its tail is not encoded.
				cell = uv.Cell{Width: 0}
			}
			*dst.Cell(x+dx, y) = cell
			if area.W == 2 && src.Cell(sx, y).Content == "▌" && dst.Cell(x+dx, y).Style.Bg == nil {
				dst.Cell(x+dx, y).Style.Bg = highlighted(src.Palette.PanelBG)
			}
		}
	}
}

func drawNarrowSidebar(f *Frame, s *model.AppState, in Input, right bool) {
	reference := sidebarReferenceInput(in)
	reference.Copied = ""
	ref := NewFrame(reference.State.Cols, f.H)
	ref.Palette = f.Palette
	if right {
		drawRightSidebar(ref, reference.State, reference)
	} else {
		drawSidebar(ref, reference.State, reference)
	}
	rows := map[int]SidebarRow{}
	for _, pos := range SidebarViewForInput(reference).Rows {
		if pos.Right == right {
			rows[pos.Y] = pos.Row
		}
	}
	copyNarrowSidebar(f, ref, in, reference, right, rows, nil)
	if !right {
		drawCollapsedExpandMark(f, s, in)
	}
	if !right && !in.ServerUI && s.SidebarVisible {
		drawSidebarCopyFeedback(f, in)
	}
}

func (m *MachineSidebar) draw(f *Frame, in Input) {
	// The final column is the border. Both passes use the visible warning
	// layout so the reference crop preserves the row coordinates of m.Hits.
	stallLines := m.leftStallLines(in.State.SidebarArea().W - 1)
	m.drawExpanded(f, in, stallLines)
	if len(m.Groups) == 1 && m.Oyagoi == nil {
		return
	}
	if in.State.SidebarArea().W >= model.SidebarMinDefault && in.State.RightSidebarArea().W >= model.SidebarMinDefault {
		return
	}
	reference := sidebarReferenceInput(in)
	if reference.State.SidebarArea() == in.State.SidebarArea() && reference.State.RightSidebarArea() == in.State.RightSidebarArea() {
		return
	}
	reference.Copied = ""
	ref := NewFrame(reference.State.Cols, f.H)
	ref.Palette = f.Palette
	drawSidebar(ref, reference.State, reference)
	drawRightSidebar(ref, reference.State, reference)
	vm := *m
	vm.Hits = nil
	vm.drawExpanded(ref, reference, stallLines)
	for _, right := range []bool{false, true} {
		if right && len(m.Groups) == 1 {
			continue
		}
		rows := map[int]SidebarRow{}
		for _, hit := range vm.Hits {
			if hit.Right == right && !hit.Header && !hit.IsHeaderButton() && !hit.Rule {
				rows[hit.Rect.Y] = hit.Row
			}
		}
		keepRows := map[int]bool{}
		for _, hit := range m.Hits {
			// Left machine and group buttons use the actual width. The
			// right heading needs its actual width to fit the fold glyph
			// and status icon when their usual padding would be clipped.
			if hit.Right == right && (!right && (hit.Header || len(m.Groups) > 1 && hit.Row.Kind == RowSection) || right && hit.Fold && hit.Rect.W < 4) {
				keepRows[hit.Rect.Y] = true
			}
		}
		copyNarrowSidebar(f, ref, in, reference, right, rows, keepRows)
		if !right {
			drawCollapsedExpandMark(f, in.State, in)
		}
	}
	if !in.ServerUI {
		drawSidebarCopyFeedback(f, in)
	}
}
