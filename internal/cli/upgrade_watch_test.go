package cli

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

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
	watch := &decisionWatchEntry{entry: entry, executable: filepath.Join(dir, "original"), version: "0.4.212"}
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

// An upgrade makes the new link first and then renames it to the entry.
func TestWatchThatBeganWhileTheCommandWasSwitched(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	entry, made := filepath.Join(dir, "ikesu"), filepath.Join(dir, "made")
	if err := os.Symlink("/new", made); err != nil {
		t.Fatal(err)
	}
	time.Sleep(20 * time.Millisecond)
	began := time.Now()
	time.Sleep(20 * time.Millisecond)
	if err := os.Rename(made, entry); err != nil {
		t.Fatal(err)
	}
	if watch := newDecisionWatchEntry(entry, "/old", "0.4.1", began); watch.known != (entryLink{}) {
		t.Fatalf("the new command was taken for the one the watch began with: %+v", watch.known)
	}
}

// Each step switches the installed command, if to is set, and may then ask
// whether the watch must end.
func TestWatchEndsOnlyWhenTheCommandIsSwitchedAway(t *testing.T) {
	t.Parallel()
	const stay, end, unasked = "stay", "end", "unasked"
	type step struct{ to, want string }
	for _, tc := range []struct {
		name, own, first string
		late             bool // the watch began before the first switch and looks only now
		steps            []step
	}{
		{"the upgrade stopped before the switch", "0.4.2", "0.4.1", false, []step{{"", stay}, {"", stay}}},
		{"the upgrade was finished later", "0.4.2", "0.4.1", false, []step{{"", stay}, {"0.4.2", stay}, {"", stay}, {"0.4.3", end}}},
		{"back to the old version after a finished upgrade", "0.4.2", "0.4.1", false, []step{{"0.4.2", stay}, {"0.4.1", end}}},
		{"there and back between two looks", "0.4.2", "0.4.1", false, []step{{"0.4.2", unasked}, {"0.4.1", end}}},
		{"an older watch when the upgrade is done", "0.4.1", "0.4.1", false, []step{{"", stay}, {"0.4.2", end}}},
		{"an older watch that began just before the switch", "0.4.1", "0.4.2", true, []step{{"", end}}},
		{"a new watch that began just before the switch", "0.4.2", "0.4.2", true, []step{{"", stay}, {"0.4.3", end}}},
		{"back to the old version", "0.4.2", "0.4.2", false, []step{{"", stay}, {"0.4.1", end}}},
		{"no command at first", "0.4.2", "", false, []step{{"", stay}, {"0.4.2", stay}, {"0.4.3", end}}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			dir, err := filepath.EvalSymlinks(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			release := func(version string) string { return filepath.Join(dir, version) }
			for _, version := range []string{"0.4.1", "0.4.2", "0.4.3"} {
				if err := os.WriteFile(release(version), []byte("#!/bin/sh\necho 'ikesu "+version+"'\n"), 0o700); err != nil {
					t.Fatal(err)
				}
			}
			entry := filepath.Join(dir, "ikesu")
			point := func(version string) {
				t.Helper()
				time.Sleep(20 * time.Millisecond) // the times of files may be that coarse
				if err := publishUpgradeEntry(entry, release(version)); err != nil {
					t.Fatal(err)
				}
				time.Sleep(20 * time.Millisecond)
			}
			began := time.Now()
			if tc.first != "" {
				point(tc.first)
			}
			if !tc.late {
				began = time.Now()
			}
			watch := newDecisionWatchEntry(entry, release(tc.own), tc.own, began)
			for i, step := range tc.steps {
				if step.to != "" {
					point(step.to)
				}
				if step.want == unasked {
					continue
				}
				got := watch.changed(t.Context())
				// A busy computer may take too long to tell the version; the watch then looks again.
				for again := 0; again < 5 && !got && step.want == end; again++ {
					got = watch.changed(t.Context())
				}
				if got != (step.want == end) {
					t.Fatalf("step %d (%q): end %v, want %s", i, step.to, got, step.want)
				}
			}
		})
	}
}
