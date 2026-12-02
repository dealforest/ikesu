package render

import (
	"image/color"
	"reflect"
	"strings"
	"testing"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
)

func TestSidebarPanelDrawsPluginLinesWithColorsAboveFooter(t *testing.T) {
	s := model.New("/tmp", 120, 40)
	s.SidebarVisible = true
	panel := &SidebarPanel{Sections: []SidebarPanelSection{
		{Key: "usage.30s.sh", Title: "usage", Lines: []SidebarPanelLine{{Text: "CC W  \x1b[38;2;229;72;77m██\x1b[0m│ 40%"}, {Text: "CX W  ----"}}},
		{Key: "tenki.1h.sh", Title: "tenki", Lines: []SidebarPanelLine{{Text: "sunny 18C"}}},
	}, Rules: true}
	area := s.SidebarArea()
	s.SidebarPanelRows = SidebarPanelRows(panel, area.H-5)
	if s.SidebarPanelRows != 9 { // rule, heading, rule, then lines, per section
		t.Fatalf("panel rows = %d", s.SidebarPanelRows)
	}
	f := NewFrame(120, 40)
	drawSidebar(f, s, Input{State: s, SidebarPanel: panel})
	drawSidebarMenu(f, s, false, false)
	fr := SidebarFooter(s)
	lines := []string{}
	for y := fr.Y - 9; y < fr.Y; y++ {
		lines = append(lines, frameLine(f, y))
	}
	text := strings.Join(lines, "\n")
	for _, want := range []string{"▾ usage", "CC W  ██│ 40%", "CX W", "▾ tenki", "sunny 18C"} {
		if !strings.Contains(text, want) {
			t.Fatalf("panel missing %q:\n%s", want, text)
		}
	}
	if strings.Contains(text, "\x1b") || strings.Contains(text, "[38;2") {
		t.Fatalf("escape sequence drawn as text:\n%s", text)
	}
	if c := f.Cell(fr.X+7, fr.Y-6); c == nil || c.Content != "█" || !reflect.DeepEqual(c.Style.Fg, color.RGBA{229, 72, 77, 255}) {
		t.Fatalf("colored cell = %+v", c)
	}
	if !strings.Contains(frameLine(f, s.Rows-1), "[menu]") {
		t.Fatal("footer moved")
	}
	heads := SidebarPanelLayout(s, panel)
	if len(heads) != 2 || heads[0].Rect.Y != fr.Y-8 || heads[1].Rect.Y != fr.Y-3 {
		t.Fatalf("headings = %+v", heads)
	}
	// Each heading sits between two rules.
	for _, y := range []int{fr.Y - 9, fr.Y - 7, fr.Y - 4, fr.Y - 2} {
		if line := strings.TrimSpace(frameLine(f, y)); !strings.HasPrefix(line, "────") {
			t.Fatalf("row %d is not a rule: %q\n%s", y, line, text)
		}
	}
	panel.Sections[0].Collapsed = true
	// A folded section shares its lower rule with the next heading.
	if got := SidebarPanelRows(panel, area.H-5); got != 6 {
		t.Fatalf("collapsed rows = %d", got)
	}
	// A display without the rules keeps the old layout, so both ends agree.
	panel.Rules = false
	if got := SidebarPanelRows(panel, area.H-5); got != 3 {
		t.Fatalf("legacy collapsed rows = %d", got)
	}
	panel.Sections[0].Collapsed = false
	s.SidebarPanelRows = SidebarPanelRows(panel, area.H-5)
	if heads := SidebarPanelLayout(s, panel); s.SidebarPanelRows != 5 || len(heads) != 2 || heads[0].Rect.Y != fr.Y-5 || heads[1].Rect.Y != fr.Y-2 {
		t.Fatalf("legacy rows=%d headings=%+v", s.SidebarPanelRows, heads)
	}
}

// When only one or two rows fit, the first heading stays on screen and clickable.
func TestSidebarPanelKeepsHeadingInTinyHeights(t *testing.T) {
	panel := &SidebarPanel{Rules: true, Sections: []SidebarPanelSection{{Key: "a", Title: "Alpha", Lines: []SidebarPanelLine{{Text: "body"}}}}}
	for _, h := range []int{1, 2, 3} {
		f := NewFrame(40, 10)
		r := layout.Rect{X: 0, Y: 2, W: 30, H: h}
		drawSidebarPanelAt(f, panel, r, false)
		heads := SidebarPanelHeadings(panel, r)
		if len(heads) != 1 {
			t.Fatalf("height %d: headings = %+v", h, heads)
		}
		if line := frameLine(f, heads[0].Rect.Y); !strings.Contains(line, "Alpha") {
			t.Fatalf("height %d: heading row %d = %q", h, heads[0].Rect.Y, line)
		}
		if want := map[int]int{1: 2, 2: 2, 3: 3}[h]; heads[0].Rect.Y != want {
			t.Fatalf("height %d: heading at %d, want %d", h, heads[0].Rect.Y, want)
		}
	}
}

