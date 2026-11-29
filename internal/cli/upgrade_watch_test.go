package cli

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kazuph/ikesu/internal/monitor"
)

func TestUpgradeWatchScanReportsUnconfirmedOnDeadline(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	candidates := make([]decisionWatchProcess, 3)
	for i := range candidates {
		candidates[i].id.PID = 101 + i
	}
	calls := 0
	confirmed, unconfirmed := inspectDecisionWatches(ctx, "/retained", candidates,
		func(_ context.Context, pid int, _ string) (string, error) {
			calls++
			if pid == 102 {
				cancel()
				return "", context.DeadlineExceeded
			}
			return "/retained/0.4.212/ikesu", nil
		}, func(monitor.Identity) error { return nil })
	if calls != 2 || len(confirmed) != 1 || confirmed[0].id.PID != 101 {
		t.Fatalf("scan called %d times, confirmed %+v", calls, confirmed)
	}
	var warnings bytes.Buffer
	reportUnconfirmedWatches(&warnings, unconfirmed, context.DeadlineExceeded)
	for _, want := range []string{"scan incomplete (unconfirmed)", "PID 102 unconfirmed", "PID 103 unconfirmed"} {
		if !strings.Contains(warnings.String(), want) {
			t.Fatalf("missing %q: %s", want, warnings.String())
		}
	}
}

func TestUpgradeWatchIgnoresUnreadableEntry(t *testing.T) {
	dir := t.TempDir()
	entry := filepath.Join(dir, "ikesu")
	if err := os.WriteFile(entry, []byte("#!/bin/sh\necho 'ikesu 0.4.213'\n"), 0600); err != nil {
		t.Fatal(err)
	}
	watch := decisionWatchEntry{entry: entry, executable: filepath.Join(dir, "original"), version: "0.4.212"}
	if watch.changed(context.Background()) {
		t.Fatal("a non-executable entry caused shutdown")
	}
}

func TestWatchSelfExitVersionBoundary(t *testing.T) {
	for _, tc := range []struct {
		version string
		allowed bool
	}{
		{"0.4.211", false}, {"0.4.9", false}, {"0.4.212", true}, {"0.10.0", true}, {"1.0.0", true},
	} {
		t.Run(tc.version, func(t *testing.T) {
			if watchCanSelfExit(tc.version) != tc.allowed {
				t.Fatal(tc)
			}
		})
	}
}
