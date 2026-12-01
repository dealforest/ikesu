package cli

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"

	"github.com/kazuph/ikesu/internal/bridge/core"
)

func TestFindOutdatedGoBridgesSkipsNodeAndCurrentVersion(t *testing.T) {
	home := t.TempDir()
	plugins := filepath.Join(home, ".local", "state", "ikesu", "plugins")

	// 1. Live Go android bridge on older version (0.4.218), lock held by current test PID.
	androidDir := filepath.Join(plugins, "kazuph.android")
	unlockA, err := core.AcquireDaemonLock(androidDir)
	if err != nil || unlockA == nil {
		t.Fatalf("AcquireDaemonLock: %v", err)
	}
	defer unlockA()
	if err := core.WriteDaemonInfo(androidDir, core.DaemonInfo{
		PID:        os.Getpid(),
		Bridge:     "android",
		Version:    "0.4.218",
		Executable: "/Users/kazuph/.local/lib/ikesu/releases/0.4.218/ikesu",
		StateDir:   androidDir,
	}); err != nil {
		t.Fatal(err)
	}

	// 2. Node bridge (no Bridge field) must be ignored.
	slackDir := filepath.Join(plugins, "kazuph.slack-decisions")
	if err := os.MkdirAll(slackDir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := core.WriteDaemonInfo(slackDir, core.DaemonInfo{
		PID:      os.Getpid(),
		Script:   "/app/slack-decisions.mjs",
		Node:     "/usr/local/bin/node",
		StateDir: slackDir,
	}); err != nil {
		t.Fatal(err)
	}

	// 3. Already-updated Go bridge (0.4.219) must be skipped.
	dialogDir := filepath.Join(plugins, "kazuph.mac-dialog-decisions")
	unlockD, err := core.AcquireDaemonLock(dialogDir)
	if err != nil || unlockD == nil {
		t.Fatal(err)
	}
	defer unlockD()
	if err := core.WriteDaemonInfo(dialogDir, core.DaemonInfo{
		PID:      os.Getpid(),
		Bridge:   "mac-dialog",
		Version:  "0.4.219",
		StateDir: dialogDir,
	}); err != nil {
		t.Fatal(err)
	}

	var warn bytes.Buffer
	found := findOutdatedGoBridges(home, "0.4.219", &warn)
	if len(found) != 1 || found[0].Info.Bridge != "android" {
		t.Fatalf("unexpected bridges found: %+v", found)
	}
}
