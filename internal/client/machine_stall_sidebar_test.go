package client

import (
	"fmt"
	"io"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/charmbracelet/x/vt"
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/tui"
)

func TestMachineStallSidebarClicksMatchVisibleWorkspaces(t *testing.T) {
	h := newRightMachineHarness(t, true)
	m := h.m
	remote := m.endpoints["remote"]
	names := []string{"Ash", "Elm", "Oak"}
	for _, name := range names {
		h.api("remote", api.MethodWorkspaceCreate, api.WorkspaceCreateParams{Label: &name})
	}
	h.until("named remote workspaces", func() bool {
		return len(remote.snapshot.State.Workspaces) >= len(names)+1
	})
	// Allow an open sidebar at 10 columns. The server still sends its normal
	// snapshots and processes the clicks through the real endpoint. Give the
	// list enough height for both machines' 4-row compact resource lines and
	// all three named workspaces below the stall warning.
	m.settings.config.UI.SidebarMinWidth = new(2)
	h.resizeAll(tui.Winsize{Cols: 160, Rows: 44}, false)
	for _, width := range []int{10, 18} {
		for _, e := range m.endpoints {
			prefs := endpoint.ViewPreferences{SidebarWidth: width, SidebarManual: true}
			if err := e.connection.enqueue(msg{Type: "view_config", Config: m.settings.config, Preferences: &prefs}); err != nil {
				t.Fatal(err)
			}
		}
		h.until(fmt.Sprintf("sidebar width %d", width), func() bool {
			for _, e := range m.endpoints {
				if e.snapshot.State.SidebarArea().W != width {
					return false
				}
			}
			return true
		})
		for _, name := range names {
			// Hold the warning for this frame. The live reader can otherwise
			// advance lastProgress halfway through rendering a width change.
			remote.connection.inputStalledAt = time.Now().Add(remoteProbeTimeout)
			h.paintNow()
			remote.connection.inputStalledAt = time.Time{}
			data, err := os.ReadFile(m.out.Name())
			if err != nil {
				t.Fatal(err)
			}
			screen := vt.NewEmulator(m.size.Cols, m.size.Rows)
			t.Cleanup(func() { _ = screen.Close() })
			go io.Copy(io.Discard, screen)
			if _, err := screen.Write(data); err != nil {
				t.Fatal(err)
			}
			warningRow := -1
			target := -1
			for y := 0; y < m.size.Rows; y++ {
				var line strings.Builder
				for x := 0; x < width-1; x++ {
					line.WriteString(screen.CellAt(x, y).Content)
				}
				if strings.HasPrefix(line.String(), "remote ik") {
					warningRow = y
				}
				if strings.Contains(line.String(), name) {
					if target != -1 {
						t.Fatalf("width %d: %q appeared at more than one row", width, name)
					}
					target = y
				}
			}
			if warningRow < 0 || target <= warningRow {
				t.Fatalf("width %d: expected %q below warning, got rows %d and %d", width, name, target, warningRow)
			}
			var clicked string
			for _, hit := range m.sidebar.Hits {
				if !hit.Right && hit.Machine == "remote" && hit.Workspace != 0 && hit.Rect.Contains(3, target) {
					for _, ws := range remote.snapshot.State.Workspaces {
						if ws.ID == hit.Workspace {
							clicked = ws.Name
							break
						}
					}
				}
			}
			if clicked != name {
				t.Fatalf("width %d row %d: showing %q, click targets %q", width, target, name, clicked)
			}
			clickCell(t, h, 3, target)
			h.until("selected visible workspace "+name, func() bool {
				return m.pending == nil && m.active == "remote" && remote.snapshot.State.ActiveWorkspace().Name == name
			})
		}
	}
}
