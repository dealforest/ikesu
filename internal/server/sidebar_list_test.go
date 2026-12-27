package server

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/cli"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/sidebarplugin"
	"github.com/kazuph/ikesu/internal/teststate"
)

func runSidebarCLI(dir string, args ...string) (int, string, string) {
	var stdout, stderr bytes.Buffer
	socket := filepath.Join(dir, "ikesu.sock")
	code := cli.Run(append([]string{"sidebar"}, args...), cli.Options{
		Stdout: &stdout,
		Stderr: &stderr,
		Getenv: func(k string) string {
			if k == "IKESU_SOCKET_PATH" {
				return socket
			}
			return ""
		},
	})
	return code, stdout.String(), stderr.String()
}

func waitSidebarCondition(t *testing.T, dir string, desc string, pred func(api.SidebarListResult) bool) api.SidebarListResult {
	t.Helper()
	deadline := time.Now().Add(8 * time.Second)
	var last api.SidebarListResult
	for time.Now().Before(deadline) {
		var res api.SidebarListResult
		apiOK(t, dir, api.MethodSidebarList, api.EmptyParams{}, &res)
		last = res
		if pred(res) {
			return res
		}
		time.Sleep(25 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s; last=%+v", desc, last)
	return last
}

func TestSidebarCLIDisabled(t *testing.T) {
	if teststate.RunIsolatedParallel(t) {
		return
	}
	teststate.Lock(t)
	cfg := filepath.Join(t.TempDir(), "config.toml")
	if err := os.WriteFile(cfg, []byte("onboarding=false\n[session]\nresume_agents_on_restore=false\n[ui.sidebar_plugins]\nenabled=false\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	teststate.Setenv(t, config.EnvVar, cfg)
	dir, done := startTestServer(t)
	defer stopServer(t, dir, done)

	code, stdout, stderr := runSidebarCLI(dir)
	if code != 1 || stdout != "" || !strings.Contains(stderr, "disabled") {
		t.Fatalf("disabled text: code=%d stdout=%q stderr=%q", code, stdout, stderr)
	}

	code, stdout, stderr = runSidebarCLI(dir, "--json")
	if code != 1 || stderr != "" {
		t.Fatalf("disabled json: code=%d stdout=%q stderr=%q", code, stdout, stderr)
	}
	var res api.SidebarListResult
	if err := json.Unmarshal([]byte(stdout), &res); err != nil {
		t.Fatalf("unmarshal disabled json: %v (%q)", err, stdout)
	}
	if res.Enabled || len(res.Plugins) != 0 {
		t.Fatalf("disabled json result = %+v", res)
	}
}

func TestSidebarCLIStatesAndLookup(t *testing.T) {
	if teststate.RunIsolatedParallel(t) {
		return
	}
	teststate.Lock(t)
	tmp := t.TempDir()
	cfg := filepath.Join(tmp, "config.toml")
	if err := os.WriteFile(cfg, []byte("onboarding=false\n[session]\nresume_agents_on_restore=false\n[ui.sidebar_plugins]\nenabled=true\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	pluginRoot := sidebarplugin.Dir(cfg)
	leftDir := filepath.Join(pluginRoot, "left")
	rightDir := filepath.Join(pluginRoot, "right")
	if err := os.MkdirAll(leftDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(rightDir, 0o700); err != nil {
		t.Fatal(err)
	}

	runCountFile := filepath.Join(tmp, "resources.count")
	writeScript := func(path, body string) {
		t.Helper()
		if err := os.WriteFile(path, []byte(body), 0o700); err != nil {
			t.Fatal(err)
		}
	}

	// 1) Left plugin with custom Japanese title, ANSI color, bar glyphs, and execution counter.
	writeScript(filepath.Join(pluginRoot, "resources.1m.sh"), "#!/bin/sh\n# ikesu.title = マシン\n# ikesu.order = 1\necho x >> "+runCountFile+"\nprintf '\\033[32mCPU ████░░ 65%%\\033[0m\\nMEM ██░░░░ 30%%\\n'\n")
	// 2) Right plugin.
	writeScript(filepath.Join(rightDir, "usage.5m.sh"), "#!/bin/sh\n# ikesu.order = 2\nprintf '\\033[36mClaude ▓▓░░ 27%%\\033[0m\\n'\n")
	// 3) Failing plugin (never succeeded).
	writeScript(filepath.Join(pluginRoot, "broken.1m.sh"), "#!/bin/sh\n# ikesu.order = 3\nexit 2\n")
	// 4) Duplicate title/stem across left and right.
	writeScript(filepath.Join(leftDir, "dup.1m.sh"), "#!/bin/sh\n# ikesu.title = 共通\n# ikesu.order = 4\nprintf 'left-dup\\n'\n")
	writeScript(filepath.Join(rightDir, "dup.1m.sh"), "#!/bin/sh\n# ikesu.title = 共通\n# ikesu.order = 5\nprintf 'right-dup\\n'\n")
	// 5) Slow plugin that stays not-yet-run during initial check.
	writeScript(filepath.Join(pluginRoot, "pending.1m.sh"), "#!/bin/sh\n# ikesu.order = 6\nsleep 15\nprintf 'late\\n'\n")

	teststate.Setenv(t, config.EnvVar, cfg)
	dir, done := startTestServer(t)
	defer stopServer(t, dir, done)

	// Wait until the fast plugins finish their first run while pending is still running.
	waitSidebarCondition(t, dir, "initial fast plugins ran", func(res api.SidebarListResult) bool {
		if !res.Enabled || len(res.Plugins) != 6 {
			return false
		}
		doneCount := 0
		for _, p := range res.Plugins {
			if p.File != "pending.1m.sh" && p.Ran {
				doneCount++
			}
		}
		return doneCount == 5
	})

	// Pending plugin must report not-run-yet distinctly before it completes.
	code, stdout, stderr := runSidebarCLI(dir, "pending")
	if code != 0 || stderr != "" || !strings.Contains(stdout, "(not run yet)") {
		t.Fatalf("pending text: code=%d stdout=%q stderr=%q", code, stdout, stderr)
	}
	code, stdout, stderr = runSidebarCLI(dir, "pending", "--json")
	if code != 0 || stderr != "" {
		t.Fatalf("pending json: code=%d stdout=%q stderr=%q", code, stdout, stderr)
	}
	var pendingRes api.SidebarListResult
	if err := json.Unmarshal([]byte(stdout), &pendingRes); err != nil {
		t.Fatal(err)
	}
	if len(pendingRes.Plugins) != 1 || pendingRes.Plugins[0].Ran || pendingRes.Plugins[0].UpdatedAt != nil || pendingRes.Plugins[0].Error != "" {
		t.Fatalf("pending json item = %+v", pendingRes.Plugins)
	}

	// Lookup by Japanese title and by file stem; ANSI stripped, bar glyphs kept,
	// and heading includes local updated time.
	for _, query := range []string{"マシン", "resources"} {
		code, stdout, stderr = runSidebarCLI(dir, query)
		if code != 0 || stderr != "" {
			t.Fatalf("query %q: code=%d stdout=%q stderr=%q", query, code, stdout, stderr)
		}
		if !strings.Contains(stdout, "マシン") || !strings.Contains(stdout, "updated ") || !strings.Contains(stdout, "CPU ████░░ 65%") || strings.Contains(stdout, "\x1b[") {
			t.Fatalf("query %q unexpected output: %q", query, stdout)
		}
	}

	// Right sidebar plugin is also returned regardless of display client state.
	code, stdout, stderr = runSidebarCLI(dir, "usage", "--json")
	if code != 0 || stderr != "" {
		t.Fatalf("usage json: code=%d stdout=%q stderr=%q", code, stdout, stderr)
	}
	var usageRes api.SidebarListResult
	if err := json.Unmarshal([]byte(stdout), &usageRes); err != nil {
		t.Fatal(err)
	}
	if len(usageRes.Plugins) != 1 {
		t.Fatalf("usage plugins = %+v", usageRes.Plugins)
	}
	u := usageRes.Plugins[0]
	if u.File != "right/usage.5m.sh" || u.Title != "usage" || u.Position != "right" || u.IntervalSeconds != 300 || !u.Ran || u.UpdatedAt == nil || u.Error != "" || len(u.Lines) != 1 || u.Lines[0] != "Claude ▓▓░░ 27%" {
		t.Fatalf("usage json item = %+v", u)
	}
	if _, err := time.Parse(time.RFC3339, *u.UpdatedAt); err != nil {
		t.Fatalf("invalid updated_at %q: %v", *u.UpdatedAt, err)
	}

	// Reading via CLI must NOT re-execute the plugin script.
	beforeRuns, err := os.ReadFile(runCountFile)
	if err != nil {
		t.Fatal(err)
	}
	for range 3 {
		if code, _, _ := runSidebarCLI(dir, "resources"); code != 0 {
			t.Fatalf("repeated resources lookup failed with code %d", code)
		}
	}
	afterRuns, err := os.ReadFile(runCountFile)
	if err != nil {
		t.Fatal(err)
	}
	if string(beforeRuns) != string(afterRuns) {
		t.Fatalf("sidebar CLI re-executed script: before=%d after=%d", len(beforeRuns), len(afterRuns))
	}

	// Failing plugin (never succeeded) must exit 1 and show error, not empty success.
	code, stdout, stderr = runSidebarCLI(dir, "broken")
	if code != 1 || !strings.Contains(stdout, "error:") {
		t.Fatalf("broken text: code=%d stdout=%q stderr=%q", code, stdout, stderr)
	}

	// Unknown name and explicit empty name return distinct errors.
	code, _, stderr = runSidebarCLI(dir, "does-not-exist")
	if code != 1 || !strings.Contains(stderr, "not found") {
		t.Fatalf("unknown name: code=%d stderr=%q", code, stderr)
	}
	code, stdout, stderr = runSidebarCLI(dir, "")
	if code != 1 || stdout != "" || !strings.Contains(stderr, "not found") {
		t.Fatalf("empty name: code=%d stdout=%q stderr=%q", code, stdout, stderr)
	}
	code, stdout, stderr = runSidebarCLI(dir, "", "usage")
	if code != 2 || stdout != "" || !strings.Contains(stderr, "usage:") {
		t.Fatalf("empty name + extra arg: code=%d stdout=%q stderr=%q", code, stdout, stderr)
	}

	// Duplicate title and duplicate stem both fail with candidate list; full relative file disambiguates.
	for _, dupQuery := range []string{"共通", "dup"} {
		code, _, stderr = runSidebarCLI(dir, dupQuery)
		if code != 1 || !strings.Contains(stderr, "left/dup.1m.sh") || !strings.Contains(stderr, "right/dup.1m.sh") {
			t.Fatalf("ambiguous %q: code=%d stderr=%q", dupQuery, code, stderr)
		}
	}
	code, stdout, stderr = runSidebarCLI(dir, "right/dup.1m.sh")
	if code != 0 || stderr != "" || !strings.Contains(stdout, "right-dup") {
		t.Fatalf("disambiguated file lookup: code=%d stdout=%q stderr=%q", code, stdout, stderr)
	}

	// Full list returns exit 1 because broken failed, while printing all sections.
	code, stdout, _ = runSidebarCLI(dir)
	if code != 1 || !strings.Contains(stdout, "マシン") || !strings.Contains(stdout, "usage") || !strings.Contains(stdout, "error:") {
		t.Fatalf("full list with failure: code=%d stdout=%q", code, stdout)
	}

	// Also verify folded sections are still returned by toggling fold via a real display client.
	c := dialClient(t, dir)
	defer c.conn.Close()
	c.send(t, clientMsg{Type: "hello", Cols: 120, Rows: 30})
	c.readUntil(t, 5*time.Second, func(m clientMsg) bool {
		return m.Type == "output" && c.lastInput != nil && c.lastInput.SidebarPanel != nil
	})
	key := "resources.1m.sh"
	c.send(t, clientMsg{Type: "sidebar_panel_toggle", PanelKey: &key})
	c.readUntil(t, 5*time.Second, func(m clientMsg) bool {
		if m.Type != "output" || c.lastInput == nil || c.lastInput.SidebarPanel == nil {
			return false
		}
		for _, sec := range c.lastInput.SidebarPanel.Sections {
			if sec.Key == key && sec.Collapsed {
				return true
			}
		}
		return false
	})
	code, stdout, stderr = runSidebarCLI(dir, "マシン")
	if code != 0 || stderr != "" || !strings.Contains(stdout, "CPU ████░░ 65%") {
		t.Fatalf("folded plugin missing from CLI: code=%d stdout=%q stderr=%q", code, stdout, stderr)
	}
}

func TestSidebarCLIRetainsPreviousOutputOnFailure(t *testing.T) {
	if teststate.RunIsolatedParallel(t) {
		return
	}
	teststate.Lock(t)
	tmp := t.TempDir()
	cfgPath := filepath.Join(tmp, "config.toml")
	if err := os.WriteFile(cfgPath, []byte("onboarding=false\n[session]\nresume_agents_on_restore=false\n[ui.sidebar_plugins]\nenabled=true\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	pluginRoot := sidebarplugin.Dir(cfgPath)
	if err := os.MkdirAll(pluginRoot, 0o700); err != nil {
		t.Fatal(err)
	}
	modeFile := filepath.Join(tmp, "mode")
	script := "#!/bin/sh\nmode=$(cat " + modeFile + " 2>/dev/null || echo ok)\nif [ \"$mode\" = \"fail\" ]; then exit 3; fi\nprintf '\\033[33mDISK ████░░ 70%%\\033[0m\\n'\n"
	if err := os.WriteFile(filepath.Join(pluginRoot, "flaky.1m.sh"), []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	teststate.Setenv(t, config.EnvVar, cfgPath)
	dir, done := startTestServer(t)
	defer stopServer(t, dir, done)

	// 1) Initial success captures lines and updated_at.
	res := waitSidebarCondition(t, dir, "initial flaky success", func(r api.SidebarListResult) bool {
		return r.Enabled && len(r.Plugins) == 1 && r.Plugins[0].Ran && r.Plugins[0].Error == "" && len(r.Plugins[0].Lines) == 1
	})
	if res.Plugins[0].UpdatedAt == nil || res.Plugins[0].Lines[0] != "DISK ████░░ 70%" {
		t.Fatalf("initial flaky = %+v", res.Plugins[0])
	}
	origUpdatedAt := *res.Plugins[0].UpdatedAt
	origParsed, err := time.Parse(time.RFC3339, origUpdatedAt)
	if err != nil {
		t.Fatalf("parse updated_at: %v", err)
	}
	wantLocalTime := origParsed.Local().Format("15:04:05")

	// 2) Switch script to fail and trigger a natural rerun by widening the left sidebar.
	if err := os.WriteFile(modeFile, []byte("fail"), 0o600); err != nil {
		t.Fatal(err)
	}
	c := dialClient(t, dir)
	defer c.conn.Close()
	c.send(t, clientMsg{Type: "hello", Cols: 120, Rows: 30})
	c.readUntil(t, 5*time.Second, func(m clientMsg) bool {
		return m.Type == "output" && c.lastInput != nil && c.lastInput.State.SidebarArea().W > 0
	})
	w := c.lastInput.State.SidebarArea().W
	drag := fmt.Sprintf("\x1b[<0;%d;5M\x1b[<32;%d;5M\x1b[<0;%d;5m", w, w+4, w+4)
	c.send(t, clientMsg{Type: "input", Data: encode64([]byte(drag))})
	waitSidebarCondition(t, dir, "flaky failure after width rerun", func(r api.SidebarListResult) bool {
		return len(r.Plugins) == 1 && r.Plugins[0].Error != ""
	})

	code, stdout, stderr := runSidebarCLI(dir, "flaky")
	if code != 1 || stderr != "" || !strings.Contains(stdout, "error:") || !strings.Contains(stdout, "DISK ████░░ 70%") || !strings.Contains(stdout, "updated "+wantLocalTime) {
		t.Fatalf("failure text: code=%d stdout=%q stderr=%q", code, stdout, stderr)
	}
	code, stdout, stderr = runSidebarCLI(dir, "flaky", "--json")
	if code != 1 || stderr != "" {
		t.Fatalf("failure json: code=%d stdout=%q stderr=%q", code, stdout, stderr)
	}
	var failRes api.SidebarListResult
	if err := json.Unmarshal([]byte(stdout), &failRes); err != nil {
		t.Fatal(err)
	}
	if len(failRes.Plugins) != 1 || failRes.Plugins[0].UpdatedAt == nil || *failRes.Plugins[0].UpdatedAt != origUpdatedAt || len(failRes.Plugins[0].Lines) != 1 || failRes.Plugins[0].Lines[0] != "DISK ████░░ 70%" || failRes.Plugins[0].Error == "" {
		t.Fatalf("failure json item = %+v", failRes.Plugins)
	}
}
