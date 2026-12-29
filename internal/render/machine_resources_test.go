package render

import (
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/machinestat"
)

func pct(n int) *int             { return &n }
func loadVal(v float64) *float64 { return &v }

func diskFree(gib uint64) *machinestat.Disk {
	return &machinestat.Disk{Free: gib << 30, Total: 1000 << 30}
}

func resourcesFixture() *MachineResources {
	return &MachineResources{Report: machinestat.Report{Load: loadVal(10), CPU: pct(9), Memory: pct(37), Disk: diskFree(136)}}
}

func resourceTexts(rows []resourceRow) []string {
	var out []string
	for _, row := range rows {
		var items []string
		for _, item := range row.items {
			var values []string
			for _, value := range item.values {
				values = append(values, value.text)
			}
			items = append(items, item.label+strings.Join(values, "/"))
		}
		out = append(out, strings.Join(items, " ")+row.script)
	}
	return out
}

func TestMachineResourceRowsByWidth(t *testing.T) {
	oneGPU, twoGPUs, fourGPUs := resourcesFixture(), resourcesFixture(), resourcesFixture()
	oneGPU.GPUs = []machinestat.GPU{{Use: pct(21), Memory: pct(90)}}
	twoGPUs.GPUs = []machinestat.GPU{{Use: pct(98), Memory: pct(82)}, {Use: pct(0), Memory: pct(96)}}
	fourGPUs.GPUs = slices.Repeat(twoGPUs.GPUs, 2)
	for _, tc := range []struct {
		name  string
		r     *MachineResources
		width int
		want  []string
	}{
		{"full threshold (38)", resourcesFixture(), 38, []string{"LOAD 10 CPU 9% MEM 37% DISK 残136G"}},
		{"compact threshold (37)", resourcesFixture(), 37, []string{"L10 C9% M37% D 残136G"}},
		{"default width (25)", resourcesFixture(), 25, []string{"L10 C9% M37% D 残136G"}},
		{"compact wrap (24)", resourcesFixture(), 24, []string{"L10 C9% M37%", "D 残136G"}},
		{"narrowest list (17)", resourcesFixture(), 17, []string{"L10 C9% M37%", "D 残136G"}},
		{"two and two (15)", resourcesFixture(), 15, []string{"L10 C9%", "M37% D 残136G"}},
		{"cropped (11)", resourcesFixture(), 11, []string{"L10 C9%", "M37%", "D 残136G"}},
		{"one per row (8)", resourcesFixture(), 8, []string{"L10", "C9%", "M37%", "D 残136G"}},
		{"too narrow for D (7)", resourcesFixture(), 7, []string{"L10", "C9%", "M37%"}},
		{"only L fits (4)", resourcesFixture(), 4, []string{"L10"}},
		{"too narrow (3)", resourcesFixture(), 3, nil},
		{"one GPU, widest (57)", oneGPU, 57, []string{"LOAD 10 CPU 9% MEM 37% DISK 残136G GPU 21% VRAM 90%"}},
		{"one GPU, split (56)", oneGPU, 56, []string{"LOAD 10 CPU 9% MEM 37% DISK 残136G", "GPU 21% VRAM 90%"}},
		{"one GPU, full (38)", oneGPU, 38, []string{"LOAD 10 CPU 9% MEM 37% DISK 残136G", "GPU 21% VRAM 90%"}},
		{"one GPU, compact (37)", oneGPU, 37, []string{"L10 C9% M37% D 残136G", "GPU 21% VRAM 90%"}},
		{"one GPU, default width (25)", oneGPU, 25, []string{"L10 C9% M37% D 残136G", "GPU 21% VRAM 90%"}},
		{"two GPUs, full (38)", twoGPUs, 38, []string{"LOAD 10 CPU 9% MEM 37% DISK 残136G", "GPU 98%/0% VRAM 82%/96%"}},
		{"two GPUs, compact one GPU row (28)", twoGPUs, 28, []string{"L10 C9% M37% D 残136G", "GPU 98%/0% VRAM 82%/96%"}},
		{"two GPUs, default width (25)", twoGPUs, 25, []string{"L10 C9% M37% D 残136G", "GPU 98%/0%", "VRAM 82%/96%"}},
		{"four GPUs (17)", fourGPUs, 17, []string{"L10 C9% M37%", "D 残136G", "GPU avg 49%", "VRAM avg 89%"}},
	} {
		if got := resourceTexts(tc.r.rows(tc.width, maxResourceRows)); !slices.Equal(got, tc.want) {
			t.Errorf("%s (%d columns):\n got %q\nwant %q", tc.name, tc.width, got, tc.want)
		}
	}
	if got := resourceTexts(twoGPUs.rows(25, 1)); !slices.Equal(got, []string{"L10 C9% M37% D 残136G"}) {
		t.Errorf("one row kept %q, want the first numbers", got)
	}
}

