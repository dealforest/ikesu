package render

import (
	"math"
	"sort"
	"strconv"

	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
)

const koiMiniWidth = 6

// KoiAgent IDs include the endpoint so identical pane IDs never alias.
type KoiAgent struct {
	ID, State string
	Seed      int
	Glow      bool
}
type KoiFish struct {
	Agent            KoiAgent
	Rect             layout.Rect
	Lane             layout.Rect
	X, Y             float64
	Direction, Wag   int
	Depth            float64
	Swimming         bool
	onMachineHeading bool
}
type koiBand struct {
	ID               string
	Lane             layout.Rect
	Agents           []KoiAgent
	Capacity         int
	onMachineHeading bool
}

type KoiScene struct {
	Bands     []koiBand
	Agents    []KoiAgent
	Capacity  int
	Pond      layout.Rect
	ClickPond layout.Rect
	Fish      []KoiFish
	Mini      []KoiFish
	Ripple    *KoiRipple
	Active    bool
	// Right-side bands split the visible part of a swimming fish or ripple.
	machineBands []int
}

func KoiAgentsFor(in Input, machines *MachineSidebar) []KoiAgent {
	var agents []KoiAgent
	add := func(prefix string, src Input) {
		ids := make([]int, 0, len(src.Panes))
		for id, p := range src.Panes {
			if p != nil && p.Agent != "" {
				ids = append(ids, id)
			}
		}
		sort.Ints(ids)
		for _, id := range ids {
			p := src.Panes[id]
			agents = append(agents, KoiAgent{ID: prefix + ":" + itoa(id), State: p.Status.Key, Seed: id})
		}
	}
	if machines != nil && len(machines.Groups) > 1 {
		for _, g := range machines.Groups {
			if g.Input != nil {
				add(g.ID, *g.Input)
			}
		}
	} else {
		add("local", in)
	}
	// Stable priority preserves identities while ensuring a blocked fish survives thinning.
	sort.SliceStable(agents, func(i, j int) bool { return agents[i].State == "blocked" && agents[j].State != "blocked" })
	return agents
}

// WorkingKoiSpaces returns visible working workspace IDs. An empty section
// includes all groups, including folded ones.
func WorkingKoiSpaces(src *Input, section model.Section) []int {
	var ids []int
	if src == nil || src.State == nil {
		return ids
	}
	for wi, ws := range src.State.Workspaces {
		if (section != "" && ws.SidebarSection() != section) || src.State.WorktreeHidden(wi) {
			continue
		}
		working := false
		for _, tab := range ws.Tabs {
			for _, pid := range tab.Layout.PaneIDs() {
				if p := src.Panes[pid]; p != nil && p.Agent != "" && p.Status.Key == "working" {
					working = true
					break
				}
			}
			if working {
				ids = append(ids, ws.ID)
				break
			}
		}
	}
	return ids
}

