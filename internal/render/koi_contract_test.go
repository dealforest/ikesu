package render

import (
	"bytes"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"reflect"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/teststate"
)

func TestKoiCapacityReservesRotationArea(t *testing.T) {
	for _, tc := range []struct{ n, w, h, want int }{{0, 30, 3, 0}, {1, 30, 3, 0}, {4, 30, 3, 0}, {5, 30, 10, 1}, {30, 30, 10, 1}, {60, 30, 10, 1}, {30, 11, 10, 0}} {
		if got := KoiCount(tc.n, tc.w, tc.h); got != tc.want {
			t.Errorf("agents=%d pond=%dx%d count=%d want=%d", tc.n, tc.w, tc.h, got, tc.want)
		}
	}
}

func koiFixture(t *testing.T, n int) Input {
	t.Helper()
	in := continuousInput(t, true, false)
	in.State.Cols, in.State.Rows = 160, 100
	in.State.SidebarVisible = true
	in.State.SidebarSize = 26
	in.State.RightSidebarSize = 30
	in.State.RightSidebarMode = ""
	in.Panes = map[int]*PaneSnap{}
	for i := 1; i <= n; i++ {
		in.Panes[i] = &PaneSnap{Agent: "codex", Status: StatusGlyph{Key: "idle"}}
	}
	in.Koi = true
	enabled := true
	in.SidebarConfig.UI.Koi = &enabled
	return in
}

func TestKoiTotalsPriorityAndNonIntersection(t *testing.T) {
	for _, n := range []int{0, 1, 4, 5, 30, 60} {
		for _, height := range []int{3, 10} {
			in := koiFixture(t, n)
			if n > 0 {
				in.Panes[n].Status.Key = "blocked"
			}
			agents := KoiAgentsFor(in, nil)
			if len(agents) != n {
				t.Fatal("lost agent", n, len(agents))
			}
			if n > 0 && agents[0].State != "blocked" {
				t.Fatal("blocked fish thinned out")
			}
			capacity := KoiCount(n, 30, height)
			for tick := 0; tick < 400; tick++ {
				var prev KoiFish
				for i := 0; i < capacity; i++ {
					fish := koiPose(agents[i], layout.Rect{X: 1, Y: 2 + i*3, W: 30, H: 2}, 10, float64(tick)/20)
					if fish.X < 1 || fish.X+float64(fish.Rect.W) > 31 || fish.Y+float64(fish.Rect.H) > float64(2+height) {
						t.Fatal("outside pond", fish)
					}
					if i > 0 && prev.Y+float64(prev.Rect.H) >= fish.Y {
						t.Fatal("intersecting fish", prev, fish)
					}
					prev = fish
				}
			}
			in.AgentScroll = 30
			in.State.Rows = 45
			if !reflect.DeepEqual(agents, KoiAgentsFor(in, nil)) {
				t.Fatal("viewport changed agent population")
			}
		}
	}
}