func TestLoadResourceValues(t *testing.T) {
	for _, tc := range []struct {
		name        string
		load        *float64
		stale       bool
		wantFull    string
		wantCompact string
	}{
		{"nil", nil, false, "LOAD --", "L--"},
		{"zero", loadVal(0), false, "LOAD 0", "L0"},
		{"round up", loadVal(9.6), false, "LOAD 10", "L10"},
		{"three digits", loadVal(169), false, "LOAD 169", "L169"},
		{"clamped at 999", loadVal(1200), false, "LOAD 999", "L999"},
		{"stale", loadVal(169), true, "LOAD --", "L--"},
	} {
		r := &MachineResources{Report: machinestat.Report{Load: tc.load, CPU: pct(80), Memory: pct(100), Disk: diskFree(28)}, Stale: tc.stale}
		fullItem := r.baseItems(38)[0]
		compactItem := r.baseItems(25)[0]
		if fullItem.values[0].warn || compactItem.values[0].warn {
			t.Errorf("%s: load should never be warned", tc.name)
		}
		if got := fullItem.label + fullItem.values[0].text; got != tc.wantFull {
			t.Errorf("%s full = %q, want %q", tc.name, got, tc.wantFull)
		}
		if got := compactItem.label + compactItem.values[0].text; got != tc.wantCompact {
			t.Errorf("%s compact = %q, want %q", tc.name, got, tc.wantCompact)
		}
	}
}

// A number that grows from one digit to three moves nothing and never flips labels.
func TestMachineResourceRowsKeepTheirPlaces(t *testing.T) {
	report := func(load float64, n int, free uint64) *MachineResources {
		return &MachineResources{Report: machinestat.Report{Load: loadVal(load), CPU: pct(n), Memory: pct(n), Disk: diskFree(free),
			GPUs: []machinestat.GPU{{Use: pct(n), Memory: pct(n)}, {Use: pct(n), Memory: pct(n)}}}}
	}
	type slotPlace struct {
		x     int
		label string
	}
	places := func(r *MachineResources, width int) (out [][]slotPlace) {
		for _, row := range r.rows(width, maxResourceRows) {
			var at []slotPlace
			x := 0
			for _, item := range row.items {
				at = append(at, slotPlace{x, item.label})
				x += item.slot + 1
			}
			if x-1 > width {
				t.Fatalf("a row takes %d of %d columns", x-1, width)
			}
			out = append(out, at)
		}
		return out
	}
	for width := 1; width <= 70; width++ {
		low, high, unknown := places(report(0, 0, 0), width), places(report(1200, 100, 999), width), report(1200, 100, 999)
		unknown.Stale = true
		if !slices.EqualFunc(low, high, slices.Equal) || !slices.EqualFunc(low, places(unknown, width), slices.Equal) {
			t.Fatalf("width %d: the numbers moved between %v and %v", width, low, high)
		}
	}
}

func TestUnknownMachineResourcesShowNoNumbers(t *testing.T) {
	r := resourcesFixture()
	r.GPUs = []machinestat.GPU{{Use: pct(21), Memory: pct(90)}}
	r.Stale = true
	if got, want := resourceTexts(r.rows(38, maxResourceRows)), []string{"LOAD -- CPU -- MEM -- DISK --", "GPU -- VRAM --"}; !slices.Equal(got, want) {
		t.Errorf("stale report (full) = %q, want %q", got, want)
	}
	if got, want := resourceTexts(r.rows(25, maxResourceRows)), []string{"L-- C-- M-- D --", "GPU -- VRAM --"}; !slices.Equal(got, want) {
		t.Errorf("stale report (compact) = %q, want %q", got, want)
	}
	r.Stale, r.Load, r.CPU, r.GPUs[0].Use = false, nil, nil, nil
	if got, want := resourceTexts(r.rows(38, maxResourceRows)), []string{"LOAD -- CPU -- MEM 37% DISK 残136G", "GPU -- VRAM 90%"}; !slices.Equal(got, want) {
		t.Errorf("partly measured report (full) = %q, want %q", got, want)
	}
	if got, want := resourceTexts(r.rows(25, maxResourceRows)), []string{"L-- C-- M37% D 残136G", "GPU -- VRAM 90%"}; !slices.Equal(got, want) {
		t.Errorf("partly measured report (compact) = %q, want %q", got, want)
	}
	script := &MachineResources{Report: machinestat.Report{Script: []string{"queue 3"}}, Stale: true}
	if got := resourceTexts(script.rows(38, maxResourceRows)); strings.Contains(strings.Join(got, ""), "queue") {
		t.Errorf("an old script line is still shown: %q", got)
	}
	r.Off = true
	if got := r.rows(38, maxResourceRows); got != nil {
		t.Errorf("a machine that turned them off shows %q", resourceTexts(got))
	}
}

