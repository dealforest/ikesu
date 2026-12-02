package render

import (
	"strings"
	"testing"

	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
)

func TestBlockedPaneUsesRedBorderAndBellInTitle(t *testing.T) {
	s := testState(100, 30)
	s.PaneBorders = true
	s.SidebarVisible = false
	tab := s.ActiveWorkspace().TabRef()
	p1 := tab.Layout.Focused()
	s.Apply(model.CmdSplitFocused{Dir: layout.Vertical})
	p2 := tab.Layout.Focused()
	tab.Layout.Focus(p1)

	in := Input{
		State: s,
		Panes: map[int]*PaneSnap{
			p1: {Label: "claude", Status: StatusGlyph{Key: "idle"}},
			p2: {Label: "agy", Status: StatusGlyph{Key: "blocked"}},
		},
	}
	out := Compose(in)
	f := out.Frame

	rects := s.DisplayPaneRects()
	var normalRect, blockedRect layout.PaneRect
	for _, r := range rects {
		if r.ID == p1 {
			normalRect = r
		}
		if r.ID == p2 {
			blockedRect = r
		}
	}

	// Focused idle pane keeps accent border; unfocused blocked pane gets red border.
	if got := f.Cell(normalRect.Rect.X, normalRect.Rect.Y).Style.Fg; got != f.Palette.Accent {
		t.Fatalf("focused idle pane border fg = %v, want Accent %v", got, f.Palette.Accent)
	}
	if got := f.Cell(blockedRect.Rect.X, blockedRect.Rect.Y).Style.Fg; got != f.Palette.Red {
		t.Fatalf("blocked pane border fg = %v, want Red %v", got, f.Palette.Red)
	}

	// Title row of blocked pane has bell before "%<id>"; idle pane does not.
	rowText := func(r layout.Rect) string {
		var b strings.Builder
		for x := r.X; x < r.X+r.W; x++ {
			if c := f.Cell(x, r.Y); c != nil && c.Content != "" {
				b.WriteString(c.Content)
			}
		}
		return b.String()
	}
	blockedHeader := rowText(blockedRect.Rect)
	if !strings.Contains(blockedHeader, "🔔 %") {
		t.Fatalf("blocked pane header missing bell before %%id: %q", blockedHeader)
	}
	normalHeader := rowText(normalRect.Rect)
	if strings.Contains(normalHeader, "🔔") {
		t.Fatalf("idle pane header unexpectedly has bell: %q", normalHeader)
	}

	// Dead pane never uses red border or bell even if status was blocked.
	deadSnap := &PaneSnap{Label: "agy", Dead: true, Status: StatusGlyph{Key: "blocked"}}
	if got := paneTitle(blockedRect, deadSnap, tab); strings.Contains(got, "🔔") {
		t.Fatalf("dead pane title unexpectedly has bell: %q", got)
	}

	// Zoomed blocked pane places bell before "%<id>" after "ZOOM ".
	zoomTab := &model.Tab{Zoomed: model.PaneID(p2)}
	if got := paneTitle(blockedRect, in.Panes[p2], zoomTab); !strings.HasPrefix(got, "ZOOM 🔔 %") {
		t.Fatalf("zoomed blocked pane title = %q, want prefix %q", got, "ZOOM 🔔 %")
	}

	// Gapless mode (PaneGaps=false) preserves red border on both outer edges and shared divider.
	s.PaneGaps = false
	gaplessOut := Compose(in)
	gf := gaplessOut.Frame
	for _, r := range s.DisplayPaneRects() {
		if r.ID != p2 {
			continue
		}
		// Shared left divider and outer bottom-right corner of blocked pane must stay Red.
		if got := gf.Cell(r.Rect.X, r.Rect.Y+r.Rect.H/2).Style.Fg; got != gf.Palette.Red {
			t.Fatalf("gapless blocked pane shared divider fg = %v, want Red %v", got, gf.Palette.Red)
		}
		if got := gf.Cell(r.Rect.X+r.Rect.W-1, r.Rect.Y+r.Rect.H-1).Style.Fg; got != gf.Palette.Red {
			t.Fatalf("gapless blocked pane outer corner fg = %v, want Red %v", got, gf.Palette.Red)
		}
	}
}
