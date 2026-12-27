package vt

import (
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/charmbracelet/x/ansi"
)

func TestEachPrintableASCIIIsFlushedWhenWriteEnds(t *testing.T) {
	term := newTestTerminal(t, ansi.DEL-ansi.SP, 1)
	for b := byte(ansi.SP); b < ansi.DEL; b++ {
		term.Write([]byte{b})
		x := int(b - ansi.SP)
		if cell := term.CellAt(x, 0); cell == nil || cell.Content != string(b) || cell.Width != 1 {
			t.Fatalf("byte=%x cell=%v", b, cell)
		}
	}
}

// A combining mark belongs to the character before it, however that character
// arrived. The printable-ASCII path used to write its cell immediately, which
// left a following mark with nowhere to go: it became a zero-width cell of its
// own, and the next write or erase destroyed it.
func TestCombiningMarkJoinsPrecedingASCII(t *testing.T) {
	for _, tc := range []struct {
		name  string
		input string
		want  []string
	}{
		{"bare", "bcé", []string{"b", "c", "é"}},
		{"then erase", "bcé\x1b[K", []string{"b", "c", "é"}},
		{"then another character", "bcéx", []string{"b", "c", "é", "x"}},
		{"several in a row", "áb́c", []string{"á", "b́", "c"}},
		{"mark on a wide character", "世́x", []string{"世́", "", "x"}},
		{"emoji with a modifier", "\U0001f44b\U0001f3ffx", []string{"\U0001f44b\U0001f3ff", "", "x"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			term := newTestTerminal(t, 10, 1)
			term.WriteString(tc.input)
			for x, want := range tc.want {
				cell := term.CellAt(x, 0)
				if cell == nil {
					t.Fatalf("cell %d: nil", x)
				}
				if cell.Content != want {
					t.Errorf("cell %d: got %q, want %q", x, cell.Content, want)
				}
			}
		})
	}
}

// A character is held back until the next one arrives, so it has to be flushed
// when the write ends or a caller reading the screen would not see it.
func TestLastCharacterIsFlushedWhenTheWriteEnds(t *testing.T) {
	term := newTestTerminal(t, 10, 1)
	term.WriteString("hi")
	for x, want := range []string{"h", "i"} {
		if cell := term.CellAt(x, 0); cell == nil || cell.Content != want {
			t.Errorf("cell %d: got %v, want %q", x, cell, want)
		}
	}
}

// A write can end inside a character. A cluster that joins whatever comes next
// waits for the rest, so the screen is the same as with one write, for whole
// and for broken UTF-8.
func TestPrependWaitsForACharacterCutByTheWriteEnd(t *testing.T) {
	for name, input := range map[string]string{
		"digit":           "\u06dd\u0661x",
		"broken sequence": "\u06dd\xdb0x",
		"after a kanji":   "\u754c\u06dd\xdb0x",
	} {
		for cut := 1; cut < len(input); cut++ {
			if utf8.RuneStart(input[cut]) && input[cut] >= utf8.RuneSelf {
				continue // between two whole characters the write end still flushes
			}
			whole, pieces := newTestTerminal(t, 10, 1), newTestTerminal(t, 10, 1)
			whole.WriteString(input)
			pieces.WriteString(input[:cut])
			pieces.WriteString(input[cut:])
			if a, b := whole.CursorPosition(), pieces.CursorPosition(); a != b {
				t.Errorf("%s cut at %d: cursor %v in one write, %v in pieces", name, cut, a, b)
			}
			for x := range 5 {
				a, b := whole.CellAt(x, 0), pieces.CellAt(x, 0)
				if (a == nil) != (b == nil) || a != nil && a.Content != b.Content {
					t.Errorf("%s cut at %d: cell %d is %v in one write, %v in pieces", name, cut, x, a, b)
				}
			}
		}
	}
}

// Any other complete character is on the screen when the write ends, also when
// the first bytes of the next one came with it.
func TestCompleteCharacterIsShownBeforeACutOne(t *testing.T) {
	for _, first := range []string{"7", "\u754c", "e\u0301"} {
		term := newTestTerminal(t, 10, 1)
		term.WriteString(first + "\u754c"[:1])
		if cell := term.CellAt(0, 0); cell == nil || cell.Content != first {
			t.Errorf("%q followed by a cut character: got %v", first, cell)
		}
	}
}

// A single shift applies to one character, and the character it applies to may
// be a cluster no charset has a mapping for. Taking the shift only when the
// mapping happens left it set, and it landed on the character after.
func TestSingleShiftDoesNotLeakPastACluster(t *testing.T) {
	for _, tc := range []struct {
		name  string
		input string
		want  []string
	}{
		// SS2, then a cluster, then a plain character. The cluster has no
		// mapping; the "b" must not be drawn from the shifted set.
		{"cluster then plain", "\x1b*0\x8eáb", []string{"á", "b"}},
		// The same shift with a mappable character, to show it still applies.
		{"plain then plain", "\x1b*0\x8eab", []string{"▒", "b"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			term := newTestTerminal(t, 10, 1)
			term.WriteString(tc.input)
			for x, want := range tc.want {
				if cell := term.CellAt(x, 0); cell == nil || cell.Content != want {
					t.Errorf("cell %d: got %v, want %q", x, cell, want)
				}
			}
		})
	}
}

// A run of combining marks is one cluster that keeps growing. Asking where its
// boundaries are on every character costs the length of the buffer each time,
// which is quadratic: 64KB of marks took six seconds before this was a single
// segmentation at the end of the run.
//
// The budget below is thousands of times the linear cost and a fraction of the
// quadratic one, so it says which of the two is in place without being a
// stopwatch on the machine it runs on.
func TestLongClusterRunStaysLinear(t *testing.T) {
	input := "a" + strings.Repeat("́", 32*1024)

	done := make(chan time.Duration, 1)
	go func() {
		term := NewEmulator(80, 24)
		start := time.Now()
		term.WriteString(input)
		done <- time.Since(start)
	}()

	select {
	case elapsed := <-done:
		t.Logf("%d bytes in %v", len(input), elapsed)
	case <-time.After(10 * time.Second):
		t.Fatalf("writing %d bytes of one cluster did not finish in 10s", len(input))
	}
}

// A string that a character cuts short has no handler to end the cluster before
// it: the character still does not join what was printed before the string.
func TestCutShortStringSeparatesCharacters(t *testing.T) {
	for name, cut := range map[string]string{
		"SOS": "\x980", "ESC SOS": "\x1bX0", "APC": "\x1b_0", "DCS": "\x1bP0",
		"canceled OSC": "\x1b]2;a\x18", "canceled DCS": "\x1bPqa\x18",
	} {
		input := "0" + cut + "\ufe0f"
		whole, pieces := newTestTerminal(t, 10, 1), newTestTerminal(t, 10, 1)
		whole.WriteString(input)
		for _, part := range []string{input[:1], input[1 : len(input)-3], input[len(input)-3:]} {
			pieces.WriteString(part)
		}
		if a, b := whole.CursorPosition(), pieces.CursorPosition(); a != b {
			t.Errorf("%s: cursor %v in one write, %v in pieces", name, a, b)
		}
		if cell := whole.CellAt(0, 0); cell == nil || cell.Content != "0" || cell.Width != 1 {
			t.Errorf("%s: the first cell is %+v", name, cell)
		}
	}
}
