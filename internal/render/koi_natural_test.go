package render

import (
	"regexp"
	"strconv"
	"testing"

	"github.com/kazuph/ikesu/internal/layout"
)

// A pond fish moves by pixel offsets inside a cell. Ghostty 1.4 fits an image into its cell
// span minus that offset, so a span would squeeze the fish by up to one cell and restore it
// at each cell boundary. The sprite already has its box's exact pixel size, so it is placed
// with no span at every offset, and every terminal draws the same pixels.
func TestKoiFishIsPlacedAtNaturalSizeAtEveryOffset(t *testing.T) {
	const cw, ch = 17, 37
	pond := layout.Rect{X: 2, Y: 3, W: 26, H: 20}
	placement := regexp.MustCompile(`\x1b_Ga=p,[^;]*c=(\d+),r=(\d+)[^;]*;`)
	transmit := regexp.MustCompile(`\x1b_Ga=t,[^;]*s=(\d+),v=(\d+)`)
	offsets := map[int]bool{}
	var e Encoder
	for step := 0; step < 2*ch; step++ {
		fish := KoiFish{Agent: KoiAgent{ID: "a", Seed: 1, State: "working"}, Rect: layout.Rect{X: pond.X + 4, Y: pond.Y + 2, W: 10, H: 5},
			Lane: pond, X: float64(pond.X) + 4.4, Y: float64(pond.Y) + 2 + float64(step)/ch, Swimming: true}
		frame := NewFrame(80, 40)
		drawKoiGraphics(frame, KoiScene{Fish: []KoiFish{fish}}, Input{KoiCellW: cw, KoiCellH: ch})
		if len(frame.Graphics) != 1 {
			t.Fatalf("step %d: graphics=%d", step, len(frame.Graphics))
		}
		g := frame.Graphics[0]
		offsets[g.Placement.OffsetY] = true
		// The footprint stays in the model for hit tests and overlap checks.
		if g.Placement.Cols != 10 || g.Placement.Rows != 5 || !g.Natural {
			t.Fatalf("step %d: footprint=%dx%d natural=%t", step, g.Placement.Cols, g.Placement.Rows, g.Natural)
		}
		data := string(e.encodeKoi(frame.Graphics, false))
		if m := transmit.FindStringSubmatch(data); m != nil {
			w, _ := strconv.Atoi(m[1])
			h, _ := strconv.Atoi(m[2])
			if w != 10*cw || h != 5*ch {
				t.Fatalf("sprite is %dx%d pixels, its box is %dx%d", w, h, 10*cw, 5*ch)
			}
		}
		m := placement.FindStringSubmatch(data)
		if m == nil {
			t.Fatalf("step %d: no placement in %q", step, data)
		}
		if m[1] != "0" || m[2] != "0" {
			t.Fatalf("step %d offset=%d: placed with span c=%s r=%s", step, g.Placement.OffsetY, m[1], m[2])
		}
	}
	if len(offsets) < ch {
		t.Fatalf("the fish did not pass through every pixel offset of a cell: %d", len(offsets))
	}
}
