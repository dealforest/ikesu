package tui

import (
	"io"
	"strings"
	"testing"

	"github.com/charmbracelet/x/vt"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/teststate"
)

func mobileTestViewer(t *testing.T, a *App, cols, rows int) *Viewer {
	t.Helper()
	v := a.NewViewer(io.Discard, cols, rows, nil)
	cfg, err := config.Decode([]byte("[ui]\nnative_menus = true\nsidebar_start_collapsed = true\nsidebar_collapsed_mode = \"hidden\"\n[keys]\nswitch_workspace = \"alt+1..9\"\n"))
	if err != nil {
		t.Fatal(err)
	}
	v.app.sidebarConfig = cfg
	v.with(a, func(ui *App) {
		ui.st.PhoneTabRows = true
		ui.st.SidebarVisible = false
		ui.st.SidebarHidden = true
		ui.st.RightSidebarMode = "hidden"
	})
	return v
}

func TestMobileViewerAutoFitsOnOpenResizeSwitchTapAndRestoresDesktopOnDetach(t *testing.T) {
	teststate.Lock(t)
	a := sizeOwnerRuntimeApp(t)
	cfg, err := config.Decode([]byte("[keys]\nswitch_workspace = \"alt+1..9\"\n"))
	if err != nil {
		t.Fatal(err)
	}
	a.sidebarConfig = cfg
	if err := a.StartInitialPane(); err != nil {
		t.Fatal(err)
	}
	a.exec(model.CmdNewWorkspace{Cwd: t.TempDir(), NoFocus: true})
	tabA := a.st.Workspaces[0].TabRef()
	tabB := a.st.Workspaces[1].TabRef()
	paneA := tabA.Layout.Focused()
	paneB := tabB.Layout.Focused()

	desktop := a.NewViewer(io.Discard, 200, 50, nil)
	desktop.Begin(a, 200*8, 50*16)
	// Desktop visits Tab B then returns to Tab A so both tabs have recorded desktop geometry.
	desktop.Input(a, []byte("\x1b2 "))
	desktop.Input(a, []byte("\x1b1 "))
	desktopSize := viewerTerminalSizes(a)[paneA]
	if desktopSize[0] < 150 {
		t.Fatalf("expected desktop pane width >= 150, got %v", desktopSize)
	}
	if got := viewerTerminalSizes(a)[paneB]; got != desktopSize {
		t.Fatalf("expected tabB desktop width %v, got %v", desktopSize, got)
	}

	// Write a wide line at desktop width to verify reflow preserves the right tail on mobile attach.
	wideTail := "RIGHT_EDGE_VISIBLE_ON_PHONE"
	wideLine := strings.Repeat("X", 120) + wideTail
	pA := a.sup.Get(paneA)
	pA.WithEmu(func(e *vt.Emulator) {
		_, _ = e.Write([]byte(wideLine + "\r\n"))
	})

	// 1. Mobile attach immediately claims size ownership and reflows Tab A to phone width.
	mobile := mobileTestViewer(t, a, 67, 49)
	mobile.Begin(a, 67*10, 49*20)
	if a.sizeOwners[tabA].viewer != mobile {
		t.Fatalf("mobile attach did not claim tabA ownership")
	}
	mobileOpenSize := viewerTerminalSizes(a)[paneA]
	if mobileOpenSize[0] > 67 || mobileOpenSize[0] < 50 {
		t.Fatalf("expected mobile pane width in [50,67], got %v", mobileOpenSize)
	}
	// Verify the wide line reflowed cleanly without losing the right tail.
	if screen := pA.ScreenText(); !strings.Contains(screen, wideTail) {
		t.Fatalf("expected reflowed mobile screen to contain %q, got:\n%s", wideTail, screen)
	}

	// 2. Desktop reclaims Tab A via input -> mobile pinch-zoom (Resize) immediately reclaims and reflows.
	desktop.Input(a, []byte(" "))
	if a.sizeOwners[tabA].viewer != desktop || viewerTerminalSizes(a)[paneA] != desktopSize {
		t.Fatalf("desktop failed to reclaim tabA: owner=%v size=%v", a.sizeOwners[tabA].viewer, viewerTerminalSizes(a)[paneA])
	}
	mobile.Resize(a, 48, 36, 48*12, 36*24)
	if a.sizeOwners[tabA].viewer != mobile {
		t.Fatalf("mobile pinch-zoom Resize did not claim tabA ownership")
	}
	pinchedSize := viewerTerminalSizes(a)[paneA]
	if pinchedSize[0] > 48 || pinchedSize[0] < 35 {
		t.Fatalf("expected pinched mobile pane width in [35,48], got %v", pinchedSize)
	}

	// 3. Mobile switches from Tab A to Tab B -> Tab A immediately snaps back to desktop, Tab B fits mobile.
	mobile.Input(a, []byte("\x1b2"))
	if a.sizeOwners[tabA].viewer != desktop || viewerTerminalSizes(a)[paneA] != desktopSize {
		t.Fatalf("tabA did not restore to desktop when mobile left it: owner=%v size=%v", a.sizeOwners[tabA].viewer, viewerTerminalSizes(a)[paneA])
	}
	if a.sizeOwners[tabB].viewer != mobile || viewerTerminalSizes(a)[paneB] != pinchedSize {
		t.Fatalf("tabB did not fit mobile on switch: owner=%v size=%v want %v", a.sizeOwners[tabB].viewer, viewerTerminalSizes(a)[paneB], pinchedSize)
	}

	// 4. Desktop reclaims Tab B temporarily, then a simple tap on mobile re-fits Tab B to mobile.
	desktop.Input(a, []byte("\x1b2 "))
	if a.sizeOwners[tabB].viewer != desktop {
		t.Fatalf("desktop did not reclaim tabB")
	}
	mobile.Input(a, []byte("\x1b[<0;5;5M\x1b[<0;5;5m"))
	if a.sizeOwners[tabB].viewer != mobile || viewerTerminalSizes(a)[paneB] != pinchedSize {
		t.Fatalf("mobile tap did not reclaim tabB: owner=%v size=%v", a.sizeOwners[tabB].viewer, viewerTerminalSizes(a)[paneB])
	}

	// Move desktop back to Tab A so Tab B has no active viewer when mobile detaches.
	desktop.Input(a, []byte("\x1b1"))
	mobile.Detach(a)
	if !a.sizeOwners[tabB].provisional {
		t.Fatalf("expected mobile-released hidden tabB to be provisional")
	}

	// 5. When desktop later navigates back to Tab B, it automatically restores desktop width without extra input.
	desktop.Input(a, []byte("\x1b2"))
	if a.sizeOwners[tabB].viewer != desktop || viewerTerminalSizes(a)[paneB] != desktopSize {
		t.Fatalf("desktop returning to mobile-visited tabB did not restore desktop width: owner=%v size=%v want %v", a.sizeOwners[tabB].viewer, viewerTerminalSizes(a)[paneB], desktopSize)
	}
}
