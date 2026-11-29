package tui

import (
	"bytes"
	"fmt"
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

	// Zero pixels on resize invalidates stale 14x28 immediately, then accepts late 14t.
	a.applyResize(winsize{Cols: 80, Rows: 32, Xpixel: 0, Ypixel: 0})
	if a.cellW != 0 || a.cellH != 0 || a.cellExact {
		t.Fatalf("standalone zero-pixel resize kept stale cell size: %dx%d exact=%t", a.cellW, a.cellH, a.cellExact)
	}
	specFeed(a, "\x1b[4;640;1280t")
	if a.cellW != 16 || a.cellH != 20 || a.cellExact {
		t.Fatalf("standalone late 14t after zero resize=%dx%d exact=%t want 16x20 false", a.cellW, a.cellH, a.cellExact)
	}

	// Missing Y axis clears old exact height instead of mixing stale Y with new X.
	specFeed(a, "\x1b[6;28;14t")
	a.applyResize(winsize{Cols: 80, Rows: 32, Xpixel: 80 * 12, Ypixel: 0})
	if a.cellW != 12 || a.cellH != 0 || a.cellExact {
		t.Fatalf("standalone partial-X resize kept stale height: %dx%d exact=%t want 12x0 false", a.cellW, a.cellH, a.cellExact)
	}
	specFeed(a, "\x1b[4;640;960t")
	if a.cellW != 12 || a.cellH != 20 {
		t.Fatalf("standalone late 14t after partial-X resize=%dx%d want 12x20", a.cellW, a.cellH)
	}

	// Missing X axis clears old exact width instead of mixing stale X with new Y.
	specFeed(a, "\x1b[6;28;14t")
	a.applyResize(winsize{Cols: 80, Rows: 32, Xpixel: 0, Ypixel: 32 * 22})
	if a.cellW != 0 || a.cellH != 22 || a.cellExact {
		t.Fatalf("standalone partial-Y resize kept stale width: %dx%d exact=%t want 0x22 false", a.cellW, a.cellH, a.cellExact)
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

	v.Resize(host, 80, 32, 0, 0)
	if v.app.cellW != 0 || v.app.cellH != 0 || v.app.cellExact {
		t.Fatalf("viewer zero-pixel resize kept stale cell size: %dx%d exact=%t", v.app.cellW, v.app.cellH, v.app.cellExact)
	}
	v.Input(host, []byte("\x1b[4;640;1280t"))
	if v.app.cellW != 16 || v.app.cellH != 20 || v.app.cellExact {
		t.Fatalf("viewer late 14t after zero resize=%dx%d exact=%t want 16x20 false", v.app.cellW, v.app.cellH, v.app.cellExact)
	}

	v.Input(host, []byte("\x1b[6;28;14t"))
	v.Resize(host, 80, 32, 80*12, 0)
	if v.app.cellW != 12 || v.app.cellH != 0 || v.app.cellExact {
		t.Fatalf("viewer partial-X resize kept stale height: %dx%d exact=%t want 12x0 false", v.app.cellW, v.app.cellH, v.app.cellExact)
	}
	v.Input(host, []byte("\x1b[4;640;960t"))
	if v.app.cellW != 12 || v.app.cellH != 20 {
		t.Fatalf("viewer late 14t after partial-X resize=%dx%d want 12x20", v.app.cellW, v.app.cellH)
	}

	v.Input(host, []byte("\x1b[6;28;14t"))
	v.Resize(host, 80, 32, 0, 32*22)
	if v.app.cellW != 0 || v.app.cellH != 22 || v.app.cellExact {
		t.Fatalf("viewer partial-Y resize kept stale width: %dx%d exact=%t want 0x22 false", v.app.cellW, v.app.cellH, v.app.cellExact)
	}
	v.Input(host, []byte("\x1b[4;704;800t"))
	if v.app.cellW != 10 || v.app.cellH != 22 {
		t.Fatalf("viewer late 14t after partial-Y resize=%dx%d want 10x22", v.app.cellW, v.app.cellH)
	}
}