func TestKoiNonDecorationCellsAndHitsRemainIdentical(t *testing.T) {
	if teststate.RunIsolatedParallel(t) {
		return
	}
	for width := 2; width <= 30; width++ {
		t.Run("width="+strconv.Itoa(width), func(t *testing.T) {
			t.Parallel()
			for _, server := range []bool{false, true} {
				for _, transparent := range []bool{false, true} {
					for _, multi := range []bool{false, true} {
						in := koiFixture(t, 2)
						in.ServerUI = server
						in.SidebarConfig.UI.TransparentSidebarCards = transparent
						in.State.SidebarMin = 1
						in.State.SidebarVisible = true
						in.State.SidebarSize = width
						in.State.RightSidebarSize = width
						in.State.Workspaces[0].Name = "鯉🐈é"
						in.Panes[1].Status.Key = "working"
						selected := 0
						in.SelectedWorkspace = &selected
						var groups *MachineSidebar
						if multi {
							remote := in
							groups = &MachineSidebar{Groups: []MachineGroup{{ID: "local", Input: &in}, {ID: "remote", Input: &remote}}, Active: "local"}
						}
						in.Koi = false
						plain := ComposeMachines(in, groups)
						var hits []MachineHit
						if groups != nil {
							hits = append(hits, groups.Hits...)
						}
						in.Koi = true
						out := ComposeMachines(in, groups)
						if groups != nil && !reflect.DeepEqual(hits, groups.Hits) {
							t.Fatal("hit targets changed")
						}
						scene := KoiSceneFor(in, groups)
						decorated := func(x, y int) bool {
							if len(scene.Fish) > 0 && x >= scene.Pond.X && x < scene.Pond.X+scene.Pond.W && y >= scene.Pond.Y && y < scene.Pond.Y+scene.Pond.H {
								return true
							}
							for _, fish := range scene.Mini {
								r := fish.Rect
								if x >= r.X && x < r.X+r.W && y == r.Y {
									return true
								}
							}
							return false
						}
						for y := 0; y < out.Frame.H; y++ {
							for x := 0; x < out.Frame.W; x++ {
								if !decorated(x, y) && !reflect.DeepEqual(out.Frame.Cell(x, y), plain.Frame.Cell(x, y)) {
									t.Fatalf("cell changed width=%d server=%t transparent=%t multi=%t at %d,%d", width, server, transparent, multi, x, y)
								}
								before := plain.Frame.Cell(x, y)
								if before.Content != " " || before.Width != 1 {
									if !reflect.DeepEqual(before, out.Frame.Cell(x, y)) {
										t.Fatal("text or wide cell overwritten", x, y)
									}
								}
							}
						}
						off := false
						in.SidebarConfig.UI.Koi = &off
						disabled := ComposeMachines(in, groups)
						if !reflect.DeepEqual(disabled.Frame.Cells, plain.Frame.Cells) || len(disabled.Frame.Graphics) != 0 || disabled.Frame.KoiActive {
							t.Fatal("off differs from plain")
						}
					}
				}
			}
		})
	}
}

func TestKoiKittyUploadsOnlyOnceAndOverlaysClear(t *testing.T) {
	if teststate.RunIsolatedParallel(t) {
		return
	}
	in := koiFixture(t, 4)
	in.KoiKitty = true
	in.KoiCellW, in.KoiCellH = 8, 16
	var encoder Encoder
	var first, subsequent int
	uploaded := map[string]bool{}
	uploadIDs := regexp.MustCompile("\x1b_Ga=t,[^;]*,i=([0-9]+),")
	for tick := 0; tick < 20; tick++ {
		in.KoiTime = float64(tick) / 20
		out := Compose(in)
		bytes := encoder.Frame(out.Frame, 0, 0, false)
		if tick == 0 {
			first = len(bytes)
			if !strings.Contains(string(bytes), "a=t,") {
				t.Fatal("no upload")
			}
		} else {
			subsequent += len(bytes)

		}
		for _, match := range uploadIDs.FindAllSubmatch(bytes, -1) {
			id := string(match[1])
			if uploaded[id] {
				t.Fatal("retained image uploaded twice", id)
			}
			uploaded[id] = true
		}
		if len(out.Frame.Graphics) < 2 {
			t.Fatal("fish missing")
		}
	}
	t.Logf("kitty first=%d bytes subsequent19=%d bytes mean=%.1f", first, subsequent, float64(subsequent)/19)
	in.Menu = &Menu{X: 0, Y: 0, Items: []MenuItem{{Label: "test"}}}
	out := Compose(in)
	if out.Frame.KoiActive || len(out.Frame.Graphics) != 0 {
		t.Fatal("overlay retained koi")
	}
	if b := encoder.Frame(out.Frame, 0, 0, false); !strings.Contains(string(b), "a=d,") {
		t.Fatal("no image cleanup")
	}
}

func TestKoiStateFramesAndOctantPositions(t *testing.T) {
	for mask, cp := range map[int]rune{1: 0x1cea8, 4: 0x1cd00, 15: 0x2580, 85: 0x258c, 170: 0x2590, 255: 0x2588} {
		if octantRunes[mask] != cp {
			t.Fatal("Unicode mapping", mask)
		}
	}
	normal := KoiSprite(0, 0, 0, 80, 32)
	mouth := KoiSprite(5, 0, 0, 80, 32)
	glow := KoiSprite(10, 0, 0, 80, 32)
	if bytes.Equal(normal.Pix, mouth.Pix) || bytes.Equal(normal.Pix, glow.Pix) {
		t.Fatal("state not visible")
	}
	in := koiFixture(t, 1)
	in.State.Workspaces[0].Section = model.SectionWork
	in.Panes[1].Status.Key = "working"
	scene := KoiSceneFor(in, nil)
	if len(scene.Mini) == 0 {
		t.Fatal("working workspace has no mini")
	}
	in.Panes[1].Status.Key = "blocked"
	if len(KoiSceneFor(in, nil).Mini) != 0 {
		t.Fatal("blocked workspace has mini")
	}
}

