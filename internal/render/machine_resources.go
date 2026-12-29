package render

import (
	"fmt"
	"math"
	"strconv"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/machinestat"
	"github.com/kazuph/ikesu/internal/model"
)

// MachineResources is what the rows under a machine's heading show.
type MachineResources struct {
	machinestat.Report
	// Stale means that the report no longer describes the machine. Its
	// numbers are drawn as unknown.
	Stale bool
}

// maxResourceRows is the most rows one machine takes under its heading.
const maxResourceRows = machinestat.MaxScriptLines

// resourceItem is one "CPU 38%". slot is the width it may grow to, so that a
// changing number moves neither its neighbors nor the rows below.
type resourceItem struct {
	label  string
	values []resourceValue // one, or one per GPU
	slot   int
}

type resourceValue struct {
	text string
	warn bool // little is left
}

var unknownResource = resourceValue{text: "--"}

// resourceRow is one drawn row: items, or a line of the machine's own script.
type resourceRow struct {
	items  []resourceItem
	script string
	indent int
}

// layoutResources fits every machine's numbers to the sidebar. They take at
// most a third of the list, so that the spaces keep the rest.
func (m *MachineSidebar) layoutResources(s *model.AppState) {
	m.resourceRows = nil
	if len(m.Groups) < 2 || s.SidebarArea().W == 0 {
		return // one machine has no heading to put them under
	}
	area := SidebarWorkspaceRect(s)
	indent := resourceIndent(area.W)
	for limit := maxResourceRows; limit > 0; limit-- {
		rows, total := make([][]resourceRow, len(m.Groups)), 0
		for i, group := range m.Groups {
			rows[i] = group.Resources.rows(area.W-indent, limit)
			for j := range rows[i] {
				rows[i][j].indent = indent
			}
			total += len(rows[i])
		}
		if total <= area.H/3 {
			m.resourceRows = rows
			return
		}
	}
}

// HasRoomForResources reports whether the sidebar draws rows for the machines
// that measure. It does not depend on what they measured.
func (m *MachineSidebar) HasRoomForResources(s *model.AppState) bool {
	if len(m.Groups) < 2 || s.SidebarArea().W == 0 {
		return false
	}
	area, machines := SidebarWorkspaceRect(s), 0
	for _, group := range m.Groups {
		if group.Resources != nil && !group.Resources.Off {
			machines++
		}
	}
	// layoutResources gives each machine one row before it gives up.
	return max(1, machines) <= area.H/3 && len(flowResources((&MachineResources{}).baseItems(area.W), area.W)) > 0
}

// resourceIndent sets the numbers off from the heading unless that costs a
// row or forces the short labels. It is the same for every machine, so the
// columns line up.
func resourceIndent(width int) int {
	const indent = 2
	if width <= indent {
		return 0
	}
	var zero MachineResources
	wideBase, narrowBase := zero.baseItems(width), zero.baseItems(width-indent)
	if wideBase[0].label != narrowBase[0].label {
		return 0
	}
	wide, narrow := flowResources(wideBase, width), flowResources(narrowBase, width-indent)
	if len(wide) != len(narrow) || countResources(wide) != countResources(narrow) {
		return 0
	}
	return indent
}

func countResources(rows []resourceRow) int {
	n := 0
	for _, row := range rows {
		n += len(row.items)
	}
	return n
}

// rows lists the machine's rows, the most useful numbers first: LOAD, CPU,
// MEM and DISK, then GPU and VRAM. What does not fit in limit rows is left out.
func (r *MachineResources) rows(width, limit int) []resourceRow {
	if r == nil || r.Off || width <= 0 {
		return nil
	}
	var rows []resourceRow
	if len(r.Script) > 0 && !r.Stale {
		for _, line := range r.Script {
			rows = append(rows, resourceRow{script: line})
		}
	} else {
		base, gpus := r.baseItems(width), r.gpuItems(width)
		rows = flowResources(append(base[:len(base):len(base)], gpus...), width)
		if len(rows) > 1 {
			// The GPUs start their own row unless everything fits in one.
			rows = append(flowResources(base, width), flowResources(gpus, width)...)
		}
	}
	return rows[:min(len(rows), limit)]
}

func (r *MachineResources) baseItems(width int) []resourceItem {
	full := []resourceItem{r.loadItem("LOAD "), r.percentItem("CPU ", r.CPU), r.percentItem("MEM ", r.Memory), r.diskItem("DISK ")}
	if slotsWidth(full) <= width {
		return full
	}
	return []resourceItem{r.loadItem("L"), r.percentItem("C", r.CPU), r.percentItem("M", r.Memory), r.diskItem("D ")}
}