func KoiSceneFor(in Input, machines *MachineSidebar) KoiScene {
	var scene KoiScene
	if !in.Koi || !in.SidebarConfig.KoiEnabled() || in.Menu != nil || in.Dialog != nil || in.Help != nil || in.Settings != nil || in.Navigator != nil || in.State.Mobile() {
		return scene
	}
	s := in.State
	view := SidebarViewForInput(in)
	last := view.Agents.Rect.Y
	for _, p := range view.Rows {
		if p.Right {
			last = max(last, p.Y+1)
		}
	}
	grouped := machines != nil && len(machines.Groups) > 1
	if grouped {
		last = view.Agents.Rect.Y
		for _, hit := range machines.Hits {
			if hit.Right {
				last = max(last, hit.Rect.Y+hit.Rect.H)
				if hit.Fold {
					scene.machineBands = append(scene.machineBands, hit.Rect.Y)
				}
			}
		}
	}
	a := s.RightSidebarArea()
	a.H -= RightSidebarPanelRect(s, in.RightSidebarPanel).H
	scene.ClickPond = layout.Rect{X: a.X + 1, Y: last, W: max(0, a.W-1), H: max(0, a.Y+a.H-last)}
	scene.Pond = layout.Rect{X: a.X + 1, Y: a.Y, W: max(0, a.W-1), H: a.H}
	if grouped {
		// Leave the toolbar, fixed row, and list status column clear.
		scene.Pond = view.Agents.Rect
		prefix := 2
		if a.W > model.SidebarMinDefault {
			prefix = machineStatusColumn + 1
		}
		scene.Pond.X += prefix
		scene.Pond.W = max(0, scene.Pond.W-prefix)
	}
	agents := KoiAgentsFor(in, machines)
	for i := range agents {
		agents[i].Glow = in.KoiGlow[agents[i].ID]
	}
	n := KoiCount(len(agents), scene.Pond.W, scene.Pond.H)
	if in.JobsPanel || a.W <= 1 {
		n = 0
	}
	scene.Agents, scene.Capacity = agents, n
	populateKoiPond(&scene, in)
	for _, fish := range scene.Fish {
		scene.Active = scene.Active || fish.Swimming || fish.Agent.State == "blocked" || fish.Agent.Glow
	}
	scene.Active = scene.Active || scene.Ripple != nil
	left := s.SidebarArea()
	showMini := left.W > 1 && !in.Dragging && in.Copied == "" &&
		(!grouped || in.Copy == nil && machines.DropMachine == "")
	if showMini {
		addBand := func(key string, lane layout.Rect, src *Input, section model.Section, disconnectedSpaces []int) {
			capacity := lane.W / 8
			if grouped && lane.W >= koiMiniWidth {
				capacity = max(1, capacity)
			}
			if capacity == 0 {
				return
			}
			band := koiBand{ID: key, Lane: lane, Capacity: capacity, onMachineHeading: grouped}
			ids := disconnectedSpaces
			if src != nil {
				ids = WorkingKoiSpaces(src, section)
			}
			for _, id := range ids {
				band.Agents = append(band.Agents, KoiAgent{ID: key + ":" + itoa(id), State: "working", Seed: id})
			}
			scene.Bands = append(scene.Bands, band)
		}
		if grouped {
			for _, hit := range machines.Hits {
				if hit.Right || !(hit.Header || hit.Row.Kind == RowSection) {
					continue
				}
				for _, g := range machines.Groups {
					if g.ID != hit.Machine {
						continue
					}
					key := "mini:" + hit.Machine + ":"
					if hit.Header {
						addBand(key+"header", hit.koiLane, g.Input, "", g.DisconnectedKoiSpaces)
					} else {
						addBand(key+string(hit.Row.Section), hit.koiLane, g.Input, hit.Row.Section, nil)
					}
					break
				}
			}
		} else {
			for _, p := range view.Rows {
				if !p.Right && p.Row.Kind == RowSection {
					addBand("mini:local:"+string(p.Row.Section), layout.Rect{X: left.X + 1, Y: p.Y, W: left.W - 2, H: 1}, &in, p.Row.Section, nil)
				}
			}
		}
	}
	seen := map[string]bool{}
	for _, band := range scene.Bands {
		seen[band.ID] = true
	}
	for id, m := range in.KoiMotion {
		if showMini && m.Group != "" && !seen[m.Group] {
			// A former section's coordinates can now belong to a machine band.
			if grouped {
				delete(in.KoiMotion, id)
				continue
			}
			scene.Bands = append(scene.Bands, koiBand{ID: m.Group, Lane: m.Pond})
			seen[m.Group] = true
		}
	}
	populateKoiMini(&scene, in)
	return scene
}

func populateKoiMini(scene *KoiScene, in Input) {
	scene.Mini = nil
	for _, band := range scene.Bands {
		fish := koiResidentsFor(band.Agents, band.Capacity, band.Lane, in, band.ID, koiMiniWidth, 1)
		for i := range fish {
			fish[i].onMachineHeading = band.onMachineHeading
		}
		scene.Mini = append(scene.Mini, fish...)
	}
}

func koiPose(agent KoiAgent, lane layout.Rect, width int, t float64) KoiFish {
	phase := koiHash(agent.Seed+29) * 2 * math.Pi
	speed := 0.18 + koiHash(agent.Seed+11)*0.12
	if agent.State == "idle" || agent.State == "done" {
		speed *= 0.18
	}
	u := t*speed + phase
	x := float64(lane.X) + (math.Sin(u)*0.5+0.5)*float64(max(0, lane.W-width))
	direction := 0
	if math.Cos(u) < 0 {
		direction = 1
	}
	wag := int(math.Mod(t*6+phase*3, 2*math.Pi)/(2*math.Pi)*8) % 8
	if agent.State == "blocked" {
		x = float64(lane.X) + (float64(lane.W-width) / 2)
		wag = int(t*6) % 8
	}
	y := float64(lane.Y)
	if lane.H > 1 && (agent.State == "idle" || agent.State == "done") {
		y += 0.5
	}
	area := lane
	if lane.H > 1 {
		area.H++
	}
	return KoiFish{Agent: agent, Rect: layout.Rect{X: int(x), Y: lane.Y, W: width, H: lane.H}, Lane: area, X: x, Y: y, Direction: direction, Wag: wag}
}

func itoa(n int) string { // IDs only, not user-facing labels.
	return strconv.Itoa(n)
}

func drawKoiDecoration(f *Frame, in Input, machines *MachineSidebar) {
	f.hideKoiPond = in.JobsPanel
	scene := KoiSceneFor(in, machines)
	f.KoiScene = scene
	f.KoiActive = scene.Active || len(scene.Mini) > 0
	if in.KoiKitty {
		drawKoiGraphics(f, scene, in)
		return
	}
	drawKoiRippleOctants(f, scene)
	for _, fish := range append(scene.Fish, scene.Mini...) {
		drawKoiOctants(f, fish)
	}
}