func TestKoiCompletionUsesProvidedFossilExpiry(t *testing.T) {
	in := koiFixture(t, 1)
	in.Panes[1].Status.Key = "done"
	now := time.Date(2026, 10, 27, 0, 0, 0, 0, time.UTC)
	var animation KoiAnimation
	animation.Apply(&in, nil, now, 15*time.Second)
	if !in.KoiGlow["local:1"] {
		t.Fatal("completion did not glow")
	}
	animation.Apply(&in, nil, now.Add(15*time.Second-time.Nanosecond), 15*time.Second)
	if !in.KoiGlow["local:1"] {
		t.Fatal("glow ended early")
	}
	animation.Apply(&in, nil, now.Add(15*time.Second), 15*time.Second)
	if in.KoiGlow["local:1"] {
		t.Fatal("glow exceeds fossil expiry")
	}
	in.Panes[1].Status.Key = "working"
	animation.Apply(&in, nil, now.Add(16*time.Second), 15*time.Second)
	in.Panes[1].Status.Key = "done"
	animation.Apply(&in, nil, now.Add(17*time.Second), 15*time.Second)
	if !in.KoiGlow["local:1"] {
		t.Fatal("second completion did not glow")
	}
}

func TestKoiPixelPaletteAndIntegerEnlargement(t *testing.T) {
	if teststate.RunIsolatedParallel(t) {
		return
	}
	for variety := 0; variety < len(KoiPatterns)*3; variety++ {
		for direction := 0; direction < 2; direction++ {
			for wag := 0; wag < 8; wag++ {
				for _, size := range []image.Point{{40, 16}, {24, 8}} {
					small := KoiPixelSprite(variety, direction, wag, size.X, size.Y)
					large := KoiSprite(variety, direction, wag, size.X*2, size.Y*2)
					colors := map[color.RGBA]bool{}
					for y := 0; y < size.Y; y++ {
						for x := 0; x < size.X; x++ {
							c := small.RGBAAt(x, y)
							if c.A != 0 {
								colors[c] = true
								if c.A != 255 {
									t.Fatal("translucent pixel")
								}
							}
							for dy := 0; dy < 2; dy++ {
								for dx := 0; dx < 2; dx++ {
									if large.RGBAAt(x*2+dx, y*2+dy) != c {
										t.Fatal("interpolated enlargement", variety, size, x, y)
									}
								}
							}
						}
					}
					if len(colors) > 8 {
						t.Fatal("palette exceeds eight colors", len(colors))
					}
				}
			}
		}
	}
}

