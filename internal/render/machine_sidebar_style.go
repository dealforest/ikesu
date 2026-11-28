package render

import (
	"image/color"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
)

// These fills survive the common sidebar background pass. Only the band
// marks an area for the koi painter to avoid.
type machineHeaderBackground struct{ color.Color }
type machineSelectionBackground struct{ color.Color }

// Use the theme's existing selection background as the base for both fills.
// A stronger tint on the band keeps the hierarchy visible in opaque themes
// where the original selection and sidebar backgrounds can be identical.
func machineSidebarTint(base, text color.Color, percent uint32) color.Color {
	br, bg, bb, _ := base.RGBA()
	tr, tg, tb, _ := text.RGBA()
	blend := func(a, b uint32) uint8 {
		return uint8(((100-percent)*a + percent*b) / (100 * 257))
	}
	return color.RGBA{R: blend(br, tr), G: blend(bg, tg), B: blend(bb, tb), A: 255}
}

func drawMachineHeader(f *Frame, rect layout.Rect, labelEnd int, group MachineGroup, collapsed bool) uv.Style {
	p := f.Palette
	var bg, fg, muted color.Color = ansi.IndexedColor(7), ansi.IndexedColor(0), ansi.IndexedColor(8)
	if p.PanelBG != nil && p.Text != nil {
		bg, fg, muted = machineSidebarTint(p.PanelBG, p.Text, 32), p.Text, p.Subtle
	}
	style := uv.Style{Fg: fg, Bg: machineHeaderBackground{bg}, Attrs: uv.AttrBold}
	f.Fill(rect.X, rect.Y, rect.W, 1, " ", style)
	x := rect.X
	remote := group.ID != "local"
	// Drop padding and the gap before the icon as the heading narrows.
	if labelEnd-x >= 4 || !remote && labelEnd-x >= 2 {
		x++
	}
	x = f.Text(x, rect.Y, foldGlyph(collapsed), style, labelEnd)
	statusText := group.Status
	if remote {
		glyph, iconColor := "●", p.Yellow
		switch {
		case group.Status == "online" && group.Input != nil && !group.AwaitingSnapshot:
			iconColor, statusText = p.Green, ""
		case group.Status == "disconnected":
			glyph, iconColor, statusText = "○", muted, ""
		}
		if labelEnd-x >= 2 {
			x++
		}
		x = f.Text(x, rect.Y, glyph, uv.Style{Fg: iconColor, Bg: style.Bg}, labelEnd)
	}
	x = f.Text(x+1, rect.Y, truncate(group.Label, labelEnd-x-1), style, labelEnd)
	if remote && statusText != "" && x+1 < labelEnd {
		textColor := muted
		if statusText == "connecting" || statusText == "reconnecting" {
			textColor = p.Yellow
		}
		f.Text(x+1, rect.Y, truncate(statusText, labelEnd-x-1), uv.Style{Fg: textColor, Bg: style.Bg}, labelEnd)
	}
	return style
}

func drawMachineSection(f *Frame, in Input, section model.Section, x, y, width int) layout.Rect {
	label := section.Label()
	end := x + width
	style := uv.Style{Fg: f.Palette.Dim, Bg: f.Palette.PopupBG}
	var button layout.Rect
	if width >= 2+ansi.StringWidth(label)+6 {
		button = SectionNewRect(x, y, width)
		end = button.X - 1
		f.Text(button.X, y, "[new]", style, x+width)
	}
	if in.DragSection == section {
		style.Fg = f.Palette.Accent
		style.Attrs = uv.AttrBold
		style.Underline = uv.UnderlineSingle
	}
	f.Text(x, y, foldGlyph(in.State.CollapsedSections[section]), style, end)
	f.Text(x+2, y, truncate(label, end-x-2), style, end)
	return button
}

func drawMachineSelection(f *Frame, x, y, width int) {
	p := f.Palette
	var bg color.Color = ansi.IndexedColor(24)
	if p.PanelBG != nil && p.Text != nil {
		bg = machineSidebarTint(p.PanelBG, p.Text, 13)
	}
	if cell := f.Cell(x, y); cell.Content == "▌" {
		f.Set(x, y, " ", uv.Style{Fg: p.Text})
	}
	for col := x; col < x+width; col++ {
		cell := f.Cell(col, y)
		cell.Style.Bg = machineSelectionBackground{bg}
		if cell.Style.Fg == nil && cell.Width != 0 && cell.Content != " " {
			cell.Style.Fg = ansi.IndexedColor(15)
		}
	}
}

func drawMachineInsertion(f *Frame, area layout.Rect, x, y int, beforeCard bool) {
	end := area.X + area.W
	if beforeCard {
		y--
	}
	if y < area.Y {
		return
	}
	// Use a blank row when available. At a boundary between two content
	// rows, underline the preceding row without obscuring labels or hits.
	underline := y == area.Y+area.H || !machineInsertionRowBlank(f, x, y, end)
	if underline && !beforeCard {
		y--
	}
	for col := x; col < end; col++ {
		cell := f.Cell(col, y)
		if underline {
			if cell.Width != 0 {
				cell.Style.Underline = uv.UnderlineSingle
				cell.Style.UnderlineColor = f.Palette.Accent
			}
		} else {
			style := cell.Style
			style.Fg = f.Palette.Accent
			f.Set(col, y, "─", style)
		}
	}
}

func machineInsertionRowBlank(f *Frame, x, y, end int) bool {
	for col := x; col < end; col++ {
		if f.Cell(col, y).Content != " " {
			return false
		}
	}
	return true
}
