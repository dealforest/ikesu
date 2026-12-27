package server

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/teststate"
)

func TestLiveHandoffCompactHistoryNegotiationAndFallback(t *testing.T) {
	for _, tc := range []struct {
		name        string
		faultEnv    string
		wantCompact bool
	}{
		{name: "matching_version_uses_compact", faultEnv: "", wantCompact: true},
		{name: "legacy_version_0_falls_back_to_gob", faultEnv: "compact-version:0", wantCompact: false},
		{name: "unknown_future_version_falls_back_to_gob", faultEnv: "compact-version:99", wantCompact: false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if runIsolatedParallel(t) {
				return
			}
			teststate.Lock(t)
			useTestShellPrompt(t)
			if tc.faultEnv != "" {
				teststate.Setenv(t, handoffImportFaultEnv, tc.faultEnv)
			}
			dir, done := startTestServer(t)
			transferred := false
			defer func() {
				if transferred {
					apiOK(t, dir, api.MethodServerStop, api.EmptyParams{}, nil)
					waitAPISocketGone(t, dir)
				} else {
					stopServer(t, dir, done)
				}
			}()
			pane := firstPaneID(t, dir)
			waitRead(t, dir, pane, "ikesu-test-ready")

			// Generate styled scrollback rows so compact vs legacy payload is observable.
			apiOK(t, dir, api.MethodPaneSendText, api.PaneSendTextParams{
				PaneID: pane,
				Text:   "i=0; while [ $i -lt 120 ]; do printf '\\033[32mhist-%03d\\033[0m 日本語 row\\n' $i; i=$((i+1)); done; echo HIST_READY\n",
			}, nil)
			waitRead(t, dir, pane, "HIST_READY")

			var sawCompact bool
			handoffTestBeforeSendState = func(st *handoffState) {
				if len(st.Panes) > 0 && bytes.Contains(st.Panes[0].Terminal, []byte("IKSB")) {
					sawCompact = true
				}
			}
			defer func() { handoffTestBeforeSendState = nil }()

			exe, err := os.Executable()
			if err != nil {
				t.Fatal(err)
			}
			resp := apiReq(t, dir, api.MethodServerLiveHandoff, api.ServerLiveHandoffParams{ImportExe: &exe})
			if resp.Err != nil {
				t.Fatalf("live handoff failed: %+v", resp.Err)
			}
			transferred = true
			waitServerExit(t, done)

			if sawCompact != tc.wantCompact {
				t.Fatalf("sawCompact=%v want=%v", sawCompact, tc.wantCompact)
			}
			var pong api.PongResult
			apiOK(t, dir, api.MethodPing, api.EmptyParams{}, &pong)
			if pong.Version != "test-importer" {
				t.Fatalf("expected importer version, got %+v", pong)
			}
			var read api.PaneReadResult
			apiOK(t, dir, api.MethodPaneRead, api.PaneReadParams{PaneID: pane, Lines: 150}, &read)
			if !strings.Contains(read.Text, "hist-000") || !strings.Contains(read.Text, "hist-119") || !strings.Contains(read.Text, "HIST_READY") {
				t.Fatalf("history missing after live handoff:\n%s", read.Text)
			}
		})
	}
}

func TestLiveHandoffCorruptCompactHistoryKeepsOldServerRunning(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	teststate.Lock(t)
	useTestShellPrompt(t)
	faultDir := teststate.TempDir(t)
	teststate.Setenv(t, handoffImportFaultEnv, "corrupt-compact:"+faultDir)
	dir, done := startTestServer(t)
	defer stopServer(t, dir, done)
	pane := firstPaneID(t, dir)
	waitRead(t, dir, pane, "ikesu-test-ready")

	apiOK(t, dir, api.MethodPaneSendText, api.PaneSendTextParams{
		PaneID: pane,
		Text:   "i=0; while [ $i -lt 80 ]; do printf '\\033[36mrow-%03d\\033[0m\\n' $i; i=$((i+1)); done; echo BEFORE_CORRUPT\n",
	}, nil)
	waitRead(t, dir, pane, "BEFORE_CORRUPT")

	var original api.PongResult
	apiOK(t, dir, api.MethodPing, api.EmptyParams{}, &original)

	handoffTestBeforeSendState = func(st *handoffState) {
		if len(st.Panes) == 0 {
			return
		}
		// Corrupt the compact history magic/payload in flight so UnmarshalHandoff
		// fails inside the real importer process.
		idx := bytes.Index(st.Panes[0].Terminal, []byte("IKSB"))
		if idx >= 0 && idx+6 < len(st.Panes[0].Terminal) {
			st.Panes[0].Terminal[idx+4] = 99 // invalid version byte
		}
	}
	defer func() { handoffTestBeforeSendState = nil }()

	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	resp := apiReq(t, dir, api.MethodServerLiveHandoff, api.ServerLiveHandoffParams{ImportExe: &exe})
	if resp.Err == nil {
		t.Fatal("live handoff succeeded despite corrupted compact history")
	}

	// Old server must still own the API with the same generation, and importer must not serve.
	var after api.PongResult
	apiOK(t, dir, api.MethodPing, api.EmptyParams{}, &after)
	if after.Generation != original.Generation {
		t.Fatalf("API generation changed after rollback: got %+v want %+v", after, original)
	}
	if _, err := os.Stat(filepath.Join(faultDir, "importer-served")); err == nil {
		t.Fatal("importer served connections after compact decode failure")
	} else if !os.IsNotExist(err) {
		t.Fatal(err)
	}

	// Pane remains live and usable on the old server with its history intact.
	apiOK(t, dir, api.MethodPaneSendText, api.PaneSendTextParams{
		PaneID: pane,
		Text:   "echo STILL_ALIVE_ON_OLD\n",
	}, nil)
	waitRead(t, dir, pane, "STILL_ALIVE_ON_OLD")
	var read api.PaneReadResult
	apiOK(t, dir, api.MethodPaneRead, api.PaneReadParams{PaneID: pane, Lines: 120}, &read)
	if !strings.Contains(read.Text, "row-000") || !strings.Contains(read.Text, "BEFORE_CORRUPT") {
		t.Fatalf("old server lost history after rollback:\n%s", read.Text)
	}
}
