package dispatch

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

func TestUpgradeCleanupKeepsUndeliveredResult(t *testing.T) {
	s := testStore(t)
	dir := t.TempDir()
	log := filepath.Join(dir, "upgrade.log")
	now := time.Now()
	for _, suffix := range []string{"", api.UpgradeResultSuffix} {
		if err := os.WriteFile(log+suffix, []byte("{}"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	if err := s.InsertCommand("j1", "upgrade", "ikesu upgrade", dir, "", "", api.UpgradeJobCompletion, log); err != nil {
		t.Fatal(err)
	}
	if err := s.exec(`UPDATE dispatches SET status='exited', finished_at=? WHERE external_id='j1'`, now.Add(-2*JobRetention).Format(tsLayout)); err != nil {
		t.Fatal(err)
	}
	cleanup := func() {
		t.Helper()
		if err := s.CleanupJobs(now, dir, func(int) bool { return false }); err != nil {
			t.Fatal(err)
		}
	}
	cleanup()
	if job, err := s.CommandRow("j1"); err != nil || job == nil {
		t.Fatalf("undelivered job missing: %+v %v", job, err)
	}
	if _, err := os.Stat(log + api.UpgradeResultSuffix); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(log+api.UpgradeNotifiedSuffix, nil, 0600); err != nil {
		t.Fatal(err)
	}
	cleanup()
	if job, err := s.CommandRow("j1"); err != nil || job != nil {
		t.Fatalf("delivered job retained: %+v %v", job, err)
	}
	for _, suffix := range []string{"", api.UpgradeResultSuffix, api.UpgradeNotifiedSuffix} {
		if _, err := os.Stat(log + suffix); !os.IsNotExist(err) {
			t.Fatalf("unexpected retained file %s: %v", suffix, err)
		}
	}
}
