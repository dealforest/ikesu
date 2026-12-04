package layout

import (
	"fmt"
	"slices"
	"testing"
)

// FuzzLayoutOps runs a byte-coded sequence of layout operations and checks
// the invariants that every operation must keep. `go test` runs only the
// seed corpus; `go test -fuzz FuzzLayoutOps ./internal/layout` explores.
func FuzzLayoutOps(f *testing.F) {
	f.Add([]byte{0, 1, 0, 2, 1, 3})
	f.Add([]byte{0, 0, 0, 0, 0, 0, 0, 0, 10, 10, 10, 4, 4})
	f.Add([]byte{0, 1, 0, 1, 8, 2, 9, 3, 11, 0, 12, 1, 7, 7})
	f.Add([]byte{0, 3, 0, 5, 0, 7, 6, 1, 5, 0, 5, 1, 2, 0, 2, 1})
	f.Add([]byte{0, 0, 13, 0, 0, 1, 13, 1, 13, 2, 13, 3, 3, 0})
	f.Fuzz(func(t *testing.T, script []byte) {
		if err := runLayoutScript(script); err != nil {
			t.Fatal(err)
		}
	})
}

// runLayoutScript applies script two bytes per operation (at most 64
// operations, so each run stays fast enough for minimization) and returns the
// first broken invariant.
func runLayoutScript(script []byte) error {
	{
		if len(script) > 128 {
			script = script[:128]
		}
		l := New(1)
		next := 2
		area := Rect{X: 0, Y: 0, W: 120, H: 40}
		var trace []string
		for i := 0; i+1 < len(script); i += 2 {
			op, arg := script[i]%14, int(script[i+1])
			ids := l.PaneIDs()
			pick := ids[arg%len(ids)]
			switch op {
			case 0:
				ratio := 0.1 + float64(arg%9)/10
				l.SplitAt(pick, Direction(arg%2), next, ratio, arg%3 == 0)
				next++
			case 1:
				l.Close(pick)
			case 2:
				l.Focus(pick)
			case 3:
				l.Cycle(arg%2 == 0)
			case 4:
				l.FocusDir(NavDir(arg%4), area)
			case 5:
				l.SwapLeaves(pick, ids[(arg/2)%len(ids)])
			case 6:
				l.Rotate(arg%2 == 0)
			case 7:
				l.Equalize()
			case 8:
				l.MoveToSide(pick, NavDir(arg%4))
			case 9:
				l.ResizeDir(pick, NavDir(arg%4), float64(arg%20)/100)
			case 10:
				l.CyclePresets()
			case 11:
				l.SplitImplicit(Direction(arg%2), next, 0.5, arg%2 == 0)
				next++
			case 12:
				if l.PaneCount() > 1 {
					l.RemoveLeaf(pick)
				}
			case 13:
				l.SplitFocused(Direction(arg%2), next)
				next++
			}
			trace = append(trace, fmt.Sprintf("op%d(%d)", op, arg))
			if err := checkLayoutInvariants(l, area); err != nil {
				return fmt.Errorf("after %v: %w", trace, err)
			}
		}
	}
	return nil
}

func checkLayoutInvariants(l *Layout, area Rect) error {
	leaves := l.LeafIDs()
	if len(leaves) == 0 {
		return fmt.Errorf("layout has no pane")
	}
	if l.PaneCount() != len(leaves) {
		return fmt.Errorf("PaneCount %d, leaves %v", l.PaneCount(), leaves)
	}
	sorted := slices.Clone(leaves)
	slices.Sort(sorted)
	if len(slices.Compact(slices.Clone(sorted))) != len(sorted) {
		return fmt.Errorf("duplicate pane id in tree %v", leaves)
	}
	ids := slices.Clone(l.PaneIDs())
	slices.Sort(ids)
	if !slices.Equal(ids, sorted) {
		return fmt.Errorf("PaneIDs %v is not a permutation of leaves %v", l.PaneIDs(), leaves)
	}
	if !slices.Contains(leaves, l.Focused()) {
		return fmt.Errorf("focus %d is not a pane %v", l.Focused(), leaves)
	}
	panes := l.Panes(area)
	if len(panes) != len(leaves) {
		return fmt.Errorf("Panes returned %d rects for %d panes", len(panes), len(leaves))
	}
	focused, cells := 0, 0
	for i, p := range panes {
		r := p.Rect
		if r.W < 0 || r.H < 0 || r.X < area.X || r.Y < area.Y || r.X+r.W > area.X+area.W || r.Y+r.H > area.Y+area.H {
			return fmt.Errorf("pane %d rect %+v is outside %+v", p.ID, r, area)
		}
		if p.IsFocused {
			focused++
		}
		cells += r.W * r.H
		for _, q := range panes[i+1:] {
			if rectsOverlap(r, q.Rect) {
				return fmt.Errorf("panes %d %+v and %d %+v overlap", p.ID, r, q.ID, q.Rect)
			}
		}
	}
	if focused != 1 {
		return fmt.Errorf("%d panes are marked focused", focused)
	}
	if cells != area.W*area.H {
		return fmt.Errorf("panes cover %d cells, area has %d", cells, area.W*area.H)
	}
	return nil
}

func rectsOverlap(a, b Rect) bool {
	return a.W > 0 && a.H > 0 && b.W > 0 && b.H > 0 &&
		a.X < b.X+b.W && b.X < a.X+a.W && a.Y < b.Y+b.H && b.Y < a.Y+a.H
}
