package model

import (
	"bytes"
	"encoding/gob"
	"encoding/json"
	"errors"
	"path/filepath"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/dispatch"
	"github.com/kazuph/ikesu/internal/layout"
)

func TestPaneAllocationUsesLedgerAndFailsClosed(t *testing.T) {
	db, err := dispatch.Open(filepath.Join(t.TempDir(), "ledger.db"))
	if err != nil {
		t.Fatal(err)
	}
	s := New("/tmp", 80, 24)
	if err := db.PutPaneSession(dispatch.PaneSession{Session: "test", PaneID: 2}); err != nil {
		t.Fatal(err)
	}
	s.SetPaneReservations(func() (map[int]bool, error) { return db.ReservedPaneIDs("test") })
	s.Apply(CmdSplitFocused{Dir: layout.Vertical})
	if id := s.FocusedPane(); id != 3 {
		t.Fatalf("got %d, want 3", id)
	}
	db.Close()
	before := PaneID(time.Now().Unix())
	s.Apply(CmdSplitFocused{Dir: layout.Vertical})
	after := PaneID(time.Now().Unix())
	first := s.FocusedPane()
	if first < before+1 || first > after+1 {
		t.Fatalf("unreadable database: got %d, want in [%d, %d]", first, before+1, after+1)
	}
	s.Apply(CmdSplitFocused{Dir: layout.Vertical})
	if id := s.FocusedPane(); id != first+1 {
		t.Fatalf("second pane while unreadable: got %d, want %d", id, first+1)
	}
}

func TestFallbackPaneBaseAdvancesAcrossRestarts(t *testing.T) {
	failReserve := func() (map[int]bool, error) { return nil, errors.New("db closed") }
	s1 := New("/tmp", 80, 24)
	s1.SetPaneReservations(failReserve)
	s1.Apply(CmdSplitFocused{Dir: layout.Vertical})
	first := s1.FocusedPane()

	// Wait for Unix seconds to advance (bounded well under 2s).
	sec := time.Now().Unix()
	deadline := time.Now().Add(1500 * time.Millisecond)
	for time.Now().Unix() <= sec {
		if time.Now().After(deadline) {
			t.Fatal("wall clock did not advance within 1.5s")
		}
		time.Sleep(25 * time.Millisecond)
	}

	s2 := New("/tmp", 80, 24)
	s2.SetPaneReservations(failReserve)
	s2.Apply(CmdSplitFocused{Dir: layout.Vertical})
	second := s2.FocusedPane()
	if second <= first {
		t.Fatalf("fallback pane across restarts collided: first=%d second=%d", first, second)
	}
}

func TestLegacyGenerationMarkerSurvivesRestoreButNotReuse(t *testing.T) {
	legacy := New("/tmp", 80, 24).Snapshot()
	legacy.Workspaces[0].Tabs[0].Panes[0].Generation = ""
	r := Restore(legacy)
	data, err := json.Marshal(r.Snapshot())
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(data, []byte(`"legacy_generation":true`)) {
		t.Fatalf("legacy marker missing: %s", data)
	}
	r.Apply(CmdSplitFocused{Dir: layout.Vertical})
	r.Apply(CmdClosePane{Pane: 1})
	r.Apply(CmdSplitFocused{Dir: layout.Vertical})
	if r.FocusedPane() != 1 {
		t.Fatal("expected reused pane")
	}
	data, err = json.Marshal(r.Snapshot())
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(data, []byte(`"legacy_generation":true`)) {
		t.Fatalf("replacement inherited legacy marker: %s", data)
	}
}

