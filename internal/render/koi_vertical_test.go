package render

import (
	"math"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/layout"
)

func TestKoiVerticalMotionSmoothAcrossCellSizesAndBackgrounds(t *testing.T) {
	cellSizes := [][2]int{
		{8, 16},
		{10, 20},
		{14, 28},
		{14, 32},
		{16, 32},
		{20, 40},
	}
	backgrounds := []struct {
		name        string
		transparent bool
	}{
		{name: "transparent", transparent: true},
		{name: "opaque", transparent: false},
	}
	states := []string{"working", "idle", "done"}

	for _, bg := range backgrounds {
		for _, state := range states {
			for _, sz := range cellSizes {
				cw, ch := sz[0], sz[1]
				in := koiFixture(t, 1)
				in.State.Cols, in.State.Rows = 160, 62
				in.Panes[1].Status.Key = state
				in.KoiKitty = true
				in.KoiCellW, in.KoiCellH = cw, ch
				if bg.transparent {
					in.SidebarConfig.UI.TransparentSidebarCards = true
					in.SidebarConfig.Theme.Custom = map[string]string{"panel_bg": "transparent"}
				} else {
					in.SidebarConfig.UI.OpaqueBackground = true
					in.SidebarConfig.UI.TransparentSidebarCards = false
					in.SidebarConfig.Theme.Custom = map[string]string{"panel_bg": "#181825"}
				}

				var clock KoiAnimation
				now := time.Unix(100, 0)
				clock.Apply(&in, nil, now, 15*time.Second)
				frame := Compose(in).Frame
				scene := frame.KoiScene
				clock.AcceptFrame(scene)

				for tick := 1; tick <= 160 && clock.motion["local:1"].Entering; tick++ {
					now = now.Add(KoiInterval)
					clock.Apply(&in, nil, now, 15*time.Second)
					frame = AnimateKoi(scene, in)
					scene = frame.KoiScene
					clock.AcceptFrame(scene)
				}
				if clock.motion["local:1"].Entering {
					t.Fatalf("%s/%s/%dx%d: fish did not finish entering", bg.name, state, cw, ch)
				}

				normalSpeed := 1 / KoiFreeDotInterval.Seconds()
				prevY, prevX := -1, -1
				prevFishY := scene.Fish[0].Y
				prevFishX := scene.Fish[0].X
				zeroRunWhenFast := 0

				for tick := 1; tick <= 400; tick++ {
					now = now.Add(KoiInterval)
					clock.Apply(&in, nil, now, 15*time.Second)
					frame = AnimateKoi(scene, in)
					scene = frame.KoiScene
					clock.AcceptFrame(scene)
					if len(scene.Fish) != 1 {
						t.Fatalf("%s/%s/%dx%d tick=%d: fish count=%d", bg.name, state, cw, ch, tick, len(scene.Fish))
					}
					trueDY := (scene.Fish[0].Y - prevFishY) * float64(ch)
					trueDX := (scene.Fish[0].X - prevFishX) * float64(cw)
					prevFishY = scene.Fish[0].Y
					prevFishX = scene.Fish[0].X

					var pondG *Graphic
					for i := range frame.Graphics {
						if frame.Graphics[i].Pane == koiPondPane {
							pondG = &frame.Graphics[i]
							break
						}
					}
					if pondG == nil {
						t.Fatalf("%s/%s/%dx%d tick=%d: missing pond graphic", bg.name, state, cw, ch, tick)
					}
					p := pondG.Placement
					if p.OffsetX < 0 || p.OffsetX >= cw || p.OffsetY < 0 || p.OffsetY >= ch {
						t.Fatalf("%s/%s/%dx%d tick=%d: offset out of cell bounds (%d,%d)", bg.name, state, cw, ch, tick, p.OffsetX, p.OffsetY)
					}
					if !pondG.Source.Empty() {
						t.Fatalf("%s/%s/%dx%d tick=%d: unexpected crop during free swim: %v", bg.name, state, cw, ch, tick, pondG.Source)
					}

					px := p.X*cw + p.OffsetX
					py := p.Y*ch + p.OffsetY
					if prevY >= 0 {
						dy := py - prevY
						dx := px - prevX
						if math.Abs(float64(dy)-trueDY) > 1.0+1e-9 {
							t.Fatalf("%s/%s/%dx%d tick=%d: vertical quantization error dy=%d trueDY=%.2f", bg.name, state, cw, ch, tick, dy, trueDY)
						}
						if math.Abs(float64(dx)-trueDX) > 1.0+1e-9 {
							t.Fatalf("%s/%s/%dx%d tick=%d: horizontal quantization error dx=%d trueDX=%.2f", bg.name, state, cw, ch, tick, dx, trueDX)
						}
						if math.Abs(trueDY) >= 1.0 {
							if dy == 0 {
								zeroRunWhenFast++
								t.Fatalf("%s/%s/%dx%d tick=%d: stalled (dy=0) while trueDY=%.2f", bg.name, state, cw, ch, tick, trueDY)
							}
						}
						if (state == "idle" || state == "done") && clock.motion["local:1"].Speed <= normalSpeed*0.18+1e-6 {
							if dy < -1 || dy > 1 {
								t.Fatalf("%s/%s/%dx%d tick=%d: resting fish jumped %dpx", bg.name, state, cw, ch, tick, dy)
							}
						}
					}
					prevY = py
					prevX = px
				}
				if zeroRunWhenFast > 0 {
					t.Fatalf("%s/%s/%dx%d: zeroRunWhenFast=%d", bg.name, state, cw, ch, zeroRunWhenFast)
				}
			}
		}
	}
}

