package e2e

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/bridge/core"
)

// The three bridges of an older version are replaced after a handoff. The
// Android one of 0.4.391 and earlier has no start in its record.
// BRIDGE_BASELINE_BINARY names a binary of such a version; without it
// the current one runs and its records are rewritten to that form.
func TestBridgeRefreshReplacesBridgesOfAnOlderVersion(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("the Mac dialog and Android bridges run on macOS")
	}
	if runIsolatedParallel(t) {
		return
	}
	old := os.Getenv("BRIDGE_BASELINE_BINARY")
	baseline := old != ""
	if !baseline {
		old = binPath
	}
	// Nothing leaves this machine: Slack is a local stand-in, and nobody
	// listens at the relay's address.
	slack := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`{"ok":true,"user_id":"U0","messages":[]}`))
	}))
	defer slack.Close()
	configDir := t.TempDir()
	write := func(path string, data any, mode os.FileMode) {
		t.Helper()
		body, isText := data.(string)
		if !isText {
			raw, err := json.Marshal(data)
			if err != nil {
				t.Fatal(err)
			}
			body = string(raw)
		}
		if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(body), mode); err != nil {
			t.Fatal(err)
		}
	}
	config := filepath.Join(configDir, "config.toml")
	write(config, "onboarding=false\n[session]\nresume_agents_on_restore = false\n", 0600)
	pluginConfig := func(id string) string { return filepath.Join(configDir, "plugins", "config", id) }
	credentials := filepath.Join(configDir, "credentials")
	write(credentials, "SLACK_BOT_TOKEN=dummy\nSLACK_CHANNEL=dummy\n", 0600)
	write(filepath.Join(pluginConfig("kazuph.slack-decisions"), "config.json"), map[string]any{
		"slack_api_base": slack.URL, "credentials_env_files": []string{credentials}, "no_keychain": true, "no_pass": true, "socket_mode": false,
	}, 0600)
	helper := filepath.Join(configDir, "dialog-helper")
	write(helper, "#!/bin/sh\nprintf '{\"result\":\"later\"}\\n'\n", 0700)
	helperJSON, err := json.Marshal([]string{helper})
	if err != nil {
		t.Fatal(err)
	}
	relay := exec.Command(old, "bridge", "android", "relay-setup", "--url", "ws://127.0.0.1:9")
	relay.Env = append(os.Environ(), "IKESU_PLUGIN_CONFIG_DIR="+pluginConfig("kazuph.android"), "IKESU_CONFIG="+config)
	if out, err := relay.CombinedOutput(); err != nil {
		t.Fatalf("relay setup: %v %s", err, out)
	}

	s := startVersionMode(t, map[string]string{"IKESU_CONFIG": config, "MAC_DIALOG_HELPER_CMD": string(helperJSON),
		"SLACK_BOT_TOKEN": "dummy", "SLACK_CHANNEL": "dummy", "SLACK_DECISIONS_CHANNEL": "dummy"}, false, old, "")
	s.waitFor("shell", 5*time.Second, func(text string) bool { return strings.Contains(text, "❯") })
	bridges := []struct{ kind, id, manifest string }{
		{"android", "kazuph.android", "../../apps/android/bridge"},
		{"slack", "kazuph.slack-decisions", "../../apps/slack-decisions"},
		{"mac-dialog", "kazuph.mac-dialog-decisions", "../../apps/mac-dialog-decisions"},
	}
	stateDir := func(id string) string { return filepath.Join(s.stateDir, "plugins", id) }
	t.Cleanup(func() {
		for _, bridge := range bridges {
			if info, alive := core.OwnerAlive(stateDir(bridge.id)); alive {
				_ = syscall.Kill(info.PID, syscall.SIGTERM)
				waitForSpaceGrantState(t, bridge.kind+" bridge cleanup", func() bool { return !core.LockHeld(stateDir(bridge.id)) })
			}
		}
	})
	before := map[string]core.DaemonInfo{}
	for _, bridge := range bridges {
		manifest, err := filepath.Abs(bridge.manifest)
		if err != nil {
			t.Fatal(err)
		}
		s.rpc("plugin.link", map[string]any{"path": manifest}, nil)
		s.rpc(api.MethodGuardBridgeEnsure, api.GuardBridgeEnsureParams{PluginID: bridge.id}, nil)
	}
	for _, bridge := range bridges {
		var info core.DaemonInfo
		waitForSpaceGrantState(t, "old "+bridge.kind+" bridge", func() bool {
			var alive bool
			info, alive = core.OwnerAlive(stateDir(bridge.id))
			return alive
		})
		if !baseline {
			info.Version = "0.0.1"
			if bridge.kind == "android" {
				info.Started = 0
			}
			if err := core.WriteDaemonInfo(stateDir(bridge.id), info); err != nil {
				t.Fatal(err)
			}
		}
		if bridge.kind == "android" && info.Started != 0 {
			t.Fatalf("this version is no baseline, its Android record has a start: %+v", info)
		}
		before[bridge.kind] = info
	}
	if out, err := s.cli("server", "live-handoff", "--import-exe", binPath); err != nil {
		t.Fatalf("handoff: %v %s", err, out)
	}
	out, err := s.cli("guard", "bridge-refresh")
	if err != nil {
		t.Fatalf("refresh: %v %s", err, out)
	}
	after := map[string]core.DaemonInfo{}
	for _, bridge := range bridges {
		info, alive := core.OwnerAlive(stateDir(bridge.id))
		if was := before[bridge.kind]; !alive || info.PID == was.PID || info.Version == was.Version || info.Started == 0 {
			t.Errorf("%s: %+v (alive %v) after %+v", bridge.kind, info, alive, was)
		} else if err := syscall.Kill(was.PID, 0); err != syscall.ESRCH {
			t.Errorf("%s: the old process %d is still there: %v", bridge.kind, was.PID, err)
		}
		if !strings.Contains(out, fmt.Sprintf("bridge %s: %s -> %s, registered (%d)", bridge.kind, before[bridge.kind].Version, info.Version, info.PID)) {
			t.Errorf("%s is not in the report:\n%s", bridge.kind, out)
		}
		after[bridge.kind] = info
	}
	// Nothing is replaced twice.
	if out, err := s.cli("guard", "bridge-refresh"); err != nil {
		t.Fatalf("second refresh: %v %s", err, out)
	}
	for _, bridge := range bridges {
		if info, alive := core.OwnerAlive(stateDir(bridge.id)); !alive || info != after[bridge.kind] {
			t.Errorf("%s was replaced again: %+v, before %+v", bridge.kind, info, after[bridge.kind])
		}
	}
	t.Logf("before %+v\nafter %+v", before, after)
}