func slotsWidth(items []resourceItem) int {
	if len(items) == 0 {
		return 0
	}
	w := len(items) - 1
	for _, item := range items {
		w += item.slot
	}
	return w
}

func (r *MachineResources) loadItem(label string) resourceItem {
	value := unknownResource
	if r.Load != nil && !r.Stale && !math.IsNaN(*r.Load) && !math.IsInf(*r.Load, 0) && *r.Load >= 0 {
		n := 999
		if *r.Load < 999 {
			n = int(math.Round(*r.Load))
		}
		value = resourceValue{text: strconv.Itoa(n)}
	}
	return resourceItem{label, []resourceValue{value}, len(label) + len("999")}
}

func (r *MachineResources) diskItem(label string) resourceItem {
	free := unknownResource
	if d := r.Disk; d != nil && !r.Stale {
		free = resourceValue{formatFree(d.Free), d.Free < d.Total/20}
	}
	return resourceItem{label, []resourceValue{free}, len(label) + ansi.StringWidth(freePrefix) + len("999G")}
}

func (r *MachineResources) percentItem(label string, values ...*int) resourceItem {
	item := resourceItem{label: label, slot: len(label) + len(values)*len("100%") + max(0, len(values)-1)}
	for _, v := range values {
		value := unknownResource
		if v != nil && !r.Stale {
			value = resourceValue{strconv.Itoa(*v) + "%", *v >= 90}
		}
		item.values = append(item.values, value)
	}
	return item
}

// gpuItems shows several GPUs as "GPU 98%/0%", in the driver's order. When
// they do not fit in the width, it shows their averages and says so.
func (r *MachineResources) gpuItems(width int) []resourceItem {
	if len(r.GPUs) == 0 {
		return nil
	}
	var use, memory []*int
	for _, g := range r.GPUs {
		use, memory = append(use, g.Use), append(memory, g.Memory)
	}
	items := []resourceItem{r.percentItem("GPU ", use...), r.percentItem("VRAM ", memory...)}
	if len(r.GPUs) > 1 && items[1].slot > width {
		items = []resourceItem{r.percentItem("GPU avg ", average(use)), r.percentItem("VRAM avg ", average(memory))}
	}
	return items
}

func average(values []*int) *int {
	sum := 0
	for _, v := range values {
		if v == nil {
			return nil
		}
		sum += *v
	}
	mean := (sum + len(values)/2) / len(values)
	return &mean
}

const freePrefix = "残"

func formatFree(bytes uint64) string {
	const gib = 1 << 30
	switch free := float64(bytes) / gib; {
	case free < 9.95:
		return fmt.Sprintf("%s%.1fG", freePrefix, free)
	case free < 999.5:
		return fmt.Sprintf("%s%.0fG", freePrefix, free)
	case free < 9.95*1024:
		return fmt.Sprintf("%s%.1fT", freePrefix, free/1024)
	default:
		return fmt.Sprintf("%s%.0fT", freePrefix, free/1024)
	}
}

// flowResources puts items on as few rows as their slots allow, in order. An
// item wider than the row is left out rather than cut.
func flowResources(items []resourceItem, width int) []resourceRow {
	var rows []resourceRow
	left := 0
	for _, item := range items {
		if item.slot > width {
			continue
		}
		if len(rows) == 0 || left < 1+item.slot {
			rows = append(rows, resourceRow{})
			left = width + 1
		}
		last := &rows[len(rows)-1]
		last.items = append(last.items, item)
		left -= 1 + item.slot
	}
	return rows
}

func (r *resourceRow) draw(f *Frame, x, y, width int) {
	end := x + width
	x += r.indent
	if r.script != "" {
		drawANSIText(f, x, y, end, r.script, uv.Style{Fg: f.Palette.Text})
		return
	}
	for _, item := range r.items {
		dim := uv.Style{Fg: f.Palette.Dim}
		at := f.Text(x, y, item.label, dim, end)
		for i, value := range item.values {
			if i > 0 {
				at = f.Text(at, y, "/", dim, end)
			}
			style := uv.Style{Fg: f.Palette.Text}
			switch {
			case value == unknownResource:
				style = dim
			case value.warn:
				style.Fg = f.Palette.Yellow
			}
			at = f.Text(at, y, value.text, style, end)
		}
		x += item.slot + 1
	}
}
