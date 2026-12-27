package session

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A file of an older server has no such number, and an older server reads a new
// file: the version is the same, and it skips a field that it does not know.
func TestUncheckedPanesKeepTheFileReadableByOlderServers(t *testing.T) {
	path := filepath.Join(t.TempDir(), "session.json")
	if err := os.WriteFile(path, []byte(`{"version":1,"next_pane_id":4,"workspaces":[]}`), 0o600); err != nil {
		t.Fatal(err)
	}
	f, err := Load(path)
	if err != nil || f.UncheckedPanesFrom != 0 || f.NextPaneID != 4 {
		t.Fatalf("an older file: %+v, %v", f, err)
	}
	for _, from := range []int{0, 2} {
		f.UncheckedPanesFrom = from
		if err := Save(path, f); err != nil {
			t.Fatal(err)
		}
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		if strings.Contains(string(data), "unchecked") != (from != 0) {
			t.Fatalf("from %d: %s", from, data)
		}
		var older struct {
			Version    int `json:"version"`
			NextPaneID int `json:"next_pane_id"`
		}
		if err := json.Unmarshal(data, &older); err != nil || older.Version != 1 || older.NextPaneID != 4 {
			t.Fatalf("from %d: an older server reads %+v, %v", from, older, err)
		}
		if again, err := Load(path); err != nil || again.UncheckedPanesFrom != from {
			t.Fatalf("from %d: %+v, %v", from, again, err)
		}
	}
}
