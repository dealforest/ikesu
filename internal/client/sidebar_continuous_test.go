package client

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/teststate"
)

// Walks the left sidebar's upper widths using two real servers and PTYs.
func TestSidebarContinuousTwoServersEveryCellLeftUpperWidths(t *testing.T) {
	if teststate.RunIsolatedParallel(t) {
		return
	}
	sidebarContinuousTwoServersEveryCell(t, false, true)
}

// Walks the left sidebar's lower widths using two real servers and PTYs.
func TestSidebarContinuousTwoServersEveryCellLeftLowerWidths(t *testing.T) {
	if teststate.RunIsolatedParallel(t) {
		return
	}
	sidebarContinuousTwoServersEveryCell(t, false, false)
}

// Walks the right sidebar's upper widths using two real servers and PTYs.
func TestSidebarContinuousTwoServersEveryCellRightUpperWidths(t *testing.T) {
	if teststate.RunIsolatedParallel(t) {
		return
	}
	sidebarContinuousTwoServersEveryCell(t, true, true)
}

// Walks the right sidebar's lower widths using two real servers and PTYs.
func TestSidebarContinuousTwoServersEveryCellRightLowerWidths(t *testing.T) {
	if teststate.RunIsolatedParallel(t) {
		return
	}
	sidebarContinuousTwoServersEveryCell(t, true, false)
}

func sidebarContinuousTwoServersEveryCell(t *testing.T, right, upperHalf bool) {
	evidenceDir := os.Getenv("SIDEBAR_CONTINUOUS_EVIDENCE")
	if evidenceDir != "" {
		if err := os.MkdirAll(evidenceDir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	h := newRightMachineHarness(t)
	m := h.m
	m.settings.config.UI.MachineSidebarStyle = "bands"
	h.modes(0, 0, 240, 60)
	type row struct {
		Machine       string
		Right, Header bool
		Row           render.SidebarRow
		Y             int
	}
	type record struct {
		Side  string
		Width int
		Rows  []row
	}
	var records []record
	rows := func() []row {
		var result []row
		for _, hit := range m.sidebar.Hits {
			if !hit.New {
				result = append(result, row{hit.Machine, hit.Right, hit.Header, hit.Row, hit.Rect.Y})
			}
		}
		return result
	}
	paint := func() {
		m.outputFence.Accept([]byte("\x1b[0n"))
		if err := m.paint(); err != nil {
			t.Fatal(err)
		}
	}
	drag := func(right bool, w int) {
		s := m.endpoints[m.active].snapshot.State
		start, target := s.SidebarArea().W-1, w-1
		if right {
			start = s.RightSidebarArea().X
			target = m.size.Cols - w
		}
		for _, raw := range []string{fmt.Sprintf("\x1b[<0;%d;6M", start+1), fmt.Sprintf("\x1b[<32;%d;6M", target+1), fmt.Sprintf("\x1b[<0;%d;6m", target+1)} {
			if err := m.input(mouseEvent(t, raw)); err != nil {
				t.Fatal(err)
			}
		}
		h.until(fmt.Sprintf("continuous drag right=%t width=%d start=%d target=%d beforeL=%d beforeR=%d pixel=%t", right, w, start, target, s.SidebarArea().W, s.RightSidebarArea().W, m.mouse.pixel), func() bool {
			return sidebarDragSettled(m, right, w)
		})
		paint()
	}
	h.modes(0, 0, 240, 60)
	paint()
	expected := rows()
	side := "left"
	if right {
		side = "right"
	}
	_, upper, _ := m.endpoints[m.active].snapshot.State.SidebarBounds()
	const smallestWidth = 2
	middle := smallestWidth + (upper-smallestWidth)/2
	firstWidth, lastWidth, half := upper, smallestWidth, "lower"
	if upperHalf {
		lastWidth, half = middle+1, "upper"
	} else {
		firstWidth = middle
		if middle < upper {
			// Enter the lower range with the same one-column drag as the full sweep.
			drag(right, middle+1)
		}
	}
	for width := firstWidth; width >= lastWidth; width-- {
		drag(right, width)
		got := rows()
		if !reflect.DeepEqual(got, expected) {
			t.Fatalf("side=%s width=%d changes endpoint/row/order/Y\ngot=%+v\nwant=%+v", side, width, got, expected)
		}
		in := m.koiInput
		f := render.ComposeClient(in, &m.sidebar, "test", false).Frame
		for _, hit := range m.sidebar.Hits {
			if hit.Right != right || hit.New || hit.Header || hit.Rule { // a rule has no row to compare
				continue
			}
			glyph := ""
			snap := m.endpoints[hit.Machine].snapshot
			switch hit.Row.Kind {
			case render.RowWorkspace:
				glyph = snap.Panes[snap.State.Workspaces[hit.Row.Ws].TabRef().Layout.Focused()].Status.Rune
			case render.RowAgent:
				if hit.Row.Line == 0 {
					glyph = snap.Panes[hit.Row.Pane].Status.Rune
				}
			case render.RowJob:
				glyph = "●"
			}
			x := hit.Rect.X + min(1, width-2)
			if right {
				// The right divider precedes the content columns. Grouped
				// rows use column 3 from width 19 and retain the compact
				// layout at smaller widths (column 2, clipped to fit).
				column := 2
				if width > model.SidebarMinDefault {
					column = 3
				}
				x = in.State.RightSidebarArea().X + min(column, width-1)
			}
			if glyph != "" && f.Cell(x, hit.Rect.Y).Content != glyph {
				t.Fatalf("side=%s width=%d machine=%s row=%+v Y=%d status=%q want=%q", side, width, hit.Machine, hit.Row, hit.Rect.Y, f.Cell(x, hit.Rect.Y).Content, glyph)
			}
		}
		records = append(records, record{side, width, got})
		if evidenceDir != "" && (width == 2 || width == 3 || width == 4 || width == 5 || width == 10 || width == 17 || width == 26) {
			b, _ := json.Marshal(f)
			if err := os.WriteFile(filepath.Join(evidenceDir, fmt.Sprintf("servers-%s-width%d.json", side, width)), b, 0600); err != nil {
				t.Fatal(err)
			}
		}
	}
	if evidenceDir != "" {
		b, _ := json.MarshalIndent(records, "", "  ")
		if err := os.WriteFile(filepath.Join(evidenceDir, fmt.Sprintf("servers-rows-%s-%s.json", side, half)), b, 0600); err != nil {
			t.Fatal(err)
		}
	}
	t.Logf("PASS %d widths from real endpoint snapshots: all machine/workspace/pane row identities, Y/order and %s state cells (widths %d..%d)", len(records), side, firstWidth, lastWidth)
}
