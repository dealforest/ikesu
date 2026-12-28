package render

import (
	"reflect"
	"strings"
	"testing"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/model"
)

func TestBrowserOpenSpaceIndicators(t *testing.T) {
	in := continuousInput(t, true, false)
	in.ServerUI = false
	ws := in.State.Workspaces[0]
	ws.Name, ws.CustomName = strings.Repeat("長", 30), true
	in.JobDots = map[int][]JobDot{0: {{Color: Yellow}}}
	in.BrowserPlaying = map[int]bool{ws.ID: true}
	for _, configured := range []bool{false, true} {
		if configured {
			in.SidebarConfig.UI.Sidebar.Spaces.Rows = [][]config.SidebarToken{{{Token: "state_icon"}, {Token: "workspace"}}}
		}
		for _, open := range []bool{false, true} {
			in.BrowserOpen = map[int]bool{ws.ID: open, ws.ID + 1: true}
			for w := 5; w <= 24; w++ {
				f := NewFrame(w+1, 1)
				drawSidebarRowContent(f, in.State, in, SidebarRow{Kind: RowWorkspace}, 0, 0, w, false, sidebarSpaceNumber{value: 12, width: 2})
				var row strings.Builder
				for x := 0; x < w; x++ {
					c := f.Cell(x, 0)
					if c.Width == 2 && (x+1 >= w || f.Cell(x+1, 0).Width != 0) {
						t.Fatalf("split glyph %q configured=%t w=%d x=%d", c.Content, configured, w, x)
					}
					row.WriteString(c.Content)
				}
				line := row.String()
				if w >= 8 && (!strings.Contains(line, "●") || !strings.Contains(line, "12")) {
					t.Fatalf("lost dot or number: configured=%t w=%d: %q", configured, w, line)
				}
				if w >= 16 && (strings.Contains(line, "🌐") != open || !strings.Contains(line, "🔊")) {
					t.Fatalf("configured=%t open=%t w=%d: %q", configured, open, w, line)
				}
				if w >= 16 && open && !strings.Contains(line, "🌐🔊") {
					t.Fatal(line)
				}
				if strings.TrimSpace(f.Cell(w, 0).Content) != "" {
					t.Fatalf("overflow at %d: %s", w, line)
				}
			}
		}
	}
}

func TestBrowserOpenConfiguredCardHasOneIndicator(t *testing.T) {
	in := continuousInput(t, true, false)
	in.BrowserOpen = map[int]bool{in.State.Workspaces[0].ID: true}
	branch := []config.SidebarToken{{Token: "branch"}}
	name := []config.SidebarToken{{Token: "workspace"}}
	for _, tc := range []struct {
		rows     [][]config.SidebarToken
		density  string
		wantLine int
	}{
		{[][]config.SidebarToken{branch}, "full", 0},
		{[][]config.SidebarToken{branch, branch}, "full", 0},
		{[][]config.SidebarToken{branch, name, name}, "full", 1},
		{[][]config.SidebarToken{branch, name}, "oneline", 0},
	} {
		in.State.WorkspaceDensity = tc.density
		in.SidebarConfig.UI.Sidebar.Spaces.Rows = tc.rows
		rows := WorkspaceCardRows(in.State, in.SidebarConfig, 0)
		f := NewFrame(22, len(rows))
		for y, row := range rows {
			drawSidebarRowContent(f, in.State, in, row, 0, y, 20, false, sidebarSpaceNumber{})
			if got := f.Cell(18, y).Content == "🌐"; got != (y == tc.wantLine) {
				t.Fatalf("rows=%v density=%s y=%d: %q", tc.rows, tc.density, y, frameLine(f, y))
			}
		}
	}
}

func TestBrowserOpenTabKeepsServerHitsAndScroll(t *testing.T) {
	s := testState(100, 28)
	ws := s.ActiveWorkspace()
	ws.TabRef().Name = "資料"
	s.Apply(model.CmdNewTab{Workspace: 0})
	ws.TabRef().Name = "next"
	in := Input{State: s, ServerUI: true, BrowserOpen: map[int]bool{ws.ID: true}}
	space := Compose(in)
	key := api.FormatTabID(ws.ID, ws.Tabs[0].ID)
	in.BrowserOpenTabs = map[string]bool{key: true}
	tab := Compose(in)
	if !reflect.DeepEqual(space.TabHits, tab.TabHits) || len(tab.TabHits) != 2 {
		t.Fatal(tab.TabHits)
	}
	for i, r := range tab.TabHits {
		x := r.X + r.W - 3
		if got := tab.Frame.Cell(x, r.Y).Content == "🌐"; got != (i == 0) || space.Frame.Cell(x, r.Y).Content == "🌐" {
			t.Fatalf("tab %d icon=%v", i, got)
		}
		if i == 0 && (tab.Frame.Cell(x, r.Y).Width != 2 || tab.Frame.Cell(x+1, r.Y).Width != 0) {
			t.Fatal("expected two cells inside the hit")
		}
	}
	for range 12 {
		s.Apply(model.CmdNewTab{Workspace: 0})
		in.BrowserOpenTabs[api.FormatTabID(ws.ID, ws.TabRef().ID)] = true
	}
	in.TabScrollManual = true
	for offset := 0; offset < 50; offset++ {
		in.TabScroll = offset
		server := in
		server.BrowserOpenTabs = nil
		want, got := Compose(server), Compose(in)
		if !reflect.DeepEqual(want.TabHits, got.TabHits) || want.TabScrollRight != got.TabScrollRight || want.TabScrollLeft != got.TabScrollLeft || want.NewTabRect != got.NewTabRect {
			t.Fatalf("changed hit or scroll at %d", offset)
		}
		for _, r := range got.TabHits {
			for x := r.X; x < r.X+r.W; x++ {
				if got.Frame.Cell(x, r.Y).Content == "🌐" && (x+1 >= r.X+r.W || got.Frame.Cell(x+1, r.Y).Width != 0) {
					t.Fatalf("split globe at offset %d, x=%d", offset, x)
				}
			}
		}
	}
}
