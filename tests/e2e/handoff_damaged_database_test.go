package e2e

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// A damaged database file stops the upgrade with a way out that keeps the panes:
// moving the file and its -wal and -shm files away.
func TestLiveHandoffAfterMovingADamagedDatabaseAway(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	database := filepath.Join(t.TempDir(), "ikesu.db")
	parts := []string{"", "-wal", "-shm"}
	for _, part := range parts {
		if err := os.WriteFile(database+part, []byte(strings.Repeat("damaged ", 1024)), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	s := startEnv(t, map[string]string{"IKESU_DB_PATH": database})
	s.waitFor("shell", 5*time.Second, func(text string) bool { return strings.Contains(text, "❯") })
	s.send("kept=still-here\r")
	out, err := s.cli("server", "live-handoff", "--import-exe", binPath)
	if err == nil || !strings.Contains(out, "the database does not open") || !strings.Contains(out, "lock") || !strings.Contains(out, database) {
		t.Fatalf("not refused: %v %s", err, out)
	}
	if data, err := os.ReadFile(database); err != nil || string(data) != strings.Repeat("damaged ", 1024) {
		t.Fatalf("the server touched the file: %v", err)
	}
	for _, part := range parts { // SQLite itself may have removed the last two
		if err := os.Rename(database+part, database+".damaged"+part); err != nil && (part == "" || !os.IsNotExist(err)) {
			t.Fatal(err)
		}
	}
	if out, err := s.cli("server", "live-handoff", "--import-exe", binPath); err != nil {
		t.Fatalf("still refused: %v %s", err, out)
	}
	s.send("echo \"[$kept]\"\r")
	s.waitFor("the same shell after the handoff", 10*time.Second, func(text string) bool { return strings.Contains(text, "[still-here]") })
}