// A busy GPU does not make the free one beside it look busy.
func TestBusyGPUIsMarkedAlone(t *testing.T) {
	r := &MachineResources{Report: machinestat.Report{GPUs: []machinestat.GPU{{Use: pct(98)}, {Use: pct(0)}, {}}}}
	got := r.gpuItems(80)[0].values
	if want := []resourceValue{{"98%", true}, {"0%", false}, unknownResource}; !slices.Equal(got, want) {
		t.Errorf("GPU values = %v, want %v", got, want)
	}
}

func TestFormatFree(t *testing.T) {
	const gib = uint64(1) << 30
	for free, want := range map[uint64]string{
		0: "残0.0G", 9 * gib: "残9.0G", 10 * gib: "残10G", 136 * gib: "残136G", 999 * gib: "残999G",
		1000 * gib: "残1.0T", 1800 * gib: "残1.8T", 20480 * gib: "残20T",
	} {
		if got := formatFree(free); got != want {
			t.Errorf("formatFree(%d) = %q, want %q", free, got, want)
		}
	}
}

// The rows sit under each machine's heading in both styles and at every
// width, act as the heading when clicked, and are not keyboard stops.
func TestMachineResourcesUnderHeadings(t *testing.T) {
	number := regexp.MustCompile(`(LOAD|CPU|MEM|DISK|GPU|VRAM) (残)?[0-9]|(L|C|M)[0-9]|D 残[0-9]`)
	for _, style := range []string{config.MachineSidebarRules, config.MachineSidebarBands} {
		for _, width := range []int{12, 18, 25, 26, 38, 39, 60} {
			in, m := machineSidebarBalanceInput(t, width)
			in.SidebarConfig.UI.MachineSidebarStyle = style
			in.State.SidebarMin = 1
			bare := *m
			bare.Groups = slices.Clone(m.Groups)
			stops := bare.KeyboardStops(in)
			m.Groups[0].Resources = resourcesFixture()
			m.Groups[1].Resources = &MachineResources{Report: machinestat.Report{
				Load: loadVal(169), CPU: pct(80), Memory: pct(100), Disk: diskFree(28),
				GPUs: []machinestat.GPU{{Use: pct(98), Memory: pct(82)}, {Use: pct(0), Memory: pct(96)}},
			}}
			if got := m.KeyboardStops(in); !slices.Equal(got, stops) {
				t.Errorf("%s %d: keyboard stops changed", style, width)
			}
			f := ComposeMachines(in, m).Frame
			headings, rows := map[string]int{}, map[string][]string{}
			if style == config.MachineSidebarRules {
				headings["local"] = 0 // the list's own title stands for Local
			}
			for _, hit := range m.Hits {
				if hit.Right || !hit.Header && !hit.Resources {
					continue
				}
				text := strings.TrimRight(machineSidebarBalanceLine(f, hit.Rect.X, hit.Rect.Y, hit.Rect.W), " ")
				if number.MatchString(text) != hit.Resources {
					t.Errorf("%s %d: %q is registered as the wrong kind of row", style, width, text)
				}
				if hit.Resources && hit.Row.isWorkspaceCard() {
					t.Errorf("%s %d: %q is registered as a space", style, width, text)
				}
				if hit.Resources {
					rows[hit.Machine] = append(rows[hit.Machine], text)
					if y, ok := headings[hit.Machine]; !ok || hit.Rect.Y-y > 5 {
						t.Errorf("%s %d: %q is not under its heading", style, width, text)
					}
				} else {
					headings[hit.Machine] = hit.Rect.Y
				}
			}
			// area.W = width - 1: >= 38 uses full labels, < 38 uses compact labels for all machines.
			full := width-1 >= 38
			var want map[string][]string
			if full {
				want = map[string][]string{
					"local":  {"LOAD 10", "CPU 9%", "MEM 37%", "DISK 残136G"},
					"online": {"LOAD 169", "CPU 80%", "MEM 100%", "DISK 残28G", "GPU 98%/0%"},
				}
			} else {
				want = map[string][]string{
					"local":  {"L10", "C9%", "M37%", "D 残136G"},
					"online": {"L169", "C80%", "M100%", "D 残28G", "GPU 98%/0%"},
				}
			}
			for id, labels := range want {
				all := strings.Join(rows[id], "\n")
				for _, label := range labels {
					if width == 12 && strings.HasPrefix(label, "GPU") {
						continue // two GPUs need 13 columns
					}
					if !strings.Contains(all, label) {
						t.Errorf("%s %d: %s has no %q in\n%s", style, width, id, label, all)
					}
				}
			}
			if width == 26 && len(rows["local"]) != 1 {
				t.Errorf("%s default width 26: local took %d rows (%q), want 1 compact row", style, len(rows["local"]), rows["local"])
			}
			if width == 25 && len(rows["local"]) != 2 {
				t.Errorf("%s width 25 (area 24): local took %d rows (%q), want 2 compact rows", style, len(rows["local"]), rows["local"])
			}
			if len(rows["offline"])+len(rows["connecting"]) != 0 {
				t.Errorf("%s %d: a machine without a connection shows numbers", style, width)
			}
		}
	}
}