func TestKoiPondBottomBoundaryNoCropAcrossCellSizes(t *testing.T) {
	for _, sz := range [][2]int{{8, 16}, {10, 20}, {14, 28}, {14, 32}, {16, 32}, {20, 40}} {
		cw, ch := sz[0], sz[1]
		for pondH := 45; pondH <= 50; pondH++ {
			lane := layout.Rect{X: 130, Y: 0, W: 29, H: pondH}
			fish := KoiFish{
				Agent: KoiAgent{ID: "local:1", State: "working"},
				Rect:  layout.Rect{X: 149, Y: pondH - 5, W: 10, H: 5},
				Lane:  lane,
				X:     float64(lane.X + lane.W - 10),
				Y:     float64(lane.Y + lane.H - 5),
			}
			f := NewFrame(160, pondH+2)
			drawKoiGraphics(f, KoiScene{Pond: lane, Fish: []KoiFish{fish}}, Input{KoiKitty: true, KoiCellW: cw, KoiCellH: ch})
			if len(f.Graphics) != 1 {
				t.Fatalf("cell=%dx%d pondH=%d: graphics=%d", cw, ch, pondH, len(f.Graphics))
			}
			if !f.Graphics[0].Source.Empty() {
				t.Fatalf("cell=%dx%d pondH=%d: extreme edge cropped %v", cw, ch, pondH, f.Graphics[0].Source)
			}
		}
	}
}

func TestKoiVerticalOctantsMoveAcrossBackgrounds(t *testing.T) {
	octantMaskByRune := make(map[string]int, 255)
	for mask := 1; mask < len(octantRunes); mask++ {
		if octantRunes[mask] != 0 {
			octantMaskByRune[string(octantRunes[mask])] = mask
		}
	}
	for _, transparent := range []bool{true, false} {
		in := koiFixture(t, 1)
		in.State.Cols, in.State.Rows = 160, 62
		in.Panes[1].Status.Key = "working"
		in.KoiKitty = false
		if transparent {
			in.SidebarConfig.UI.TransparentSidebarCards = true
			in.SidebarConfig.Theme.Custom = map[string]string{"panel_bg": "transparent"}
		} else {
			in.SidebarConfig.UI.OpaqueBackground = true
			in.SidebarConfig.UI.TransparentSidebarCards = false
			in.SidebarConfig.Theme.Custom = map[string]string{"panel_bg": "#181825"}
		}
		plainIn := in
		plainIn.Koi = false
		plain := Compose(plainIn)

		var clock KoiAnimation
		now := time.Unix(100, 0)
		moved := 0
		movedDots := 0
		sawColors := false
		var prevY float64
		var prevDotY float64
		hasPrevDotY := false
		for tick := 0; tick <= 60; tick++ {
			clock.Apply(&in, nil, now.Add(time.Duration(tick)*KoiInterval), 15*time.Second)
			out := Compose(in)
			clock.AcceptFrame(out.Frame.KoiScene)
			if len(out.Frame.KoiScene.Fish) != 1 {
				t.Fatalf("transparent=%t tick=%d: missing octant fish", transparent, tick)
			}
			y := out.Frame.KoiScene.Fish[0].Y
			if tick > 0 && math.Abs(y-prevY) > 0 {
				moved++
			}
			prevY = y

			sumY := 0.0
			dots := 0
			for cy := 0; cy < in.State.Rows; cy++ {
				for cx := 0; cx < in.State.Cols; cx++ {
					cell := out.Frame.Cell(cx, cy)
					mask, ok := octantMaskByRune[cell.Content]
					if !ok || cell == plain.Frame.Cell(cx, cy) || cell.Style.Fg == nil {
						continue
					}
					if transparent && cell.Style.Bg != nil {
						t.Fatalf("transparent=%t tick=%d (%d,%d): octant cell got non-nil bg %v", transparent, tick, cx, cy, cell.Style.Bg)
					}
					if !transparent && cell.Style.Bg == nil {
						t.Fatalf("transparent=%t tick=%d (%d,%d): opaque octant cell missing bg", transparent, tick, cx, cy)
					}
					sawColors = true
					for bit := 0; bit < 8; bit++ {
						if mask&(1<<bit) != 0 {
							sumY += float64(cy*4 + bit/2)
							dots++
						}
					}
				}
			}
			if dots == 0 {
				t.Fatalf("transparent=%t tick=%d: no rendered octant cells with ink color", transparent, tick)
			}
			dotY := sumY / float64(dots)
			if hasPrevDotY && math.Abs(dotY-prevDotY) > 1e-6 {
				movedDots++
			}
			prevDotY = dotY
			hasPrevDotY = true
		}
		if moved == 0 {
			t.Fatalf("transparent=%t: octant fish did not move vertically", transparent)
		}
		if !sawColors || movedDots == 0 {
			t.Fatalf("transparent=%t: rendered octant cells did not move vertically (sawColors=%t movedDots=%d)", transparent, sawColors, movedDots)
		}
	}
}
