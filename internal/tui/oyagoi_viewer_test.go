package tui

import (
	"bytes"
	"strings"
	"testing"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/runtime"
)

func TestOyagoiViewerReusedNumberIsNotNavigatorHQ(t *testing.T) {
	state := model.New(t.TempDir(), 120, 40)
	ws := state.Workspaces[0]
	app := NewApp(state, runtime.NewSupervisor(), &bytes.Buffer{}, "")
	viewer := app.NewViewer(&bytes.Buffer{}, 120, 40, nil)
	viewer.SetOyagoi(app, ws.ID, ws.Generation)
	ws.Generation = "replacement-generation"
	viewer.app.navigator = &navigatorView{}
	rows, _ := viewer.app.navigatorRows()
	for _, row := range rows {
		if strings.Contains(row.Name, "oyagoi") {
			t.Fatal("replacement is displayed as HQ")
		}
	}
}

func TestOyagoiWorkspaceMenuUsesIdentityWhenSectionCollapsed(t *testing.T) {
	state := model.New(t.TempDir(), 120, 40)
	ws := state.Workspaces[0]
	ws.Section = model.SectionFavorite
	state.CollapsedSections = map[model.Section]bool{model.SectionFavorite: true}
	app := NewApp(state, runtime.NewSupervisor(), &bytes.Buffer{}, "")
	app.SetServerUI()
	viewer := app.NewViewer(&bytes.Buffer{}, 120, 40, nil)
	if !viewer.OpenWorkspaceMenu(app, ws.ID, ws.Generation, 3, 5) {
		t.Fatal("workspace menu not opened")
	}
	if viewer.app.menu == nil || viewer.app.menu.ws != 0 {
		t.Fatal("wrong menu target")
	}
	if !viewer.app.menu.justOpened {
		t.Fatal("OpenWorkspaceMenu must keep justOpened=true so an older client's right-release cannot activate an item")
	}
	viewer.app.menu = nil
	if viewer.OpenWorkspaceMenu(app, ws.ID, "other-generation", 3, 5) || viewer.app.menu != nil {
		t.Fatal("stale identity opened menu")
	}
}

func TestOpenWorkspaceMenuAbsorbsInitialReleaseAndActivatesOnFirstClick(t *testing.T) {
	// 1) Old client + new server: opening near the bottom shifts MenuRect upward
	// so the click coordinate overlaps an item. A bare release (without a press
	// inside the menu) must be absorbed by justOpened instead of activating.
	state := model.New(t.TempDir(), 120, 24)
	ws := state.Workspaces[0]
	app := NewApp(state, runtime.NewSupervisor(), &bytes.Buffer{}, "")
	app.SetServerUI()
	viewer := app.NewViewer(&bytes.Buffer{}, 120, 24, nil)
	if !viewer.OpenWorkspaceMenu(app, ws.ID, ws.Generation, 3, 22) {
		t.Fatal("workspace menu not opened")
	}
	menu := viewer.app.menu
	if menu == nil || !menu.justOpened {
		t.Fatal("expected menu with justOpened=true")
	}
	rect := render.MenuRect(&menu.m, state.Cols, state.Rows)
	// Confirm (3, 22) lands on a real menu item due to upward clamping.
	clickX, clickY := rect.X+2, 22
	if idx := viewer.app.menuItemAt(clickX, clickY); idx < 0 || menu.m.Items[idx].Separator {
		// Fall back to the last non-separator item inside rect if layout shifts.
		for y := rect.Y + rect.H - 2; y > rect.Y; y-- {
			if i := viewer.app.menuItemAt(clickX, y); i >= 0 && !menu.m.Items[i].Separator {
				clickY = y
				break
			}
		}
	}
	viewer.app.menuMouse(input.Event{Kind: input.KindMouseRelease, Mouse: uv.Mouse{X: clickX, Y: clickY, Button: uv.MouseRight}})
	if viewer.app.menu == nil || viewer.app.dialog != nil {
		t.Fatalf("initial right-release activated item or closed menu: menu=%v dialog=%v", viewer.app.menu, viewer.app.dialog)
	}
	if viewer.app.menu.justOpened {
		t.Fatal("expected initial release to clear justOpened")
	}

	// 2) New client + new server: when the triggering release was suppressed (or
	// the menu opened on left-release), the very first click (press+release) on
	// "Rename" must clear justOpened on press and activate on release.
	if !viewer.OpenWorkspaceMenu(app, ws.ID, ws.Generation, 3, 5) {
		t.Fatal("workspace menu not reopened")
	}
	menu = viewer.app.menu
	rect = render.MenuRect(&menu.m, state.Cols, state.Rows)
	renameRow := -1
	for i, item := range menu.m.Items {
		if item.Label == "Rename" {
			renameRow = i
			break
		}
	}
	if renameRow < 0 {
		t.Fatal("workspace menu missing Rename")
	}
	scroll := render.MenuScroll(&menu.m, state.Rows)
	rx, ry := rect.X+2, rect.Y+1+renameRow-scroll
	viewer.app.menuMouse(input.Event{Kind: input.KindMouseClick, Mouse: uv.Mouse{X: rx, Y: ry, Button: uv.MouseLeft}})
	viewer.app.menuMouse(input.Event{Kind: input.KindMouseRelease, Mouse: uv.Mouse{X: rx, Y: ry, Button: uv.MouseLeft}})
	if viewer.app.dialog == nil || viewer.app.dialog.d.Title != "Rename workspace" {
		t.Fatalf("first click on Rename did not activate: dialog=%+v menu=%+v", viewer.app.dialog, viewer.app.menu)
	}
}

func TestOyagoiViewerProjectionIsPrivateAndChecksIdentity(t *testing.T) {
	state := model.New(t.TempDir(), 120, 40)
	ws := state.Workspaces[0]
	app := NewApp(state, runtime.NewSupervisor(), &bytes.Buffer{}, "")
	first := app.NewViewer(&bytes.Buffer{}, 120, 40, nil)
	second := app.NewViewer(&bytes.Buffer{}, 120, 40, nil)
	first.SetOyagoi(app, ws.ID, ws.Generation)
	if first.app.oyagoiWorkspace != ws.ID || second.app.oyagoiWorkspace != 0 {
		t.Fatal("HQ projection was not viewer scoped")
	}
	first.SetOyagoi(app, ws.ID, "wrong")
	if first.app.oyagoiWorkspace != 0 {
		t.Fatal("wrong generation accepted")
	}
}