func TestKoiFinalMachineOutputAndAllThemes(t *testing.T) {
	if teststate.RunIsolatedParallel(t) {
		return
	}
	for _, theme := range config.ThemeNames {
		for _, server := range []bool{false, true} {
			for _, transparent := range []bool{false, true} {
				in := koiFixture(t, 2)
				in.SidebarConfig.UI.MachineSidebarStyle = "bands"
				in.ServerUI = server
				in.SidebarConfig.Theme.Name = theme
				in.SidebarConfig.UI.TransparentSidebarCards = transparent
				in.KoiTime = 5
				in.State.Workspaces[0].Name = "鯉"
				in.State.Workspaces[0].Section = model.SectionWork
				in.Panes[1].Status.Key = "working"
				other := in
				machines := &MachineSidebar{Active: "local", Groups: []MachineGroup{
					{ID: "local", Input: &in},
					{ID: "remote", Status: "reconnecting", Input: &other},
				}}
				in.Koi = false
				plain := ComposeMachines(in, machines)
				var button layout.Rect
				for _, hit := range machines.Hits {
					if hit.Machine == "remote" && hit.Disconnect {
						button = hit.Rect
						break
					}
				}
				if button.W == 0 {
					t.Fatal("missing disconnect button")
				}
				in.Koi = true
				scene := KoiSceneFor(in, machines)
				if len(scene.Fish) != 4 || len(scene.Mini) != 4 {
					t.Fatalf("missing fish %s %t %t pond=%d mini=%d", theme, server, transparent, len(scene.Fish), len(scene.Mini))
				}
				painted := ComposeMachines(in, machines)
				for _, hit := range machines.Hits {
					if !hit.Header {
						continue
					}
					y := hit.Rect.Y
					for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
						before, after := plain.Frame.Cell(x, y), painted.Frame.Cell(x, y)
						if hit.Right {
							if (before.Content != " " || before.Width != 1) && *before != *after {
								t.Fatalf("octants changed right heading text at %d,%d", x, y)
							}
							continue
						}
						if before.Style.Bg != after.Style.Bg {
							t.Fatalf("octants changed the machine band background at %d,%d", x, y)
						}
						lane := hit.koiLane
						if (x < lane.X || x >= lane.X+lane.W) && *before != *after {
							t.Fatalf("octants overlap protected machine band cells at %d,%d", x, y)
						}
					}
				}
				for _, mini := range scene.Mini {
					changed := 0
					for x := mini.Rect.X; x < mini.Rect.X+mini.Rect.W; x++ {
						if !reflect.DeepEqual(plain.Frame.Cell(x, mini.Rect.Y), painted.Frame.Cell(x, mini.Rect.Y)) {
							changed++
						}
					}
					if changed == 0 {
						t.Fatal("machine mini erased", theme, server, transparent)
					}
					if mini.Lane.Y == button.Y && mini.Lane.X+mini.Lane.W != button.X+button.W {
						t.Fatal("machine mini lane does not reach across disconnect button", mini.Lane, button)
					}
				}
				pondChanged := 0
				for y := scene.Pond.Y; y < scene.Pond.Y+scene.Pond.H; y++ {
					for x := scene.Pond.X; x < scene.Pond.X+scene.Pond.W; x++ {
						if !reflect.DeepEqual(plain.Frame.Cell(x, y), painted.Frame.Cell(x, y)) {
							pondChanged++
						}
					}
				}
				if pondChanged == 0 {
					t.Fatal("machine pond erased", theme, server, transparent)
				}
				in.KoiKitty = true
				in.KoiCellW, in.KoiCellH = 8, 16
				graphic := ComposeMachines(in, machines)
				pond, minis := 0, 0
				for _, g := range graphic.Frame.Graphics {
					if g.Pane == koiMiniPane {
						minis++
					}
					if g.Pane != koiPondPane {
						continue
					}
					pond++
					if g.Placement.Z >= 0 {
						t.Fatalf("Kitty pond fish draws above text: %+v", g.Placement)
					}
				}
				if pond != 4 || minis != 4 {
					t.Fatalf("missing final machine graphics: pond=%d mini=%d", pond, minis)
				}
			}
		}
	}
}

