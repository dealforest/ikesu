package server

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	vt "github.com/charmbracelet/x/vt"
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/teststate"
)

func TestLiveHandoffCompactHistoryNegotiation(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	cases := []struct {
		name        string
		faultEnv    string
		wantCompact bool
	}{
		{"matching", "", true},
		{"legacy_v0", "compact-version:0", false},
		{"legacy_v1", "compact-version:1", false},
		{"future_v99", "compact-version:99", false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			runCompactHistoryNegotiationTest(t, tc.faultEnv, tc.wantCompact)
		})
	}
}

func runCompactHistoryNegotiationTest(t *testing.T, faultEnv string, wantCompact bool) {
	teststate.Lock(t)
	useTestShellPrompt(t)
	if faultEnv != "" {
		teststate.Setenv(t, handoffImportFaultEnv, faultEnv)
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

	apiOK(t, dir, api.MethodPaneSendText, api.PaneSendTextParams{
		PaneID: pane,
		Text:   "i=0; while [ $i -lt 120 ]; do printf '\\033[32mhist-%03d\\033[0m 日本語 row\\n' $i; i=$((i+1)); done; echo HIST_READY\n",
	}, nil)
	waitRead(t, dir, pane, "HIST_READY")

	var sawCompact bool
	handoffTestBeforeSendState = func(st *handoffState) {
		if len(st.Panes) > 0 && vt.HasCompactHandoff(st.Panes[0].Terminal) {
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

	if sawCompact != wantCompact {
		t.Fatalf("sawCompact=%v want=%v", sawCompact, wantCompact)
	}
	var pong api.PongResult
	apiOK(t, dir, api.MethodPing, api.EmptyParams{}, &pong)
	if pong.Version != "test-importer" {
		t.Fatalf("expected importer version, got %+v", pong)
	}
	var read api.PaneReadResultEnvelope
	lines := uint32(150)
	apiOK(t, dir, api.MethodPaneRead, api.PaneReadParams{PaneID: pane, Source: "recent", Format: "text", Lines: &lines}, &read)
	if !strings.Contains(read.Read.Text, "hist-000") || !strings.Contains(read.Read.Text, "hist-119") || !strings.Contains(read.Read.Text, "HIST_READY") {
		t.Fatalf("history missing after live handoff:\n%s", read.Read.Text)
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
		if len(st.Panes) == 0 || len(st.Panes[0].Terminal) < 32 {
			return
		}
		// Truncate the compact gob payload in flight so UnmarshalHandoff fails
		// inside the real importer process.
		st.Panes[0].Terminal = st.Panes[0].Terminal[:len(st.Panes[0].Terminal)/2]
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

	apiOK(t, dir, api.MethodPaneSendText, api.PaneSendTextParams{
		PaneID: pane,
		Text:   "echo STILL_ALIVE_ON_OLD\n",
	}, nil)
	waitRead(t, dir, pane, "STILL_ALIVE_ON_OLD")
	var read api.PaneReadResultEnvelope
	lines := uint32(120)
	apiOK(t, dir, api.MethodPaneRead, api.PaneReadParams{PaneID: pane, Source: "recent", Format: "text", Lines: &lines}, &read)
	if !strings.Contains(read.Read.Text, "row-000") || !strings.Contains(read.Read.Text, "BEFORE_CORRUPT") {
		t.Fatalf("old server lost history after rollback:\n%s", read.Read.Text)
	}
}