func TestSidebarPanelLeavesHalfForSpaces(t *testing.T) {
	lines := make([]SidebarPanelLine, 30)
	panel := &SidebarPanel{Sections: []SidebarPanelSection{{Key: "plugins", Title: "プラグイン", Lines: lines}}}
	if got := SidebarPanelRows(panel, 20); got != 10 {
		t.Fatalf("rows = %d, want half of 20", got)
	}
}

// 結合文字と ZWJ の絵文字は、書記素ごとに1つのセルへまとめて描く。
func TestPanelTextKeepsGraphemeClusters(t *testing.T) {
	f := NewFrame(20, 1)
	drawANSIText(f, 0, 0, 20, "が👩‍💻x", uv.Style{})
	if c := f.Cell(0, 0); c == nil || c.Content != "が" {
		t.Fatalf("combining mark dropped: %+v", c)
	}
	if c := f.Cell(2, 0); c == nil || c.Content != "👩‍💻" {
		t.Fatalf("zwj emoji split: %+v", c)
	}
	if c := f.Cell(4, 0); c == nil || c.Content != "x" {
		t.Fatalf("width after emoji: %+v", c)
	}
}

func TestSidebarPanelHeadingShowsIntervalBadgeRightAligned(t *testing.T) {
	panel := &SidebarPanel{
		Rules: true,
		Sections: []SidebarPanelSection{
			{Key: "weather.10m.py", Title: "天気 新潟市中央区", Badge: "↻10m", Lines: []SidebarPanelLine{{Text: "晴 18C"}}},
		},
	}

	// Normal width 26: full title + flush-right non-bold dim badge.
	for _, hideRules := range []bool{false, true} {
		f := NewFrame(40, 10)
		r := layout.Rect{X: 0, Y: 1, W: 26, H: 4}
		drawSidebarPanelAt(f, panel, r, hideRules)
		heads := SidebarPanelHeadings(panel, r)
		if len(heads) != 1 {
			t.Fatalf("hideRules=%v headings=%+v", hideRules, heads)
		}
		y := heads[0].Rect.Y
		line := strings.TrimRight(frameLine(f, y), " ")
		if !strings.Contains(line, "▾ 天気 新潟市中央区") || !strings.HasSuffix(line, "↻10m") {
			t.Fatalf("hideRules=%v unexpected heading line: %q", hideRules, line)
		}
		lastCell := f.Cell(25, y)
		if lastCell == nil || lastCell.Content != "m" || lastCell.Style.Attrs != 0 {
			t.Fatalf("hideRules=%v badge trailing cell = %+v", hideRules, lastCell)
		}
		badgeStart := f.Cell(22, y)
		if badgeStart == nil || badgeStart.Content != "↻" || !reflect.DeepEqual(badgeStart.Style.Fg, f.Palette.Dim) {
			t.Fatalf("hideRules=%v badge start cell = %+v", hideRules, badgeStart)
		}
	}

	// Narrow width 16: title truncates cleanly without colliding with flush-right badge.
	fNarrow := NewFrame(40, 10)
	rNarrow := layout.Rect{X: 0, Y: 1, W: 16, H: 4}
	drawSidebarPanelAt(fNarrow, panel, rNarrow, false)
	yNarrow := SidebarPanelHeadings(panel, rNarrow)[0].Rect.Y
	lineNarrow := strings.TrimRight(frameLine(fNarrow, yNarrow), " ")
	if !strings.Contains(lineNarrow, "…") || !strings.HasSuffix(lineNarrow, " ↻10m") || ansi.StringWidth(lineNarrow) != 16 {
		t.Fatalf("narrow width expected truncated title + flush-right badge, got %q", lineNarrow)
	}

	// Ultra-narrow width 10 (< 2+4+1+4=11): omits badge to preserve title space.
	fTiny := NewFrame(40, 10)
	rTiny := layout.Rect{X: 0, Y: 1, W: 10, H: 4}
	drawSidebarPanelAt(fTiny, panel, rTiny, false)
	yTiny := SidebarPanelHeadings(panel, rTiny)[0].Rect.Y
	lineTiny := frameLine(fTiny, yTiny)
	if strings.Contains(lineTiny, "↻") {
		t.Fatalf("ultra-narrow width should hide badge, got %q", lineTiny)
	}
}
