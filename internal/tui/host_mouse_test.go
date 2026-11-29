package tui

import (
	"bytes"
	"fmt"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/runtime"
	"github.com/kazuph/ikesu/internal/teststate"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestHostMouseNegotiatesOnlyWithSupportAndGeometry(t *testing.T) {
	teststate.Lock(t)
	a := specRuntimeApp(t)
	out, err := os.CreateTemp(t.TempDir(), "host-output")
	if err != nil {
		t.Fatal(err)
	}
	defer out.Close()
	a.out = out
	a.BeginHostMouse(0, 0)
	specFeed(a, "\x1b[?1016;2$y")
	if a.hostPixelMouse {
		t.Fatal("enabled with unknown geometry")
	}
	specFeed(a, "\x1b[6;32;16t")
	if !a.hostPixelMouse || a.cellW != 16 || a.cellH != 32 {
		t.Fatal("cell-size query did not negotiate", a.cellW, a.cellH)
	}
	b, _ := os.ReadFile(out.Name())
	if !strings.Contains(string(b), "\x1b[?1016h") {
		t.Fatal("pixel mode never requested")
	}
	a.BeginHostMouse(1920, 1120)
	if a.hostPixelMouse || a.cellW != 16 || a.cellH != 32 {
		t.Fatal("fresh attach did not reset")
	}
	specFeed(a, "\x1b[?1016;0$y")
	if a.hostPixelMouse {
		t.Fatal("unsupported terminal enabled pixel mouse")
	}
	a.BeginHostMouse(0, 0)
	specFeed(a, "\x1b[4;1120;1920t\x1b[?1016;2$y")
	if !a.hostPixelMouse || a.cellW != 16 || a.cellH != 32 {
		t.Fatal("pixel-size query did not negotiate")
	}
}

func TestSPECHostPixelPrecisionAndCellPaneActualBytes(t *testing.T) {
	teststate.Lock(t)
	for _, pixel := range []bool{false, true} {
		t.Run(fmt.Sprint(pixel), func(t *testing.T) {
			a := specRuntimeApp(t)
			a.BeginHostMouse(1920, 1120)
			specFeed(a, "\x1b[?1016;2$y")
			pid := a.focusedPane()
			inner := a.innerRect(pid)
			path := filepath.Join(t.TempDir(), "received")
			expected := "\x1b[<0;53;133M\x1b[<32;53;133M\x1b[<64;53;133M\x1b[<0;53;133m"
			modes := "\\033[?1003h\\033[?1006h\\033[?1016h"
			if !pixel {
				modes = "\\033[?1003h\\033[?1006h"
				expected = "\x1b[<0;4;5M\x1b[<32;4;5M\x1b[<64;4;5M\x1b[<0;4;5m"
			}
			command := fmt.Sprintf("stty raw -echo; printf '%sREADY'; dd bs=1 count=%d of='%s' 2>/dev/null; exec sleep 60", modes, len(expected), path)
			p, err := a.sup.SpawnWith(pid, a.cwd, inner.W, inner.H, nil, []string{"/bin/sh", "-c", command})
			if err != nil {
				t.Fatal(err)
			}
			specWaitText(t, p, "READY")
			x := inner.X*16 + 53
			y := inner.Y*32 + 133
			for _, ev := range []struct {
				button int
				final  string
			}{{0, "M"}, {32, "M"}, {64, "M"}, {0, "m"}} {
				specFeed(a, fmt.Sprintf("\x1b[<%d;%d;%d%s", ev.button, x, y, ev.final))
			}
			specWaitFile(t, path, []byte(expected))
			if a.mousePixel != nil || a.scroll[pid] != 0 {
				t.Fatal("pixel metadata leaked or host scroll changed")
			}
		})
	}
}

func TestHostMouseCellSizeNotClobberedByPixelSizeReply(t *testing.T) {
	teststate.Lock(t)
	a := specRuntimeApp(t)
	out, err := os.CreateTemp(t.TempDir(), "host-output")
	if err != nil {
		t.Fatal(err)
	}
	defer out.Close()
	a.out = out
	a.st.Cols, a.st.Rows = 160, 40
	// BeginHostMouse queries CSI 16 t then CSI 14 t; padded Ypixel (40*28+80=1200) yields 1200/40=30.
	a.BeginHostMouse(160*14, 40*28+80)
	specFeed(a, "\x1b[6;28;14t\x1b[4;1200;2240t\x1b[?1016;2$y")
	if !a.hostPixelMouse || a.cellW != 14 || a.cellH != 28 {
		t.Fatalf("exact CellSizeEvent clobbered by padded PixelSizeEvent: pixel=%t cell=%dx%d", a.hostPixelMouse, a.cellW, a.cellH)
	}
	// Explicit resize via SetCellPixels still updates cellW/cellH (even for small 1-2px font changes).
	a.SetCellPixels(160*15, 40*30)
	if a.cellW != 15 || a.cellH != 30 {
		t.Fatalf("explicit resize did not update cell geometry: cell=%dx%d", a.cellW, a.cellH)
	}
}

func TestHostMouseResizeRequeriesCellSizeAndAppliesReply(t *testing.T) {
	teststate.Lock(t)
	a := specRuntimeApp(t)
	var out bytes.Buffer
	a.out = &out
	a.st.Cols, a.st.Rows = 160, 40
	a.BeginHostMouse(160*14, 40*28+80)
	specFeed(a, "\x1b[6;28;14t\x1b[4;1200;2240t\x1b[?1016;2$y")
	if a.cellW != 14 || a.cellH != 28 {
		t.Fatalf("initial cell size=%dx%d want 14x28", a.cellW, a.cellH)
	}

	// (1) Standalone window resize with padding: re-queries 16t, uses fallback until reply, restores 14x28 on reply.
	out.Reset()
	a.applyResize(winsize{Cols: 140, Rows: 35, Xpixel: 140 * 14, Ypixel: 35*28 + 70})
	if !strings.Contains(out.String(), "\x1b[16t") {
		t.Fatalf("applyResize did not emit CSI 16t: %q", out.String())
	}
	if a.cellW != 14 || a.cellH != 30 {
		t.Fatalf("fallback before 16t reply=%dx%d want 14x30", a.cellW, a.cellH)
	}
	specFeed(a, "\x1b[6;28;14t\x1b[4;1050;1960t")
	if a.cellW != 14 || a.cellH != 28 {
		t.Fatalf("16t reply did not restore 14x28: %dx%d", a.cellW, a.cellH)
	}

	// (2) Standalone font size change: re-queries 16t, applies new exact 16x32.
	out.Reset()
	a.applyResize(winsize{Cols: 120, Rows: 30, Xpixel: 120 * 16, Ypixel: 30*32 + 60})
	if !strings.Contains(out.String(), "\x1b[16t") {
		t.Fatalf("font resize did not emit CSI 16t: %q", out.String())
	}
	if a.cellW != 16 || a.cellH != 34 {
		t.Fatalf("fallback before font 16t reply=%dx%d want 16x34", a.cellW, a.cellH)
	}
	specFeed(a, "\x1b[6;32;16t")
	if a.cellW != 16 || a.cellH != 32 {
		t.Fatalf("16t reply did not apply new font size 16x32: %dx%d", a.cellW, a.cellH)
	}

	// (3) Viewer.Resize path: re-queries 16t when visible for both window resize and font change.
	st := model.New(t.TempDir(), 160, 40)
	sup := runtime.NewSupervisor()
	defer sup.KillAll()
	host := NewApp(st, sup, &bytes.Buffer{}, t.TempDir())
	var viewerOut bytes.Buffer
	v := host.NewViewer(&viewerOut, 160, 40, nil)
	v.Begin(host, 160*14, 40*28+80)
	v.Input(host, []byte("\x1b[6;28;14t"))
	if v.app.cellW != 14 || v.app.cellH != 28 {
		t.Fatalf("viewer initial cell size=%dx%d want 14x28", v.app.cellW, v.app.cellH)
	}
	viewerOut.Reset()
	v.Resize(host, 140, 35, 140*14, 35*28+70)
	if !strings.Contains(viewerOut.String(), "\x1b[16t") {
		t.Fatalf("Viewer.Resize did not emit CSI 16t: %q", viewerOut.String())
	}
	if v.app.cellW != 14 || v.app.cellH != 30 {
		t.Fatalf("viewer fallback before 16t reply=%dx%d want 14x30", v.app.cellW, v.app.cellH)
	}
	v.Input(host, []byte("\x1b[6;28;14t"))
	if v.app.cellW != 14 || v.app.cellH != 28 {
		t.Fatalf("viewer 16t reply did not restore 14x28: %dx%d", v.app.cellW, v.app.cellH)
	}
	viewerOut.Reset()
	v.Resize(host, 120, 30, 120*16, 30*32+60)
	if !strings.Contains(viewerOut.String(), "\x1b[16t") {
		t.Fatalf("viewer font resize did not emit CSI 16t: %q", viewerOut.String())
	}
	v.Input(host, []byte("\x1b[6;32;16t"))
	if v.app.cellW != 16 || v.app.cellH != 32 {
		t.Fatalf("viewer 16t reply did not apply new font size 16x32: %dx%d", v.app.cellW, v.app.cellH)
	}
}

func TestHostMouseCaptureDisabledStillQueriesCellSizeWithout1016(t *testing.T) {
	teststate.Lock(t)
	captureFalse := false

	// Standalone startup with MouseCapture=false queries 16t without probing/enabling 1016.
	a := specRuntimeApp(t)
	var out bytes.Buffer
	a.out = &out
	a.sidebarConfig.UI.MouseCapture = &captureFalse
	a.BeginHostMouse(0, 0)
	if !strings.Contains(out.String(), MouseOffSeq) {
		t.Fatalf("standalone startup missing MouseOffSeq: %q", out.String())
	}
	if !strings.Contains(out.String(), "\x1b[16t") {
		t.Fatalf("standalone startup with MouseCapture=false did not emit CSI 16t: %q", out.String())
	}
	if strings.Contains(out.String(), "\x1b[?1016$p") {
		t.Fatalf("standalone startup with MouseCapture=false unexpectedly probed 1016: %q", out.String())
	}
	out.Reset()
	specFeed(a, "\x1b[?1016;2$y\x1b[6;28;14t")
	if a.cellW != 14 || a.cellH != 28 || !a.cellExact {
		t.Fatalf("standalone cell size=%dx%d exact=%t want 14x28 true", a.cellW, a.cellH, a.cellExact)
	}
	if strings.Contains(out.String(), "\x1b[?1016h") || a.hostPixelMouse {
		t.Fatalf("MouseCapture=false enabled 1016 mode: hostPixelMouse=%t out=%q", a.hostPixelMouse, out.String())
	}

	// Viewer startup and re-show with MouseCapture=false also query 16t without 1016.
	st := model.New(t.TempDir(), 160, 40)
	st.SidebarVisible = false
	sup := runtime.NewSupervisor()
	defer sup.KillAll()
	host := NewApp(st, sup, &bytes.Buffer{}, t.TempDir())
	var viewerOut bytes.Buffer
	v := host.NewViewer(&viewerOut, 160, 40, nil)
	v.app.sidebarConfig.UI.MouseCapture = &captureFalse
	v.Begin(host, 0, 0)
	if !strings.Contains(viewerOut.String(), "\x1b[16t") || strings.Contains(viewerOut.String(), "\x1b[?1016$p") {
		t.Fatalf("viewer startup with MouseCapture=false wrong queries: %q", viewerOut.String())
	}
	v.SetVisible(host, false)
	viewerOut.Reset()
	v.SetVisible(host, true)
	if !strings.Contains(viewerOut.String(), "\x1b[16t") || strings.Contains(viewerOut.String(), "\x1b[?1016$p") {
		t.Fatalf("viewer reshow with MouseCapture=false wrong queries: %q", viewerOut.String())
	}
	viewerOut.Reset()
	v.Input(host, []byte("\x1b[?1016;2$y\x1b[6;28;14t"))
	if v.app.cellW != 14 || v.app.cellH != 28 || !v.app.cellExact || v.app.hostPixelMouse || strings.Contains(viewerOut.String(), "\x1b[?1016h") {
		t.Fatalf("viewer reshow reply mismatch: cell=%dx%d exact=%t pixel=%t out=%q", v.app.cellW, v.app.cellH, v.app.cellExact, v.app.hostPixelMouse, viewerOut.String())
	}
}

func TestHostMouseResizeInvalidatesStaleExactAcrossZeroPartialAndLate14t(t *testing.T) {
	teststate.Lock(t)

	// Standalone path
	a := specRuntimeApp(t)
	var out bytes.Buffer
	a.out = &out
	a.BeginHostMouse(80*10, 32*20)
	specFeed(a, "\x1b[6;28;14t")
	if a.cellW != 14 || a.cellH != 28 || !a.cellExact {
		t.Fatalf("initial exact=%dx%d exact=%t want 14x28 true", a.cellW, a.cellH, a.cellExact)
	}

	// Zero pixels on resize drops cellExact immediately, retains rough cell size, queries 16t+14t, and accepts late 14t.
	out.Reset()
	a.applyResize(winsize{Cols: 80, Rows: 32, Xpixel: 0, Ypixel: 0})
	if a.cellW != 14 || a.cellH != 28 || a.cellExact {
		t.Fatalf("standalone zero-pixel resize state=%dx%d exact=%t want 14x28 false", a.cellW, a.cellH, a.cellExact)
	}
	if !strings.Contains(out.String(), "\x1b[16t\x1b[14t") {
		t.Fatalf("standalone zero-pixel resize did not emit 16t+14t: %q", out.String())
	}
	specFeed(a, "\x1b[4;640;1280t")
	if a.cellW != 16 || a.cellH != 20 || a.cellExact {
		t.Fatalf("standalone late 14t after zero resize=%dx%d exact=%t want 16x20 false", a.cellW, a.cellH, a.cellExact)
	}

	// Missing Y axis drops cellExact, updates X from winsize while keeping rough Y, and accepts late 14t.
	specFeed(a, "\x1b[6;28;14t")
	a.applyResize(winsize{Cols: 80, Rows: 32, Xpixel: 80 * 12, Ypixel: 0})
	if a.cellW != 12 || a.cellH != 28 || a.cellExact {
		t.Fatalf("standalone partial-X resize=%dx%d exact=%t want 12x28 false", a.cellW, a.cellH, a.cellExact)
	}
	specFeed(a, "\x1b[4;640;960t")
	if a.cellW != 12 || a.cellH != 20 {
		t.Fatalf("standalone late 14t after partial-X resize=%dx%d want 12x20", a.cellW, a.cellH)
	}

	// Missing X axis drops cellExact, updates Y from winsize while keeping rough X, and accepts late 14t.
	specFeed(a, "\x1b[6;28;14t")
	a.applyResize(winsize{Cols: 80, Rows: 32, Xpixel: 0, Ypixel: 32 * 22})
	if a.cellW != 14 || a.cellH != 22 || a.cellExact {
		t.Fatalf("standalone partial-Y resize=%dx%d exact=%t want 14x22 false", a.cellW, a.cellH, a.cellExact)
	}
	specFeed(a, "\x1b[4;704;800t")
	if a.cellW != 10 || a.cellH != 22 {
		t.Fatalf("standalone late 14t after partial-Y resize=%dx%d want 10x22", a.cellW, a.cellH)
	}

	// Viewer path
	st := model.New(t.TempDir(), 80, 32)
	st.SidebarVisible = false
	sup := runtime.NewSupervisor()
	defer sup.KillAll()
	host := NewApp(st, sup, &bytes.Buffer{}, t.TempDir())
	var viewerOut bytes.Buffer
	v := host.NewViewer(&viewerOut, 80, 32, nil)
	v.Begin(host, 80*10, 32*20)
	v.Input(host, []byte("\x1b[6;28;14t"))
	if v.app.cellW != 14 || v.app.cellH != 28 || !v.app.cellExact {
		t.Fatalf("viewer initial exact=%dx%d exact=%t want 14x28 true", v.app.cellW, v.app.cellH, v.app.cellExact)
	}

	viewerOut.Reset()
	v.Resize(host, 80, 32, 0, 0)
	if v.app.cellW != 14 || v.app.cellH != 28 || v.app.cellExact {
		t.Fatalf("viewer zero-pixel resize state=%dx%d exact=%t want 14x28 false", v.app.cellW, v.app.cellH, v.app.cellExact)
	}
	if !strings.Contains(viewerOut.String(), "\x1b[16t\x1b[14t") {
		t.Fatalf("viewer zero-pixel resize did not emit 16t+14t: %q", viewerOut.String())
	}
	v.Input(host, []byte("\x1b[4;640;1280t"))
	if v.app.cellW != 16 || v.app.cellH != 20 || v.app.cellExact {
		t.Fatalf("viewer late 14t after zero resize=%dx%d exact=%t want 16x20 false", v.app.cellW, v.app.cellH, v.app.cellExact)
	}

	v.Input(host, []byte("\x1b[6;28;14t"))
	v.Resize(host, 80, 32, 80*12, 0)
	if v.app.cellW != 12 || v.app.cellH != 28 || v.app.cellExact {
		t.Fatalf("viewer partial-X resize=%dx%d exact=%t want 12x28 false", v.app.cellW, v.app.cellH, v.app.cellExact)
	}
	v.Input(host, []byte("\x1b[4;640;960t"))
	if v.app.cellW != 12 || v.app.cellH != 20 {
		t.Fatalf("viewer late 14t after partial-X resize=%dx%d want 12x20", v.app.cellW, v.app.cellH)
	}

	v.Input(host, []byte("\x1b[6;28;14t"))
	v.Resize(host, 80, 32, 0, 32*22)
	if v.app.cellW != 14 || v.app.cellH != 22 || v.app.cellExact {
		t.Fatalf("viewer partial-Y resize=%dx%d exact=%t want 14x22 false", v.app.cellW, v.app.cellH, v.app.cellExact)
	}
	v.Input(host, []byte("\x1b[4;704;800t"))
	if v.app.cellW != 10 || v.app.cellH != 22 {
		t.Fatalf("viewer late 14t after partial-Y resize=%dx%d want 10x22", v.app.cellW, v.app.cellH)
	}
}

func TestHostMouseZeroPixelResizeClickDragAndZeroCellDrop(t *testing.T) {
	teststate.Lock(t)

	// Standalone: pixel mouse active, zero-pixel resize keeps rough 14x28 so click + drag do not panic or divide by zero.
	a := specRuntimeApp(t)
	var out bytes.Buffer
	a.out = &out
	a.BeginHostMouse(80*14, 32*28)
	specFeed(a, "\x1b[?1016;2$y\x1b[6;28;14t")
	if !a.hostPixelMouse {
		t.Fatal("expected hostPixelMouse=true")
	}
	a.applyResize(winsize{Cols: 80, Rows: 32, Xpixel: 0, Ypixel: 0})
	a.st.SidebarVisible = true
	a.st.SidebarSize = 26
	a.st.SidebarHidden = false
	divX := a.st.SidebarArea().W - 1
	click := input.Event{Kind: input.KindMouseClick, Mouse: uv.Mouse{X: divX*14 + 5, Y: 5*28 + 5, Button: uv.MouseLeft}}
	drag1 := input.Event{Kind: input.KindMouseMotion, Mouse: uv.Mouse{X: (divX+4)*14 + 5, Y: 5*28 + 5, Button: uv.MouseLeft}}
	drag2 := input.Event{Kind: input.KindMouseMotion, Mouse: uv.Mouse{X: (divX+8)*14 + 5, Y: 5*28 + 5, Button: uv.MouseLeft}}
	rel := input.Event{Kind: input.KindMouseRelease, Mouse: uv.Mouse{X: (divX+8)*14 + 5, Y: 5*28 + 5, Button: uv.MouseLeft}}
	a.dispatchInputEvents([]input.Event{click, drag1, drag2, rel}, func(ev input.Event) {
		a.resizeInput(ev, func() { a.onInput(ev) })
	})
	if a.st.SidebarSize <= 26 {
		t.Fatalf("expected sidebar divider drag to succeed using rough cell size after 0px resize, SidebarSize=%d", a.st.SidebarSize)
	}

	// Defensive zero-cell guard: if cellW or cellH is 0 while hostPixelMouse=true, standalone drops click & drag without panic, then resumes after 16t.
	for _, partial := range [][2]int{{0, 0}, {14, 0}, {0, 28}} {
		a.cellW, a.cellH = partial[0], partial[1]
		a.sidebarGesture = &sidebarGesture{divider: true, x: divX}
		delivered := 0
		a.dispatchInputEvents([]input.Event{click, drag1, drag2, rel}, func(ev input.Event) {
			delivered++
			a.resizeInput(ev, func() { a.onInput(ev) })
		})
		a.onInput(click)
		if delivered != 0 || a.sidebarGesture.moved {
			t.Fatalf("zero/partial cell (%dx%d) delivered=%d moved=%t want 0, false", partial[0], partial[1], delivered, a.sidebarGesture.moved)
		}
		a.sidebarGesture = nil
	}
	specFeed(a, "\x1b[6;28;14t")
	a.dispatchInputEvents([]input.Event{click, rel}, func(ev input.Event) {
		a.resizeInput(ev, func() { a.onInput(ev) })
	})

	// Viewer: zero-pixel resize + defensive 0-cell drop + recovery after 16t.
	st := model.New(t.TempDir(), 160, 40)
	st.SidebarVisible = true
	st.SidebarSize = 26
	sup := runtime.NewSupervisor()
	defer sup.KillAll()
	host := NewApp(st, sup, &bytes.Buffer{}, t.TempDir())
	var viewerOut bytes.Buffer
	v := host.NewViewer(&viewerOut, 160, 40, nil)
	v.Begin(host, 160*14, 40*28)
	v.Input(host, []byte("\x1b[?1016;2$y\x1b[6;28;14t"))
	v.Resize(host, 160, 40, 0, 0)
	var vDivX int
	v.with(host, func(ui *App) { vDivX = ui.st.SidebarArea().W - 1 })
	v.Input(host, []byte(fmt.Sprintf("\x1b[<0;%d;%dM\x1b[<32;%d;%dM\x1b[<0;%d;%dm", vDivX*14+5, 5*28+5, (vDivX+4)*14+5, 5*28+5, (vDivX+4)*14+5, 5*28+5)))
	var afterViewerSize int
	v.with(host, func(ui *App) { afterViewerSize = ui.st.SidebarSize })
	if afterViewerSize <= 26 {
		t.Fatalf("viewer drag after 0px resize did not apply: SidebarSize=%d", afterViewerSize)
	}
	var beforeAreaX int
	v.with(host, func(ui *App) {
		beforeAreaX = ui.st.SidebarArea().W - 1
		ui.cellW, ui.cellH = 0, 0
	})
	v.Input(host, []byte(fmt.Sprintf("\x1b[<0;%d;%dM\x1b[<32;%d;%dM\x1b[<0;%d;%dm", beforeAreaX*14+5, 5*28+5, 14*5, 5*28+5, 14*5, 5*28+5)))
	var droppedViewerSize int
	v.with(host, func(ui *App) { droppedViewerSize = ui.st.SidebarSize })
	if droppedViewerSize != afterViewerSize {
		t.Fatalf("viewer with 0x0 cell should drop pixel mouse: SidebarSize=%d want %d", droppedViewerSize, afterViewerSize)
	}
	v.Input(host, []byte("\x1b[6;28;14t"))
	if v.app.cellW != 14 || v.app.cellH != 28 {
		t.Fatalf("viewer did not recover cell size from 16t: %dx%d", v.app.cellW, v.app.cellH)
	}
}

func TestHostMouseResize14tOnlyAnd16tPrecedence(t *testing.T) {
	teststate.Lock(t)

	// Standalone starting at 0x0: resize with 0px queries both 16t and 14t; 14t-only restores positive size; 16t wins either order.
	a := specRuntimeApp(t)
	var out bytes.Buffer
	a.out = &out
	a.BeginHostMouse(0, 0)
	a.applyResize(winsize{Cols: 80, Rows: 32, Xpixel: 0, Ypixel: 0})
	specFeed(a, "\x1b[4;640;1280t") // 16x20 on 80x32
	if a.cellW != 16 || a.cellH != 20 || a.cellExact {
		t.Fatalf("initial 14t-only=%dx%d exact=%t want 16x20 false", a.cellW, a.cellH, a.cellExact)
	}
	out.Reset()
	a.applyResize(winsize{Cols: 80, Rows: 32, Xpixel: 0, Ypixel: 0})
	if !strings.Contains(out.String(), "\x1b[16t\x1b[14t") {
		t.Fatalf("resize did not query both 16t and 14t: %q", out.String())
	}
	specFeed(a, "\x1b[4;704;960t") // 12x22
	if a.cellW != 12 || a.cellH != 22 || a.cellExact {
		t.Fatalf("second 14t-only=%dx%d exact=%t want 12x22 false", a.cellW, a.cellH, a.cellExact)
	}
	// If 16t arrives before 14t, 16t wins; if after, 16t also wins.
	specFeed(a, "\x1b[6;28;14t\x1b[4;704;960t")
	if a.cellW != 14 || a.cellH != 28 || !a.cellExact {
		t.Fatalf("16t before 14t clobbered: %dx%d exact=%t", a.cellW, a.cellH, a.cellExact)
	}

	// Viewer starting at 0x0 with 14t-only then 16t precedence.
	st := model.New(t.TempDir(), 80, 32)
	st.SidebarVisible = false
	sup := runtime.NewSupervisor()
	defer sup.KillAll()
	host := NewApp(st, sup, &bytes.Buffer{}, t.TempDir())
	var viewerOut bytes.Buffer
	v := host.NewViewer(&viewerOut, 80, 32, nil)
	v.Begin(host, 0, 0)
	v.Input(host, []byte("\x1b[4;640;1280t"))
	if v.app.cellW != 16 || v.app.cellH != 20 {
		t.Fatalf("viewer initial 14t-only=%dx%d want 16x20", v.app.cellW, v.app.cellH)
	}
	viewerOut.Reset()
	v.Resize(host, 80, 32, 0, 0)
	if !strings.Contains(viewerOut.String(), "\x1b[16t\x1b[14t") {
		t.Fatalf("viewer resize did not query both 16t and 14t: %q", viewerOut.String())
	}
	v.Input(host, []byte("\x1b[4;704;960t"))
	if v.app.cellW != 12 || v.app.cellH != 22 {
		t.Fatalf("viewer 14t-only after resize=%dx%d want 12x22", v.app.cellW, v.app.cellH)
	}
	v.Input(host, []byte("\x1b[6;28;14t\x1b[4;704;960t"))
	if v.app.cellW != 14 || v.app.cellH != 28 || !v.app.cellExact {
		t.Fatalf("viewer 16t before 14t clobbered: %dx%d exact=%t", v.app.cellW, v.app.cellH, v.app.cellExact)
	}
}
