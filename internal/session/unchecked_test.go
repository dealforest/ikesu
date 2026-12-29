package session

import (
	"os"
	"path/filepath"
	"testing"
)

// Older servers (e.g. 0.4.452) wrote unchecked_panes_from; Load ignores it.
func TestLoadIgnoresLegacyUncheckedPanesFromField(t *testing.T) {
	path := filepath.Join(t.TempDir(), "session.json")
	if err := os.WriteFile(path, []byte(`{"version":1,"next_pane_id":4,"unchecked_panes_from":2,"workspaces":[]}`), 0o600); err != nil {
		t.Fatal(err)
	}
	f, err := Load(path)
	if err != nil || f == nil || f.NextPaneID != 4 {
		t.Fatalf("load legacy file: %+v, %v", f, err)
	}
}