func TestKoiAndRippleCrossRightMachineHeading(t *testing.T) {
	t.Parallel()
	in := koiFixture(t, 2)
	in.SidebarConfig.UI.MachineSidebarStyle = "bands"
	continuousWidth(in, 26)
	in.State.Rows = 40
	in.Koi = false
	m := &MachineSidebar{Active: "local", Groups: []MachineGroup{
		{ID: "local", Label: "Local", Input: &in},
		{ID: "remote", Label: "m4█鯉", Status: "wait"},
	}}
	plain := ComposeMachines(in, m).Frame
	var heading layout.Rect
	for _, hit := range m.Hits {
		if hit.Right && hit.Fold && hit.Machine == "remote" {
			heading = hit.Rect
		}
	}
	if heading.W != 25 {
		t.Fatalf("expected a 26-column sidebar including the divider, heading=%+v", heading)
	}
	hits := append([]MachineHit(nil), m.Hits...)
	in.Koi, in.KoiCellW, in.KoiCellH = true, 8, 16
	in.KoiRipple = &KoiRipple{X: float64(heading.X + 12), Y: float64(heading.Y) + .5}
	for _, effect := range []string{"fish", "ripple"} {
		t.Run(effect, func(t *testing.T) {
			in.KoiKitty = false
			in.KoiTime = 1 // Keep the fish gathered here after the ring expires.
			pane := koiPondPane
			if effect == "ripple" {
				pane, in.KoiTime = koiRipplePane, .125
			}
			in.KoiRipple.Time = in.KoiTime
			octants := ComposeMachines(in, m).Frame
			visible := false
			for x := heading.X; x < heading.X+heading.W; x++ {
				before, after := plain.Cell(x, heading.Y), octants.Cell(x, heading.Y)
				if before.Content != " " || before.Width != 1 {
					if *before != *after {
						t.Fatalf("octants overwrote heading cell %d: %q -> %q", x, before.Content, after.Content)
					}
				} else if effect == "fish" {
					visible = visible || after.Content != " "
				} else {
					visible = visible || after.Style.Fg == (color.RGBA{0x8a, 0xa3, 0x96, 255})
				}
			}
			if !visible {
				t.Fatal("no octants reached a blank cell in the right heading")
			}

			in.KoiKitty = true
			kitty := ComposeMachines(in, m).Frame
			for x := heading.X; x < heading.X+heading.W; x++ {
				if *plain.Cell(x, heading.Y) != *kitty.Cell(x, heading.Y) {
					t.Fatalf("Kitty changed heading cell %d", x)
				}
			}
			if !reflect.DeepEqual(hits, m.Hits) {
				t.Fatal("koi or ripple changed sidebar hit targets")
			}
			for _, frame := range []*Frame{kitty, AnimateKoi(kitty.KoiScene, in)} {
				crossed := false
				for _, g := range frame.Graphics {
					if g.Pane != pane {
						continue
					}
					p := g.Placement
					if p.Z >= 0 {
						t.Fatalf("Kitty graphic can cover heading text: z=%d", p.Z)
					}
					img, err := png.Decode(bytes.NewReader(p.Image.Data))
					if err != nil {
						t.Fatal(err)
					}
					source, height := g.Source, p.Rows*in.KoiCellH
					if source.Empty() {
						source = img.Bounds()
					}
					if height == 0 {
						height = source.Dy()
					}
					for y := source.Min.Y; y < source.Max.Y; y++ {
						row := p.Y + (p.OffsetY+(y-source.Min.Y)*height/source.Dy())/in.KoiCellH
						if row != heading.Y {
							continue
						}
						for x := source.Min.X; x < source.Max.X; x++ {
							_, _, _, alpha := img.At(x, y).RGBA()
							crossed = crossed || alpha != 0
						}
					}
				}
				if !crossed {
					t.Fatal("no Kitty pixels reached the right heading")
				}
			}
		})
	}
}

func TestKoiMachineHeadersKeepWorkingSpacesVisible(t *testing.T) {
	t.Parallel()
	for _, width := range []int{26, 44} {
		t.Run(strconv.Itoa(width), func(t *testing.T) {
			t.Parallel()
			in := koiFixture(t, 4)
			in.SidebarConfig.UI.MachineSidebarStyle = "bands"
			continuousWidth(in, width)
			in.State.Apply(model.CmdNewWorkspace{NoFocus: true})
			in.State.Apply(model.CmdNewWorkspace{NoFocus: true})
			spaces := in.State.Workspaces
			spaces[0].Section, spaces[1].Section = model.SectionFavorite, model.SectionWork
			in.State.CollapsedSections = map[model.Section]bool{model.SectionWork: true}
			spaces[0].Worktree = &api.WorkspaceWorktreeInfo{RepoKey: "repo"}
			spaces[0].GroupCollapsed = true
			spaces[2].Worktree = &api.WorkspaceWorktreeInfo{RepoKey: "repo", IsLinkedWorktree: true}
			for id := 1; id <= 3; id++ {
				in.Panes[id].Status.Key = "working"
			}
			m := &MachineSidebar{
				Groups: []MachineGroup{
					{ID: "local", Label: "Local", Input: &in},
					{ID: "expanded", Label: "mini", Status: "online", Input: &in},
					{ID: "collapsed", Label: "m4", Status: "online", Input: &in},
				},
				Active: "local", Collapsed: map[string]bool{"collapsed": true},
			}
			in.Koi, in.KoiTime = false, 3
			plain := ComposeMachines(in, m).Frame
			hits := append([]MachineHit(nil), m.Hits...)
			in.Koi = true
			painted := ComposeMachines(in, m).Frame
			if !reflect.DeepEqual(m.Hits, hits) {
				t.Fatal("koi changed the click targets")
			}
			in.KoiKitty, in.KoiCellW, in.KoiCellH = true, 8, 16
			kitty := ComposeMachines(in, m).Frame
			tick := AnimateKoi(kitty.KoiScene, in)
			checked := 0
			for _, hit := range hits {
				if hit.Right || !hit.Header {
					continue
				}
				checked++
				lane, y := hit.koiLane, hit.Rect.Y
				key := "mini:" + hit.Machine + ":header"
				var agents []KoiAgent
				for _, band := range painted.KoiScene.Bands {
					if band.ID == key {
						agents = band.Agents
					}
				}
				for i, ws := range spaces[:2] {
					if len(agents) != 2 || agents[i].ID != fmt.Sprintf("%s:%d", key, ws.ID) {
						t.Fatalf("%s should contain only the two visible working spaces, got %v", key, agents)
					}
				}
				changed := 0
				for x := hit.Rect.X; x < hit.Rect.X+hit.Rect.W; x++ {
					before, after := plain.Cell(x, y), painted.Cell(x, y)
					if before.Style.Bg != after.Style.Bg {
						t.Fatalf("band background changed at %d,%d", x, y)
					}
					if *before != *after {
						if before.Content != " " || x < lane.X || x >= lane.X+lane.W {
							t.Fatalf("koi changed a protected cell at %d,%d", x, y)
						}
						changed++
					}
				}
				if changed == 0 {
					t.Fatalf("no octant koi on %s", hit.Machine)
				}
				for _, frame := range []*Frame{kitty, tick} {
					fish := 0
					for _, g := range frame.Graphics {
						if g.Pane == koiMiniPane && g.Placement.Y == y {
							fish++
						}
					}
					if want := min(2, max(1, lane.W/8)); fish != want {
						t.Fatalf("%s Kitty koi = %d, want %d", hit.Machine, fish, want)
					}
				}
				t.Logf("%s", machineSidebarBalanceLine(painted, hit.Rect.X, y, hit.Rect.W))
			}
			if checked != 3 {
				t.Fatalf("checked %d left bands, want 3", checked)
			}
		})
	}
}

