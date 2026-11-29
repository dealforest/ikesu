package render

import (
	"image/color"
	"math"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
)

// Columns are relative to the content edge, after the right sidebar divider.
const (
	machineGuideWidth   = 1
	machineStatusColumn = machineGuideWidth + 1
)

// These fills survive the common sidebar background pass. The band also
// marks cells reserved for machine header koi.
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

func machineStatusLuminance(c color.Color) float64 {
	r, g, b, _ := c.RGBA()
	linear := func(channel uint32) float64 {
		v := float64(channel) / 65535
		if v <= 0.04045 {
			return v / 12.92
		}
		return math.Pow((v+0.055)/1.055, 2.4)
	}
	return 0.2126*linear(r) + 0.7152*linear(g) + 0.0722*linear(b)
}

func machineStatusColor(fg, bg, onDark, onLight color.Color) color.Color {
	// Keep the theme color when the icon has at least 3:1 contrast against the band.
	background := machineStatusLuminance(bg) + 0.05
	if fg != nil {
		foreground := machineStatusLuminance(fg) + 0.05
		if max(foreground, background) >= 3*min(foreground, background) {
			return fg
		}
	}
	// Both fallback shades reach 3:1 at the crossover (0.19 luminance).
	if background < 0.24 {
		return onDark
	}
	return onLight
}

func drawMachineHeader(f *Frame, rect layout.Rect, labelEnd int, group MachineGroup, collapsed, connectionDim bool) (uv.Style, int) {
	p := f.Palette
	var bg, fg, muted color.Color = ansi.IndexedColor(7), ansi.IndexedColor(0), ansi.IndexedColor(8)
	if p.PanelBG != nil && p.Text != nil {
		bg, fg, muted = machineSidebarTint(p.PanelBG, p.Text, 32), p.Text, p.Subtle
	}
	style := uv.Style{Fg: fg, Bg: machineHeaderBackground{bg}, Attrs: uv.AttrBold}
	f.Fill(rect.X, rect.Y, rect.W, 1, " ", style)
	x := rect.X
	remote := group.ID != "local"
	aligned := rect.W >= model.SidebarMinDefault
	statusColumn, labelColumn := machineStatusColumn, 4
	if aligned && labelEnd-rect.X >= 6+ansi.StringWidth(group.Label) {
		statusColumn, labelColumn = 3, 6
	}
	// Keep the compact layout used by narrow sidebar crops.
	if !aligned && (labelEnd-x >= 4 || !remote && labelEnd-x >= 2) {
		x++
	}
	x = f.Text(x, rect.Y, foldGlyph(collapsed), style, labelEnd)
	statusText := group.Status
	if remote {
		glyph := "!"
		var iconColor color.Color
		pending := group.ConnectionPending()
		switch {
		case group.Status == "disconnected":
			glyph, iconColor, statusText = "○", muted, ""
		case group.Status == "online" && !pending:
			glyph, statusText = "●", ""
			iconColor = machineStatusColor(p.Green, bg, ansi.TrueColor(0xb5ed9d), ansi.TrueColor(0x16411b))
		default:
			if pending {
				glyph, statusText = "●", ""
			}
			if pending && connectionDim {
				// Use charcoal where it reaches 3:1, and muted gray on darker bands.
				charcoal := ansi.TrueColor(0x080808)
				iconColor = machineStatusColor(charcoal, bg, ansi.TrueColor(0xb0b0b0), charcoal)
			} else {
				iconColor = machineStatusColor(p.Yellow, bg, ansi.TrueColor(0xffdf83), ansi.TrueColor(0x553100))
			}
		}
		if aligned && labelEnd-rect.X > statusColumn {
			x = rect.X + statusColumn
		} else if labelEnd-x >= 2 {
			x++
		}
		x = f.Text(x, rect.Y, glyph, uv.Style{Fg: iconColor, Bg: style.Bg}, labelEnd)
	}
	labelX := x + 1
	if aligned {
		labelX = rect.X + labelColumn
	}
	label := truncate(group.Label, labelEnd-labelX)
	contentEnd := x
	x = f.Text(labelX, rect.Y, label, style, labelEnd)
	if label != "" {
		contentEnd = x
	}
	if remote && statusText != "" && x+1 < labelEnd {
		contentEnd = f.Text(x+1, rect.Y, truncate(statusText, labelEnd-x-1), uv.Style{Fg: muted, Bg: style.Bg}, labelEnd)
	}
	return style, contentEnd
}

func drawMachineSection(f *Frame, in Input, section model.Section, x, y, width int, guided bool) (button, lane layout.Rect) {
	label := section.Label()
	end := x + width
	foldX := x
	if guided {
		foldX = x - machineGuideWidth + machineStatusColumn
	}
	labelX := foldX + 2
	style := uv.Style{Fg: f.Palette.Dim, Bg: f.Palette.PopupBG}
	if end-labelX >= ansi.StringWidth(label)+6 {
		button = SectionNewRect(x, y, width)
		end = button.X - 1
		f.Text(button.X, y, "[new]", style, x+width)
	}
	if in.DragSection == section {
		style.Fg = f.Palette.Accent
		style.Attrs = uv.AttrBold
		style.Underline = uv.UnderlineSingle
	}
	contentEnd := f.Text(foldX, y, foldGlyph(in.State.CollapsedSections[section]), style, end)
	if label = truncate(label, end-labelX); label != "" {
		contentEnd = f.Text(labelX, y, label, style, end)
	}
	start := contentEnd + 1
	return button, layout.Rect{X: start, Y: y, W: max(0, x+width-start), H: 1}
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
