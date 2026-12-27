package server

import (
	"bufio"
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/kazuph/ikesu/internal/guard"
	"github.com/kazuph/ikesu/internal/plugin"
)

func TestOfficialGuardBridgeLaunchers(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ id, dir, kind string }{
		{"kazuph.android", "android/bridge", "android"},
		{"kazuph.mac-dialog-decisions", "mac-dialog-decisions", "mac-dialog"},
		{"kazuph.slack-decisions", "slack-decisions", "slack"},
	} {
		p := plugin.Installed{Manifest: plugin.Manifest{ID: tc.id}, Root: filepath.Join("../../apps", tc.dir)}
		if got := officialBridge(p, []string{"./ensure-daemon"}); got != tc.kind {
			t.Errorf("%s launcher recognized as %q", tc.id, got)
		}
		body, err := os.ReadFile(filepath.Join(p.Root, "ensure-daemon"))
		if err != nil {
			t.Fatal(err)
		}
		p.Root = t.TempDir()
		if err := os.WriteFile(filepath.Join(p.Root, "ensure-daemon"), append([]byte("#!/bin/sh\nexit 0\n"), body...), 0700); err != nil {
			t.Fatal(err)
		}
		if got := officialBridge(p, []string{"./ensure-daemon"}); got != "" {
			t.Errorf("modified %s wrapper was trusted", tc.id)
		}
	}
}

func TestGuardBridgeStartIsRegisteredAndLogged(t *testing.T) {
	bash, err := exec.LookPath("bash")
	if err != nil {
		t.Skip("bash is needed")
	}
	var log bytes.Buffer
	oldLog, oldLook := guardBridgeLog, lookAtBridgeProcess
	guardBridgeLog = &log
	// The server has another parent at every look, as when the one before it ends.
	looks := 0
	lookAtBridgeProcess = func(pid int) (int, string, error) {
		parent, start, err := oldLook(pid)
		if pid == os.Getpid() {
			looks++
			parent = 1 + looks%2*(parent-1)
		}
		return parent, start, err
	}
	t.Cleanup(func() { guardBridgeLog, lookAtBridgeProcess = oldLog, oldLook })
	dir := t.TempDir()
	// "bash bridge android ensure" runs this file; its child stands for "ikesu run".
	if err := os.WriteFile(filepath.Join(dir, "bridge"), []byte("sleep 60 & echo $!; read line; kill $!\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	s := &Server{executable: bash}
	cmd := exec.Command(bash) // replaced by the ensure
	cmd.Dir = dir
	in, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	root, err := filepath.Abs("../../apps/android/bridge")
	if err != nil {
		t.Fatal(err)
	}
	if err := s.startGuardPlugin(plugin.Installed{Manifest: plugin.Manifest{ID: "kazuph.android"}, Root: root}, []string{"./ensure-daemon"}, cmd); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = in.Close(); _ = cmd.Wait() })
	line, err := bufio.NewReader(out).ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	run, err := strconv.Atoi(strings.TrimSpace(line))
	if err != nil {
		t.Fatal(err)
	}
	argv := []string{"env", "A=b", bash, "bridge", "android", "run"}

	launch := s.guardBridgeLaunch(run, argv)
	_, started, err := guard.ApprovalProcess(run)
	if err != nil || launch.Kind != "android" {
		t.Fatalf("launch %+v, %v\n%s", launch, err, &log)
	}
	s.registerGuardBridge(run, started, launch)
	if s.guardBridges[run].Kind != "android" {
		t.Fatalf("not registered: %+v\n%s", s.guardBridges, &log)
	}
	s.registerGuardBridge(run, "another start", launch)
	if launch := s.guardBridgeLaunch(os.Getppid(), argv); launch.Kind != "" {
		t.Fatalf("a stranger was accepted: %+v", launch)
	}
	var got []string
	for line := range strings.Lines(log.String()) {
		got = append(got, line)
	}
	for i, want := range []string{"ensure started (pid ", "asked to run by its ensure", "registered (pid ", "not registered: its process has ended or changed", "not registered: "} {
		if i >= len(got) || !strings.Contains(got[i], "android bridge: ") || !strings.Contains(got[i], want) {
			t.Fatalf("line %d has no %q:\n%s", i, want, &log)
		}
	}
}
