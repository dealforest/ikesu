package vt

import "testing"

// The screen that is not shown keeps its cursor inside when the terminal
// shrinks (found by FuzzEmulatorWrite: cursor (12,1) outside 7x2).
func TestShrinkingMovesTheCursorOfTheHiddenScreen(t *testing.T) {
	for _, mode := range []string{"47", "1047", "1049"} {
		for _, hidden := range []string{"main", "alternate"} {
			e := NewEmulator(20, 4)
			write := func(s string) {
				if _, err := e.Write([]byte(s)); err != nil {
					t.Fatal(err)
				}
			}
			enter, leave := "\x1b[?"+mode+"h", "\x1b[?"+mode+"l"
			if hidden == "main" {
				write("\x1b[4;13H" + enter)
			} else {
				write(enter + "\x1b[4;13H" + leave)
			}
			e.Resize(7, 2)
			if hidden == "main" {
				write(leave)
			} else {
				write(enter)
			}
			if p := e.CursorPosition(); p.X >= 7 || p.Y >= 2 {
				t.Errorf("mode %s, hidden %s screen: cursor %v outside 7x2", mode, hidden, p)
			}
		}
	}
}