// In a short list the spaces matter more than the numbers.
func TestMachineResourcesLeaveRoomForSpaces(t *testing.T) {
	in, m := machineSidebarBalanceInput(t, 26)
	for i := range m.Groups[:3] {
		m.Groups[i].Resources = resourcesFixture()
	}
	for rows := 6; rows <= 52; rows++ {
		in.State.Rows = rows
		m.layoutResources(in.State)
		total := 0
		for _, group := range m.resourceRows {
			total += len(group)
		}
		if area := SidebarWorkspaceRect(in.State); total > area.H/3 {
			t.Fatalf("%d rows: the numbers take %d of %d rows", rows, total, area.H)
		}
	}
	if len(m.resourceRows) == 0 {
		t.Fatal("a tall list shows no numbers")
	}
}

// The machines are asked to measure exactly when their rows are drawn.
func TestRoomForResourcesMatchesTheLayout(t *testing.T) {
	seen := map[bool]int{}
	for _, width := range []int{2, 3, 4, 5, 7, 8, 9, 12, 18, 25, 26, 38, 39, 40, 60} {
		in, m := machineSidebarBalanceInput(t, width)
		in.State.SidebarMin = 1
		for i := range m.Groups[:3] {
			m.Groups[i].Resources = resourcesFixture()
		}
		for rows := 6; rows <= 52; rows++ {
			in.State.Rows = rows
			m.layoutResources(in.State)
			drawn := len(slices.Concat(m.resourceRows...)) > 0
			if got := m.HasRoomForResources(in.State); got != drawn {
				t.Fatalf("%d columns, %d rows: room %v, but rows drawn %v", width, rows, got, drawn)
			}
			seen[drawn]++
		}
	}
	if seen[true] == 0 || seen[false] == 0 {
		t.Fatalf("covered only one case: %v", seen)
	}
}

// With rules, a machine's numbers belong to its heading: they sit between the
// name and the line below it (owner, 2026-12-26: they were below the line).
func TestMachineResourcesAreAboveTheRule(t *testing.T) {
	numbersLine := regexp.MustCompile(`^ *(LOAD |CPU |MEM |DISK |L([0-9]|--)|C([0-9]|--)|M([0-9]|--)|D )`)
	for _, hq := range []bool{false, true} {
		for _, width := range []int{12, 26, 40} {
			in, m := machineSidebarBalanceInput(t, width)
			in.SidebarConfig.UI.MachineSidebarStyle = config.MachineSidebarRules
			in.State.SidebarMin = 1
			if hq {
				m.Oyagoi = &Oyagoi{Machine: "online", Workspace: m.Groups[1].Input.State.Workspaces[0].ID}
			}
			for i := range m.Groups[:2] {
				m.Groups[i].Resources = resourcesFixture()
			}
			f := ComposeMachines(in, m).Frame
			area := SidebarWorkspaceRect(in.State)
			kind := func(y int) string {
				line := machineSidebarBalanceLine(f, area.X, y, area.W)
				if strings.Trim(line, "─") == "" {
					return "rule"
				}
				if numbersLine.MatchString(line) {
					return "numbers"
				}
				return "other"
			}
			headings := map[string]int{"local": area.Y - 2}
			for _, hit := range m.Hits {
				if hit.Header && !hit.Right {
					headings[hit.Machine] = hit.Rect.Y
				}
			}
			for _, id := range []string{"local", "online"} {
				y := headings[id] + 1
				for kind(y) == "numbers" {
					y++
				}
				if y == headings[id]+1 || kind(y) != "rule" || kind(y+1) == "numbers" || kind(y+1) == "rule" {
					t.Errorf("HQ %v, %d columns: %s is not a heading, its numbers and one rule:\n%s", hq, width, id, machineSidebarBalanceText(f, area.X, area.W))
				}
			}
		}
	}
}

func machineSidebarBalanceText(f *Frame, x, width int) string {
	var lines []string
	for y := range f.H {
		lines = append(lines, machineSidebarBalanceLine(f, x, y, width))
	}
	return strings.Join(lines, "\n")
}
