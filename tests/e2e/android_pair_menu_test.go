package e2e

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// TestAndroidPairMenuRunsCurrentBridgeCommand opens the global menu's Android
// pairing entry for a linked kazuph.android plugin and checks that the popup
// runs the real `ikesu bridge android pair` command. A drifted subcommand or
// argument makes the bridge print a different error, so this test fails.
func TestAndroidPairMenuRunsCurrentBridgeCommand(t *testing.T) {
	t.Parallel()
	t.Cleanup(func() {
		out, err := exec.Command("ps", "-axww", "-o", "command=").Output()
		if err != nil {
			t.Logf("list processes: %v", err)
			return
		}
		if strings.Contains(string(out), binPath+" bridge android pair") {
			t.Error("ikesu bridge android pair is still running after the popup closed")
		}
	})

	// Every plugin file and relay setting lives under these test folders.
	cfgDir := t.TempDir()
	cfgPath := filepath.Join(cfgDir, "config.toml")
	if err := os.WriteFile(cfgPath, []byte("onboarding=false\n[session]\nresume_agents_on_restore=false\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	pluginRoot := t.TempDir()
	manifest := "id = \"kazuph.android\"\nname = \"Android\"\nversion = \"0.1.0\"\nmin_ikesu_version = \"0.2.7\"\nplatforms = [\"macos\", \"linux\"]\n"
	if err := os.WriteFile(filepath.Join(pluginRoot, "ikesu-plugin.toml"), []byte(manifest), 0o600); err != nil {
		t.Fatal(err)
	}

	s := startEnv(t, map[string]string{"IKESU_CONFIG": cfgPath})
	s.waitFor("boot", 10*time.Second, func(tx string) bool { return strings.Contains(tx, "[menu]") })
	isolated := []string{"IKESU_CONFIG=" + cfgPath, "IKESU_STATE_DIR=" + s.stateDir}
	if out, err := runIkesu(t, isolated, "--session", s.name, "plugin", "link", pluginRoot); err != nil {
		t.Fatal(out, err)
	}
	// The link must have written under the test folders, not the user's own.
	if _, err := os.Stat(filepath.Join(cfgDir, "plugins.json")); err != nil {
		t.Fatalf("plugin registry was not written under the test config folder: %v", err)
	}
	if _, err := os.Stat(filepath.Join(s.stateDir, "plugins", "kazuph.android")); err != nil {
		t.Fatalf("plugin state was not created under the test state folder: %v", err)
	}

	// (a) No relay.json yet: the popup must show the missing-relay error and status 1.
	openAndroidPairMenu(t, s)
	s.waitFor("missing relay message", 5*time.Second, func(tx string) bool {
		return strings.Contains(tx, "relay.json がありません") && strings.Contains(tx, "終了コード 1")
	})
	s.send("\r")
	s.waitFor("popup closed after Enter", 5*time.Second, func(tx string) bool {
		return !strings.Contains(tx, "終了コード 1")
	})

	// (b) With relay settings, pairing starts: it prints the key fingerprint, or
	// asks for a larger window when the small pane cannot fit the QR code.
	// The screen is not printed on failure, because it may hold a pairing QR.
	pluginCfg := filepath.Join(cfgDir, "plugins", "config", "kazuph.android")
	pluginState := filepath.Join(s.stateDir, "plugins", "kazuph.android")
	relayEnv := append(append([]string{}, isolated...),
		"IKESU_PLUGIN_CONFIG_DIR="+pluginCfg,
		"IKESU_PLUGIN_STATE_DIR="+pluginState,
	)
	// Relay setup output can contain the room key, so only the error is shown.
	if _, err := runIkesu(t, relayEnv, "bridge", "android", "relay-setup", "--url", "wss://127.0.0.1:9"); err != nil {
		t.Fatal("relay-setup failed: ", err)
	}
	if _, err := os.Stat(filepath.Join(pluginCfg, "relay.json")); err != nil {
		t.Fatalf("relay settings were not written under the test plugin folder: %v", err)
	}
	openAndroidPairMenu(t, s)
	waitQuiet(t, s, "pairing to start", 5*time.Second, func(tx string) bool {
		return strings.Contains(tx, "この PC の鍵の指紋") || strings.Contains(tx, "収まりません")
	})
	s.send("\x03")
	waitQuiet(t, s, "pairing popup to close after Ctrl-C", 5*time.Second, func(tx string) bool {
		return !strings.Contains(tx, "この PC の鍵の指紋") && !strings.Contains(tx, "収まりません") && !strings.Contains(tx, "アプリで QR を読み")
	})
}

// openAndroidPairMenu opens [menu] and picks the Android pairing entry.
func openAndroidPairMenu(t *testing.T, s *session) {
	t.Helper()
	x, y := s.find("[menu]")
	if x < 0 {
		t.Fatal("the [menu] entry is not on screen")
	}
	s.click(x, y)
	s.waitFor("global menu", 5*time.Second, func(tx string) bool {
		return strings.Contains(tx, "Android pairing QR...")
	})
	x, y = s.find("Android pairing QR...")
	s.click(x, y)
}

// waitQuiet is waitFor without printing the screen on timeout.
func waitQuiet(t *testing.T, s *session, what string, timeout time.Duration, pred func(string) bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		s.pump(time.Now().Add(100 * time.Millisecond))
		if pred(s.text()) {
			return
		}
	}
	t.Fatalf("timed out waiting for %s (screen omitted: it may show a pairing QR)", what)
}

// runIkesu runs the test binary with an explicit environment and returns its output.
func runIkesu(t *testing.T, env []string, args ...string) (string, error) {
	t.Helper()
	cmd := exec.Command(binPath, args...)
	cmd.Env = append(os.Environ(), env...)
	out, err := cmd.CombinedOutput()
	return string(out), err
}