func TestKoiMachineHeaderLaneStartsAfterText(t *testing.T) {
	t.Parallel()
	in := koiFixture(t, 1)
	in.SidebarConfig.UI.MachineSidebarStyle = "bands"
	in.Panes[1].Status.Key = "working"
	for _, tc := range []struct {
		width         int
		label, status string
		start         int
	}{
		{18, "mini1", "online", 11}, // Exactly six columns.
		{18, "mini-1", "online", 12},
		{18, "mini", "online", 10},
		{26, "m4-local", "online", 15},
		{26, "m4-remote", "disconnected", 16},
		{44, "mini", "disconnected", 11},
		{44, "作業機", "paused", 20},
	} {
		continuousWidth(in, tc.width)
		m := &MachineSidebar{Active: "local", Groups: []MachineGroup{
			{ID: "local", Label: "Local", Input: &in},
			{ID: "remote", Label: tc.label, Status: tc.status, Input: &in},
		}}
		f := ComposeMachines(in, m).Frame
		found := false
		for _, hit := range m.Hits {
			if hit.Right || !hit.Header || hit.Machine != "remote" {
				continue
			}
			end := hit.Rect.X + hit.Rect.W
			want := layout.Rect{X: tc.start, Y: hit.Rect.Y, W: end - tc.start, H: 1}
			if hit.koiLane != want {
				t.Fatalf("%s %s lane = %+v, want %+v", tc.label, tc.status, hit.koiLane, want)
			}
			for _, fish := range f.KoiScene.Mini {
				found = found || fish.Lane == want
			}
		}
		if found != (tc.width-1-tc.start >= 6) {
			t.Fatalf("%s %s unexpected koi visibility %t", tc.label, tc.status, found)
		}
		for _, suppressed := range []Input{
			{Dragging: true}, {Copied: "copied"}, {Copy: &CopyMark{Pane: 1}},
		} {
			busy := in
			busy.Dragging, busy.Copied, busy.Copy = suppressed.Dragging, suppressed.Copied, suppressed.Copy
			if fish := ComposeMachines(busy, m).Frame.KoiScene.Mini; len(fish) != 0 {
				t.Fatalf("left sidebar koi during drag or copy: %+v", fish)
			}
		}
	}
}

