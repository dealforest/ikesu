package tui

import (
	"bytes"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/runtime"
)

func TestInputToPaneRefusesAnythingButPlainInput(t *testing.T) {
	app := NewApp(model.New(t.TempDir(), 80, 24), runtime.NewSupervisor(), &bytes.Buffer{}, "")
	viewer := app.NewViewer(&bytes.Buffer{}, 80, 24, nil)
	pane := 0
	viewer.with(app, func(ui *App) { pane = ui.focusedPane() })
	if !viewer.InputToPane(app, []byte("x"), pane) || !viewer.InputToPane(app, []byte("j"), pane) {
		t.Fatal("a letter for the focused pane is refused")
	}
	if viewer.InputToPane(app, []byte("x"), pane+1) {
		t.Fatal("a key for another pane is taken")
	}
	if viewer.InputToPane(app, []byte("\x02"), pane) {
		t.Fatal("the prefix is taken")
	}
	viewer.with(app, func(ui *App) {
		if ui.prefix {
			t.Fatal("a refused key had an effect")
		}
		ui.sidebarConfig.UI.NativeMenus = true
	})
	for _, key := range []string{"\x1b[20~", "\x1b[21~"} { // the phone's space keys, bound nowhere
		if viewer.InputToPane(app, []byte(key), pane) {
			t.Fatalf("%q is taken", key)
		}
	}
	for name, set := range map[string]func(*App, bool){
		"prefix":   func(ui *App, on bool) { ui.prefix = on },
		"resize":   func(ui *App, on bool) { ui.resizeMode = on },
		"navigate": func(ui *App, on bool) { ui.workspaceNavigate = on },
		"copy": func(ui *App, on bool) {
			if ui.cm = nil; on {
				ui.cm = &copyMode{}
			}
		},
		"help": func(ui *App, on bool) {
			if ui.help = nil; on {
				ui.help = &helpView{}
			}
		},
	} {
		viewer.with(app, func(ui *App) { set(ui, true) })
		if viewer.InputToPane(app, []byte("x"), pane) {
			t.Errorf("%s: the key is taken", name)
		}
		viewer.with(app, func(ui *App) { set(ui, false) })
	}
}

// A new server asks the terminal for its colors; Escape then stays in the
// framer once more, and must not make the next key look like a sequence.
func TestInputToPaneAfterEscapeDuringAColorReport(t *testing.T) {
	app := NewApp(model.New(t.TempDir(), 80, 24), runtime.NewSupervisor(), &bytes.Buffer{}, "")
	viewer := app.NewViewer(&bytes.Buffer{}, 80, 24, nil)
	pane := 0
	viewer.with(app, func(ui *App) { pane, ui.fr.ColorReportPending = ui.focusedPane(), true })
	if !viewer.InputToPane(app, []byte("\x1b"), pane) || !viewer.InputToPane(app, []byte("z"), pane) {
		t.Fatal("the key after Escape is refused")
	}
}

// The key does not wait for a focus frame, during which the focus could move.
func TestInputToPaneDoesNotWaitForAFrame(t *testing.T) {
	app := NewApp(model.New(t.TempDir(), 80, 24), runtime.NewSupervisor(), &bytes.Buffer{}, "")
	viewer := app.NewViewer(&bytes.Buffer{}, 80, 24, nil)
	viewer.Input(app, []byte("\x1b[Ia"))
	if len(viewer.heldKeys) != 1 {
		t.Fatal("the key before does not wait for the frame")
	}
	pane := 0
	viewer.with(app, func(ui *App) { pane = ui.focusedPane() })
	if !viewer.InputToPane(app, []byte("b"), pane) || len(viewer.heldKeys) != 0 || time.Now().Before(viewer.focusUntil) {
		t.Fatalf("held %d keys", len(viewer.heldKeys))
	}
	viewer.Rendered(app, render.Output{}, viewer.FocusEpoch())
}