func TestPaneAllocationAvoidsAllTemporaryPanes(t *testing.T) {
	s := New("/tmp", 80, 24)
	firstWorkspace := s.ActiveWorkspace().ID
	s.Apply(CmdOpenPopup{WorkspaceID: firstWorkspace, Width: api.PopupSize{Cells: 20}, Height: api.PopupSize{Cells: 10}})
	if s.Popup.PaneID != 2 {
		t.Fatalf("first popup=%d", s.Popup.PaneID)
	}
	s.Apply(CmdNewWorkspace{Cwd: "/tmp"})
	if s.FocusedPane() != 3 {
		t.Fatalf("workspace pane=%d", s.FocusedPane())
	}
	s.Apply(CmdOpenPopup{WorkspaceID: s.ActiveWorkspace().ID, Width: api.PopupSize{Cells: 20}, Height: api.PopupSize{Cells: 10}})
	if s.Popup.PaneID != 4 {
		t.Fatalf("second popup=%d", s.Popup.PaneID)
	}
	s.Apply(CmdOpenOverlay{TargetPaneID: 3})
	if s.Overlay == nil || s.Overlay.PaneID != 5 {
		t.Fatalf("overlay=%v", s.Overlay)
	}
	s.Apply(CmdSplitFocused{Dir: layout.Vertical})
	if s.FocusedPane() != 6 {
		t.Fatalf("new pane=%d", s.FocusedPane())
	}
}

func TestPaneAllocationReusesLowestForTemporaryPanes(t *testing.T) {
	for _, kind := range []string{"popup", "overlay"} {
		t.Run(kind, func(t *testing.T) {
			s := New("/tmp", 80, 24)
			s.Apply(CmdSplitFocused{Dir: layout.Vertical})
			s.Apply(CmdClosePane{Pane: 2})
			if kind == "popup" {
				s.Apply(CmdOpenPopup{WorkspaceID: s.ActiveWorkspace().ID, Width: api.PopupSize{Cells: 20}, Height: api.PopupSize{Cells: 10}})
				if s.Popup.PaneID != 2 {
					t.Fatalf("popup got %d, want lowest free id 2", s.Popup.PaneID)
				}
			} else {
				s.Apply(CmdOpenOverlay{TargetPaneID: 1})
				if s.Overlay.PaneID != 2 {
					t.Fatalf("overlay got %d, want lowest free id 2", s.Overlay.PaneID)
				}
			}
		})
	}
}

func TestPaneGenerationAndHighWaterSurviveHandoff(t *testing.T) {
	s := New("/tmp", 80, 24)
	s.Apply(CmdSplitFocused{Dir: layout.Vertical})
	id, generation := s.FocusedPane(), s.PaneGeneration(s.FocusedPane())
	var wire bytes.Buffer
	if err := gob.NewEncoder(&wire).Encode(s); err != nil {
		t.Fatal(err)
	}
	var restored AppState
	if err := gob.NewDecoder(&wire).Decode(&restored); err != nil {
		t.Fatal(err)
	}
	restored.RestoreHandoffCounters(s.HandoffCounters())
	if restored.FocusedPane() != id || restored.PaneGeneration(id) != generation {
		t.Fatal("handoff changed pane identity")
	}
	restored.Apply(CmdSplitFocused{Dir: layout.Vertical})
	if restored.FocusedPane() == id {
		t.Fatal("new pane collided with restored pane")
	}
}

func TestPaneGenerationSurvivesRestoreAndChangesOnReuse(t *testing.T) {
	s := New("/tmp", 80, 24)
	s.Apply(CmdSplitFocused{Dir: layout.Vertical})
	id := s.FocusedPane()
	old := s.PaneGeneration(id)
	if old == "" {
		t.Fatal("missing generation")
	}
	r := Restore(s.Snapshot())
	if got := r.PaneGeneration(id); got != old {
		t.Fatalf("restored generation %q, want %q", got, old)
	}
	r.Apply(CmdClosePane{Pane: id})
	r.Apply(CmdSplitFocused{Dir: layout.Vertical})
	if r.FocusedPane() != id || r.PaneGeneration(id) == old || r.PaneGeneration(id) == "" {
		t.Fatal("reused pane did not acquire a new generation")
	}
}
