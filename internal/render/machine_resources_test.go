package render

import (
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/machinestat"
)

func pct(n int) *int { return &n }

func diskFree(gib uint64) *machinestat.Disk {
	return &machinestat.Disk{Free: gib << 30, Total: 1000 << 30}
}

func resourcesFixture() *MachineResources {
	return &MachineResources{Report: machinestat.Report{CPU: pct(9), Memory: pct(37), Disk: diskFree(136)}}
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
			items = append(items, item.label+" "+strings.Join(values, "/"))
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
		{"wide", resourcesFixture(), 29, []string{"CPU 9% MEM 37% DISK 136G空"}},
		{"default width", resourcesFixture(), 25, []string{"CPU 9% MEM 37%", "DISK 136G空"}},
		{"narrowest list", resourcesFixture(), 17, []string{"CPU 9% MEM 37%", "DISK 136G空"}},
		{"cropped", resourcesFixture(), 11, []string{"CPU 9%", "MEM 37%", "DISK 136G空"}},
		{"too narrow for DISK", resourcesFixture(), 9, []string{"CPU 9%", "MEM 37%"}},
		{"too narrow", resourcesFixture(), 7, nil},
		{"one GPU, widest", oneGPU, 48, []string{"CPU 9% MEM 37% DISK 136G空 GPU 21% VRAM 90%"}},
		{"one GPU", oneGPU, 47, []string{"CPU 9% MEM 37% DISK 136G空", "GPU 21% VRAM 90%"}},
		{"one GPU, default width", oneGPU, 25, []string{"CPU 9% MEM 37%", "DISK 136G空", "GPU 21% VRAM 90%"}},
		{"two GPUs", twoGPUs, 29, []string{"CPU 9% MEM 37% DISK 136G空", "GPU 98%/0% VRAM 82%/96%"}},
		{"two GPUs, default width", twoGPUs, 25, []string{"CPU 9% MEM 37%", "DISK 136G空", "GPU 98%/0%", "VRAM 82%/96%"}},
		{"four GPUs", fourGPUs, 17, []string{"CPU 9% MEM 37%", "DISK 136G空", "GPU avg 49%", "VRAM avg 89%"}},
	} {
		if got := resourceTexts(tc.r.rows(tc.width, maxResourceRows)); !slices.Equal(got, tc.want) {
			t.Errorf("%s (%d columns):\n got %q\nwant %q", tc.name, tc.width, got, tc.want)
		}
	}
	if got := resourceTexts(twoGPUs.rows(25, 1)); !slices.Equal(got, []string{"CPU 9% MEM 37%"}) {
		t.Errorf("one row kept %q, want the first numbers", got)
	}
}

// A number that grows from one digit to three moves nothing.
func TestMachineResourceRowsKeepTheirPlaces(t *testing.T) {
	report := func(n int, free uint64) *MachineResources {
		return &MachineResources{Report: machinestat.Report{CPU: pct(n), Memory: pct(n), Disk: diskFree(free),
			GPUs: []machinestat.GPU{{Use: pct(n), Memory: pct(n)}, {Use: pct(n), Memory: pct(n)}}}}
	}
	places := func(r *MachineResources, width int) (out [][]int) {
		for _, row := range r.rows(width, maxResourceRows) {
			var at []int
			x := 0
			for _, item := range row.items {
				at = append(at, x)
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
		low, high, unknown := places(report(0, 0), width), places(report(100, 999), width), report(100, 999)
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
	want := []string{"CPU -- MEM -- DISK --", "GPU -- VRAM --"}
	if got := resourceTexts(r.rows(30, maxResourceRows)); !slices.Equal(got, want) {
		t.Errorf("stale report = %q, want %q", got, want)
	}
	r.Stale, r.CPU, r.GPUs[0].Use = false, nil, nil
	want = []string{"CPU -- MEM 37% DISK 136G空", "GPU -- VRAM 90%"}
	if got := resourceTexts(r.rows(30, maxResourceRows)); !slices.Equal(got, want) {
		t.Errorf("partly measured report = %q, want %q", got, want)
	}
	script := &MachineResources{Report: machinestat.Report{Script: []string{"queue 3"}}, Stale: true}
	if got := resourceTexts(script.rows(30, maxResourceRows)); strings.Contains(strings.Join(got, ""), "queue") {
		t.Errorf("an old script line is still shown: %q", got)
	}
	r.Off = true
	if got := r.rows(30, maxResourceRows); got != nil {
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
		0: "0.0G空", 9 * gib: "9.0G空", 10 * gib: "10G空", 136 * gib: "136G空", 999 * gib: "999G空",
		1000 * gib: "1.0T空", 1800 * gib: "1.8T空", 20480 * gib: "20T空",
	} {
		if got := formatFree(free); got != want {
			t.Errorf("formatFree(%d) = %q, want %q", free, got, want)
		}
	}
}

// The rows sit under each machine's heading in both styles and at every
// width, act as the heading when clicked, and are not keyboard stops.
func TestMachineResourcesUnderHeadings(t *testing.T) {
	number := regexp.MustCompile(`(CPU|MEM|DISK|GPU|VRAM) [0-9]`)
	for _, style := range []string{config.MachineSidebarRules, config.MachineSidebarBands} {
		for _, width := range []int{12, 18, 26, 32, 60} {
			in, m := machineSidebarBalanceInput(t, width)
			in.SidebarConfig.UI.MachineSidebarStyle = style
			in.State.SidebarMin = 1
			bare := *m
			bare.Groups = slices.Clone(m.Groups)
			stops := bare.KeyboardStops(in)
			m.Groups[0].Resources = resourcesFixture()
			m.Groups[1].Resources = resourcesFixture()
			m.Groups[1].Resources.GPUs = []machinestat.GPU{{Use: pct(98), Memory: pct(82)}, {Use: pct(0), Memory: pct(96)}}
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
			for id, labels := range map[string][]string{"local": {"CPU 9%", "MEM 37%", "DISK 136G空"}, "online": {"CPU 9%", "MEM 37%", "DISK 136G空", "GPU 98%/0%"}} {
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
	for _, width := range []int{2, 5, 8, 9, 12, 18, 26, 60} {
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
				if regexp.MustCompile(`^ *(CPU|MEM|DISK) `).MatchString(line) {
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