func TestKoiNarrowSectionLaneFitsOneFish(t *testing.T) {
	t.Parallel()
	for _, width := range []int{15, 16, 18} {
		in := koiFixture(t, 1)
		in.SidebarConfig.UI.MachineSidebarStyle = "bands"
		continuousWidth(in, width)
		in.State.Workspaces[0].Section = model.SectionNone
		in.Panes[1].Status.Key = "working"
		m := &MachineSidebar{Active: "local", Groups: []MachineGroup{
			{ID: "local", Label: "Local", Input: &in},
			{ID: "remote", Label: "mini", Status: "online", Input: &in},
		}}
		f := ComposeMachines(in, m).Frame
		var count int
		for _, fish := range f.KoiScene.Mini {
			if fish.Agent.ID != "mini:local:none:1" {
				continue
			}
			count++
			if fish.Lane.X != 9 || fish.Lane.W != width-10 || f.Cell(0, fish.Lane.Y).Content != "▾" {
				t.Fatalf("width=%d wrong compact section lane: %+v", width, fish)
			}
		}
		if count != (width-10)/koiMiniWidth {
			t.Fatalf("width=%d unexpected section koi count: %d", width, count)
		}
	}
}

func TestKoiOctantsKeepSourcePalette(t *testing.T) {
	for variety := range KoiPatterns {
		fish := KoiFish{Agent: KoiAgent{Seed: variety}, Rect: layout.Rect{W: 10, H: 2}}
		source := KoiSprite(variety, 0, 0, 20, 8)
		frame := NewFrame(10, 2)
		colors := map[color.RGBA]bool{color.RGBAModel.Convert(frame.Palette.PanelBG).(color.RGBA): true}
		for y := 0; y < 8; y++ {
			for x := 0; x < 20; x++ {
				c := source.RGBAAt(x, y)
				if c.A != 0 {
					colors[c] = true
				}
			}
		}
		drawKoiOctants(frame, fish)
		for _, cell := range frame.Cells {
			for _, c := range []color.Color{cell.Style.Fg, cell.Style.Bg} {
				if c != nil && !colors[color.RGBAModel.Convert(c).(color.RGBA)] {
					t.Fatal("octant introduced an interpolated color", variety, c)
				}
			}
		}
	}
}

func TestKoiMiniPlacementUsesEnlargedPixelGrid(t *testing.T) {
	if teststate.RunIsolatedParallel(t) {
		return
	}
	in := koiFixture(t, 1)
	in.State.Workspaces[0].Section = model.SectionWork
	in.Panes[1].Status.Key = "working"
	in.State.Workspaces[0].Name = "鯉"
	in.State.Workspaces[0].Section = model.SectionWork
	in.KoiKitty = true
	in.KoiCellW, in.KoiCellH = 8, 16
	miniFrames := 0
	for tick := 0; tick < 100; tick++ {
		in.KoiTime = float64(tick) / 20
		out := Compose(in)
		for _, g := range out.Frame.Graphics {
			if g.Pane != -2 {
				continue
			}
			miniFrames++
			p := g.Placement
			// The 24x8 source is doubled to 48x16 in this one-row terminal box.
			if (p.X*8+p.OffsetX)%2 != 0 || (p.Y*16+p.OffsetY)%2 != 0 {
				t.Fatalf("mini moved by less than one source dot: tick=%d x=%d y=%d", tick, p.X*8+p.OffsetX, p.Y*16+p.OffsetY)
			}
		}
	}
	if miniFrames != 100 {
		t.Fatal("mini was not rendered for every sampled frame", miniFrames)
	}
}

func TestKoiMiniImageStaysWithinItsTextRowAtFractionalCellScale(t *testing.T) {
	for _, cell := range []image.Point{{8, 16}, {9, 17}, {12, 25}, {16, 32}} {
		lane := layout.Rect{X: 3, Y: 1, W: 20, H: 1}
		fish := koiPose(KoiAgent{Seed: 1, State: "working"}, lane, 6, 0)
		frame := NewFrame(80, 20)
		drawKoiGraphics(frame, KoiScene{Mini: []KoiFish{fish}}, Input{KoiCellW: cell.X, KoiCellH: cell.Y})
		if len(frame.Graphics) != 1 {
			t.Fatal("mini missing")
		}
		p := frame.Graphics[0].Placement
		if p.Y != lane.Y || p.OffsetY != 0 || p.Rows != 1 {
			t.Fatalf("mini crosses text-row boundary: cell=%v row=%d offset=%d height=%d", cell, p.Y, p.OffsetY, p.Rows)
		}
	}
}
