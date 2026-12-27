package vt

import (
	"io"
	"testing"
)

// A sequence that a character cuts short still stands between the characters
// around it, also when a write ends inside the sequence.
func TestCharacterAfterACutShortSequenceIsItsOwn(t *testing.T) {
	const selector = "\ufe0f" // would make "0" two cells wide
	for name, start := range map[string]string{"DCS": "\x900", "ESC DCS": "\x1bP0", "OSC": "\x1b]0"} {
		for _, writes := range [][]string{{"00" + start + "\x18" + selector}, {"00" + start, "\x18" + selector}, {"00" + start + selector + "\x1b\\"}, {"00" + start, selector + "\x1b\\"}} {
			e := NewEmulator(9, 2)
			e.SetResponseWriter(io.Discard)
			for _, w := range writes {
				_, _ = e.Write([]byte(w))
			}
			if c := e.CellAt(1, 0); c == nil || c.Content != "0" || c.Width != 1 {
				t.Errorf("%s %q: the character before it is %+v", name, writes, c)
			}
		}
	}
}
