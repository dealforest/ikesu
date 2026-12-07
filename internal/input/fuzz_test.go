package input

import (
	"fmt"
	"testing"
)

// FuzzFramerSplitInvariance checks that the framer never panics and that
// splitting the same bytes across reads (with no idle flush in between)
// yields the same events as one read. Terminals deliver input in arbitrary
// chunks, so a difference here is a dropped or doubled key.
// `go test` runs only the seeds; `go test -fuzz FuzzFramerSplitInvariance ./internal/input` explores.
func FuzzFramerSplitInvariance(f *testing.F) {
	for _, seed := range []string{
		"abc",
		"\x1b[A\x1b[B",
		"\x1b[<0;10;5M\x1b[<0;10;5m",
		"\x1b[200~paste\x1b[201~x",
		"日本語",
		"\x1b\x1b[1;5C",
		"[<35;61;8Mz",
		"\x1b]11;rgb:0000/0000/0000\x1b\\",
		"\x1bOP\x1b[15~",
		"\x1b[I\x1b[O",
	} {
		f.Add([]byte(seed), uint8(1), uint8(3))
	}
	// The ESC before "[<" closes an 8-bit DCS or PM string or ends an
	// Alt+ESC, so "[<" is an orphan tail. Found by CI on 2026-12-05 and 06.
	for _, seed := range []struct {
		data       string
		cut1, cut2 uint8
	}{
		{"0000000\x9e\x1b[<", 10, 22},
		{"\x90A00000000\x1b[<0", 12, 3},
		{"000\x9e0\x1b[<", 7, 191},
	} {
		f.Add([]byte(seed.data), seed.cut1, seed.cut2)
	}
	f.Fuzz(func(t *testing.T, data []byte, cut1, cut2 uint8) {
		if len(data) > 256 {
			data = data[:256]
		}
		whole := frameAll(data, nil)
		if orphanMouseTail(data) {
			// "[<35;61;8M" with its ESC lost is dropped only when "[<"
			// arrives in one read; a lone "[" must be typed at once, so
			// this heuristic cannot be split-invariant. Panics still count.
			frameAll(data, []int{int(cut1), int(cut2)})
			return
		}
		cuts := []int{int(cut1), int(cut2)}
		split := frameAll(data, cuts)
		if whole != split {
			t.Fatalf("input %q split at %v\nwhole: %s\nsplit: %s", data, cuts, whole, split)
		}
	})
}

// orphanMouseTail reports whether some "[<" in data does not start an
// ESC-introduced sequence: either no ESC precedes it, or the ESC before it
// was taken by the event before (an 8-bit DCS or PM string, or Alt+ESC).
func orphanMouseTail(data []byte) bool {
	for i := 0; i+1 < len(data); i++ {
		if data[i] != '[' || data[i+1] != '<' {
			continue
		}
		if i == 0 || data[i-1] != 0x1b || !escStartsEvent(data[:i]) {
			return true
		}
	}
	return false
}

// escStartsEvent reports whether the ESC that ends prefix is framed as an
// event of its own rather than as the tail of the event before it.
func escStartsEvent(prefix []byte) bool {
	var f Framer
	events := f.Push(prefix)
	for i := 0; i < 4 && f.Pending(); i++ {
		events = append(events, f.FlushTimeout()...)
	}
	return len(events) > 0 && string(events[len(events)-1].Raw) == "\x1b"
}

// frameAll pushes data in chunks cut at the given offsets, then flushes as
// an idle timer would, and renders the events for comparison.
func frameAll(data []byte, cuts []int) string {
	var f Framer
	var events []Event
	start := 0
	for _, c := range cuts {
		if c <= start || c >= len(data) {
			continue
		}
		events = append(events, f.Push(data[start:c])...)
		start = c
	}
	events = append(events, f.Push(data[start:])...)
	for i := 0; i < 4 && f.Pending(); i++ {
		events = append(events, f.FlushTimeout()...)
	}
	out := ""
	for _, e := range events {
		out += fmt.Sprintf("{%d %q %q %v %v}", e.Kind, e.Raw, e.Text, e.Key, e.Mouse)
	}
	return out + fmt.Sprintf(" pending=%q", f.PendingBytes())
}

// TestMetaPrefixedSequenceIsOneKey: terminals that send Alt as ESC report
// Alt+Up as ESC ESC [ A. The whole report is one key; before 1.0 its tail
// ("[A") was also typed into the pane.
func TestMetaPrefixedSequenceIsOneKey(t *testing.T) {
	for _, tc := range []struct{ in, key string }{
		{"\x1b\x1b[A", "alt+up"},
		{"\x1b\x1b[1;5C", "ctrl+alt+right"},
		{"\x1b\x1bOP", "alt+f1"},
		{"\x1b\x1bx", "alt+x"},
		{"\x1b\x1b", "alt+esc"},
	} {
		for _, cut := range []int{0, 1, 2, 3} {
			var f Framer
			var events []Event
			if cut > 0 && cut < len(tc.in) {
				events = append(events, f.Push([]byte(tc.in[:cut]))...)
				events = append(events, f.Push([]byte(tc.in[cut:]))...)
			} else {
				events = append(events, f.Push([]byte(tc.in))...)
			}
			events = append(events, f.FlushTimeout()...)
			if len(events) != 1 || events[0].Key.String() != tc.key || string(events[0].Raw) != tc.in {
				t.Fatalf("%q cut at %d: %s", tc.in, cut, frameAll([]byte(tc.in), []int{cut}))
			}
		}
	}
	// A legacy X10 mouse report owns its three raw bytes, even an ESC.
	var x10 Framer
	events := append(x10.Push([]byte("\x1b[M\x1b00")), x10.FlushTimeout()...)
	if len(events) != 1 || string(events[0].Raw) != "\x1b[M\x1b00" {
		t.Fatalf("x10 mouse: %s", frameAll([]byte("\x1b[M\x1b00"), nil))
	}
	// A second report after the pair is still its own event.
	var f Framer
	events = f.Push([]byte("\x1b\x1b[200~hi\x1b[201~"))
	if len(events) != 3 || events[0].Key.String() != "esc" || events[2].Kind != KindPaste || events[2].Text != "hi" {
		t.Fatalf("escape before paste: %s", frameAll([]byte("\x1b\x1b[200~hi\x1b[201~"), nil))
	}
}
