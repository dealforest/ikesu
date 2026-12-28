package render

import (
	"fmt"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
)

func drawTabBar(f *Frame, s *model.AppState, in Input, out *Output) {
	area := s.TabBarArea()
	ws := s.ActiveWorkspace()
	if area.W <= 0 || ws == nil {
		return
	}
	base := uv.Style{Bg: f.Palette.PopupBG}
	if in.ServerUI {
		base.Fg = f.Palette.Text
	}
	f.Fill(area.X, area.Y, area.W, area.H, " ", base)
	var starts, widths []int
	var labels []string
	total := 0
	for i, t := range ws.Tabs {
		name := t.Name
		if name == "" {
			name = fmt.Sprint(i + 1)
		}
		if t.Zoomed != 0 {
			name += " Z"
		}
		width := max(8, ansi.StringWidth(name)+6)
		labels = append(labels, name)
		starts = append(starts, total)
		widths = append(widths, width)
		total += widths[i]
		if i+1 < len(ws.Tabs) {
			total++
		}
	}
	mouse := in.SidebarConfig.UI.MouseCapture == nil || *in.SidebarConfig.UI.MouseCapture
	buttonWidth := 0
	if mouse {
		buttonWidth = ansi.StringWidth(" + ")
	}
	viewport := max(0, area.W-buttonWidth)
	x := area.X
	if mouse && total > viewport {
		arrowWidth := ansi.StringWidth(" < ")
		viewport = max(0, viewport-2*arrowWidth)
		x += arrowWidth
		out.TabLeftRect = layout.Rect{X: area.X, Y: area.Y, W: arrowWidth, H: 1}
		out.TabRightRect = layout.Rect{X: x + viewport, Y: area.Y, W: arrowWidth, H: 1}
	}
	maxOffset := max(0, total-viewport)
	if len(starts) > 0 {
		maxOffset = max(0, starts[len(starts)-1]-viewport+1)
		for _, start := range starts {
			if start >= maxOffset {
				maxOffset = start
				break
			}
		}
	}
	offset := max(0, min(in.TabScroll, maxOffset))
	if !in.TabScrollManual && ws.ActiveTab >= 0 && ws.ActiveTab < len(starts) {
		offset = min(maxOffset, max(0, starts[ws.ActiveTab]-viewport/2))
	}
	if total <= viewport {
		offset = 0
	}

	if !in.TabScrollManual {
		// Overflow captures keep the left edge on a tab boundary,
		// even when the active tab's trailing padding no longer fits.
		for _, start := range starts {
			if start >= offset {
				offset = start
				break
			}
		}
	}
	out.TabScroll = offset
	out.TabScrollLeft, out.TabScrollRight = offset, offset
	for _, start := range starts {
		if start < offset {
			out.TabScrollLeft = start
		}
		if start > offset && out.TabScrollRight == offset {
			out.TabScrollRight = min(start, maxOffset)
		}
	}
	strip := NewFrame(max(1, total), 1)
	strip.Palette = f.Palette
	strip.Fill(0, 0, total, 1, " ", base)
	for i, t := range ws.Tabs {
		style := uv.Style{Fg: f.Palette.Dim, Bg: f.Palette.Surface, Attrs: uv.AttrFaint}
		if t.Name != "" {
			style.Fg, style.Attrs = f.Palette.Overlay1, 0
		}
		if i == ws.ActiveTab {
			style = uv.Style{Fg: f.Palette.SurfDim, Bg: f.Palette.Accent}
			if in.ServerUI {
				style.Fg = f.Palette.PopupBG
				if style.Fg == nil {
					style.Fg = f.Palette.PanelBG
				}
			}
			if t.Name != "" {
				style.Attrs = uv.AttrBold
			}
		}
		label := "   " + labels[i]
		strip.Fill(starts[i], 0, widths[i], 1, " ", style)
		strip.Text(starts[i], 0, label, style, starts[i]+widths[i])
		// The server computes mouse hits without window-local state. Use two
		// of the three trailing cells so its hits and scroll offsets stay exact.
		// Leave a cell for the ellipsis at either clipped viewport edge.
		icon := starts[i] + widths[i] - 3
		if len(in.BrowserOpenTabs) > 0 && in.BrowserOpenTabs[api.FormatTabID(ws.ID, t.ID)] &&
			icon > offset && icon+2 < offset+viewport {
			strip.Text(icon, 0, browserOpenIcon, style, icon+2)
		}
		g := tabGlyph(t, in)
		if g.Rune == " " {
			g.Rune = "·"
		}
		strip.Text(starts[i]+1, 0, g.Rune, uv.Style{Fg: f.ThemeColor(g.Color), Bg: style.Bg, Attrs: boldIf(g.Bold || i == ws.ActiveTab && t.Name != "")}, starts[i]+widths[i])
		left, right := max(starts[i], offset), min(starts[i]+widths[i], offset+viewport)
		r := layout.Rect{}
		if left < right {
			r = layout.Rect{X: x + left - offset, Y: area.Y, W: right - left, H: area.H}
		}
		out.TabHits = append(out.TabHits, r)
	}
	visible := min(viewport, max(0, total-offset))
	if out.TabRightRect.W > 0 {
		// A gap at the viewport edge belongs to the next tab; the
		// observed frame places the arrow immediately after the chip.
		for _, start := range starts {
			if start == offset+visible && visible > 0 {
				visible--
				break
			}
		}
		out.TabRightRect.X = x + visible
	}
	for n := 0; n < visible; n++ {
		cell := *strip.Cell(offset+n, 0)
		leftClipped := n == 0 && offset > 0
		rightClipped := n == visible-1 && offset+visible < total
		if rightClipped && offset == maxOffset {
			last := len(starts) - 1
			rightClipped = in.ServerUI && starts[last]+ansi.StringWidth("   "+labels[last]) > offset+visible
		}
		if leftClipped || rightClipped {
			cell.Content, cell.Width = "…", 1
			if leftClipped || offset != maxOffset {
				cell.Style.Fg = f.Palette.Dim
			}
		}
		if dst := f.Cell(x+n, area.Y); dst != nil {
			*dst = cell
		}
		if area.H > 1 {
			f.Set(x+n, area.Y+1, " ", cell.Style)
		}
	}
	if out.TabLeftRect.W > 0 {
		for _, arrow := range []struct {
			r       layout.Rect
			text    string
			enabled bool
		}{
			{out.TabLeftRect, " < ", offset > 0}, {out.TabRightRect, " > ", offset < maxOffset},
		} {
			style := uv.Style{Fg: f.Palette.Dim, Bg: f.Palette.Surface, Attrs: uv.AttrFaint}
			if arrow.enabled {
				style.Fg, style.Attrs = f.Palette.Overlay1, 0
			}
			f.Text(arrow.r.X, area.Y, arrow.text, style, min(area.X+area.W, arrow.r.X+arrow.r.W))
		}
		x = out.TabRightRect.X + out.TabRightRect.W
	} else {
		x += visible
	}
	if mouse && x+buttonWidth <= area.X+area.W {
		f.Text(x, area.Y, " + ", uv.Style{Fg: f.Palette.Overlay1, Bg: f.Palette.PopupBG}, x+buttonWidth)
		out.NewTabRect = layout.Rect{X: x, Y: area.Y, W: buttonWidth, H: 1}
	}
}
