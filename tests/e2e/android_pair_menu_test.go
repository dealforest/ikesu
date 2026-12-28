package e2e

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/creack/pty"

	"github.com/kazuph/ikesu/internal/bridge/android"
)

// pairScreenW and pairScreenH are large enough for the pairing QR code, so the
// QR (not only the "window too small" message) must show in the popup.
const (
	pairScreenW = 200
	pairScreenH = 80
)

// TestAndroidPairMenuRunsCurrentBridgeCommand opens the global menu's Android
// pairing entry for a linked kazuph.android plugin and checks that the popup
// runs the real `ikesu bridge android pair` command. A drifted subcommand or
// argument makes the bridge print a different error, so this test fails.
func TestAndroidPairMenuRunsCurrentBridgeCommand(t *testing.T) {
	t.Parallel()

	// Every plugin file and relay setting lives under these test folders.
	cfgDir := t.TempDir()
	cfgPath := filepath.Join(cfgDir, "config.toml")
	if err := os.WriteFile(cfgPath, []byte("onboarding=false\n[experimental]\nallow_nested=true\n[session]\nresume_agents_on_restore=false\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	pluginRoot := t.TempDir()
	manifest := "id = \"kazuph.android\"\nname = \"Android\"\nversion = \"0.1.0\"\nmin_ikesu_version = \"0.2.7\"\nplatforms = [\"macos\", \"linux\"]\n"
	if err := os.WriteFile(filepath.Join(pluginRoot, "ikesu-plugin.toml"), []byte(manifest), 0o600); err != nil {
		t.Fatal(err)
	}

	// An empty RELAY_KEY hides any key exported in the developer's shell.
	s := startEnv(t, map[string]string{"IKESU_CONFIG": cfgPath, "RELAY_KEY": ""})
	s.waitFor("boot", 10*time.Second, func(tx string) bool { return strings.Contains(tx, "[menu]") })
	isolated := []string{"IKESU_CONFIG=" + cfgPath, "IKESU_STATE_DIR=" + s.stateDir, "RELAY_KEY="}
	if out, err := runIkesu(t, isolated, "--session", s.name, "plugin", "link", pluginRoot); err != nil {
		t.Fatal(out, err)
	}
	// The link must have written under the test folders, not the user's own.
	if _, err := os.Stat(filepath.Join(cfgDir, "plugins.json")); err != nil {
		t.Fatalf("plugin registry was not written under the test config folder: %v", err)
	}
	pluginState := filepath.Join(s.stateDir, "plugins", "kazuph.android")
	if _, err := os.Stat(pluginState); err != nil {
		t.Fatalf("plugin state was not created under the test state folder: %v", err)
	}

	// (a) No relay.json yet: the popup must show the missing-relay error and status 1.
	openAndroidPairMenu(t, s, termW, termH)
	s.waitFor("missing relay message", 5*time.Second, func(tx string) bool {
		return strings.Contains(tx, "relay.json がありません") && strings.Contains(tx, "終了コード 1")
	})
	s.send("\r")
	s.waitFor("popup closed after Enter", 5*time.Second, func(tx string) bool {
		return !strings.Contains(tx, "終了コード 1")
	})
	// The failed run must not keep the pairing lock while the server still runs.
	waitPairLockFree(t, pluginState)

	// (b) With relay settings, pairing starts and shows the QR code. The screen
	// is not printed on failure, because it may hold a pairing QR.
	pluginCfg := filepath.Join(cfgDir, "plugins", "config", "kazuph.android")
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
	if err := pty.Setsize(s.pt, &pty.Winsize{Cols: pairScreenW, Rows: pairScreenH}); err != nil {
		t.Fatal(err)
	}
	s.emu.Resize(pairScreenW, pairScreenH)
	// The client applies a resize only when input arrives after SIGWINCH, so a
	// marker typed into the pane drives the redraw.
	s.send("printf '\\nRESIZED\\n'\r")
	s.waitFor("resize marker", 5*time.Second, func(tx string) bool { return strings.Contains(tx, "RESIZED") })
	// Wait until the client has drawn the larger screen: the tab rule runs past the old width.
	waitScreenQuiet(t, s, pairScreenW, pairScreenH, "the resized screen", 5*time.Second, func(string) bool {
		c := s.emu.CellAt(termW+5, 1)
		return c != nil && c.Content == "─"
	})
	openAndroidPairMenu(t, s, pairScreenW, pairScreenH)
	waitScreenQuiet(t, s, pairScreenW, pairScreenH, "the pairing QR and 6-digit prompt", 5*time.Second, func(tx string) bool {
		return strings.Contains(tx, "この PC の鍵の指紋") && strings.Contains(tx, "6桁:")
	})
	s.send("\x03")
	waitScreenQuiet(t, s, pairScreenW, pairScreenH, "pairing popup to close after Ctrl-C", 5*time.Second, func(tx string) bool {
		return !strings.Contains(tx, "この PC の鍵の指紋") && !strings.Contains(tx, "6桁:")
	})
	waitPairLockFree(t, pluginState)
}

// openAndroidPairMenu opens [menu] and picks the Android pairing entry on a
// screen of w by h cells.
func openAndroidPairMenu(t *testing.T, s *session, w, h int) {
	t.Helper()
	x, y := findScreen(s, w, h, "[menu]")
	if x < 0 {
		t.Fatal("the [menu] entry is not on screen")
	}
	s.click(x, y)
	waitScreenQuiet(t, s, w, h, "the global menu", 5*time.Second, func(tx string) bool {
		return strings.Contains(tx, "Android pairing QR...")
	})
	x, y = findScreen(s, w, h, "Android pairing QR...")
	s.click(x, y)
}

// waitScreenQuiet polls a w by h screen until pred holds. It does not print the
// screen on timeout, because a pairing QR may be on it.
func waitScreenQuiet(t *testing.T, s *session, w, h int, what string, timeout time.Duration, pred func(string) bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		s.pump(time.Now().Add(100 * time.Millisecond))
		if pred(screenText(s, w, h)) {
			return
		}
	}
	t.Fatalf("timed out waiting for %s (screen omitted: it may show a pairing QR)", what)
}

// screenText returns the w by h cells of the emulator as text, like session.text.
func screenText(s *session, w, h int) string {
	var b strings.Builder
	for y := 0; y < h; y++ {
		var line strings.Builder
		for x := 0; x < w; x++ {
			if c := s.emu.CellAt(x, y); c != nil && c.Width > 0 {
				line.WriteString(c.Content)
			}
		}
		if y > 0 {
			b.WriteByte('\n')
		}
		b.WriteString(strings.TrimRight(line.String(), " "))
	}
	return b.String()
}

// findScreen returns the 0-based cell position of text on a w by h screen, or -1,-1.
func findScreen(s *session, w, h int, text string) (int, int) {
	for y := 0; y < h; y++ {
		var row strings.Builder
		cellAt := make([]int, 0, w+1) // byte offset where each column starts
		for x := 0; x < w; x++ {
			cellAt = append(cellAt, row.Len())
			if c := s.emu.CellAt(x, y); c != nil && c.Width > 0 {
				row.WriteString(c.Content)
			}
		}
		cellAt = append(cellAt, row.Len())
		i := strings.Index(row.String(), text)
		if i < 0 {
			continue
		}
		for x := 0; x < w; x++ {
			if cellAt[x] <= i && i < cellAt[x+1] {
				return x, y
			}
		}
		return w - 1, y
	}
	return -1, -1
}

// waitPairLockFree polls until the pairing lock in stateDir can be taken, then
// releases it. A lock still held means a pairing process outlived its popup.
func waitPairLockFree(t *testing.T, stateDir string) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for {
		release, err := android.AcquirePairLock(stateDir)
		if err == nil {
			release()
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("the pairing lock is still held after the popup closed: %v", err)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// runIkesu runs the test binary with an explicit environment and returns its output.
func runIkesu(t *testing.T, env []string, args ...string) (string, error) {
	t.Helper()
	cmd := exec.Command(binPath, args...)
	cmd.Env = append(os.Environ(), env...)
	out, err := cmd.CombinedOutput()
	return string(out), err
}
