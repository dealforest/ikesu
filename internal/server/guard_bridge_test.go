package server

import (
	"bufio"
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"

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

// guardBridgeFixture is a server, the test itself, that has started the ensure of
// the Android bridge. The ensure's child, run, asks to run the bridge.
type guardBridgeFixture struct {
	s    *Server
	argv []string
	run  int
	log  *bytes.Buffer
}

func newGuardBridgeFixture(t *testing.T) guardBridgeFixture {
	t.Helper()
	bash, err := exec.LookPath("bash")
	if err != nil {
		t.Skip("bash is needed")
	}
	log := &bytes.Buffer{}
	oldLog, oldLook := guardBridgeLog, lookAtBridgeProcess
	guardBridgeLog = log
	t.Cleanup(func() { guardBridgeLog, lookAtBridgeProcess = oldLog, oldLook })
	dir := t.TempDir()
	// "bash bridge android ensure" runs this file. Linux tells starts apart only
	// by 10 ms, so the child waits for the next one.
	if err := os.WriteFile(filepath.Join(dir, "bridge"), []byte("sleep 0.05; sleep 60 & echo $!; read line; kill $!\n"), 0o600); err != nil {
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
	return guardBridgeFixture{s, []string{"env", "A=b", bash, "bridge", "android", "run"}, run, log}
}

func (f guardBridgeFixture) wantLog(t *testing.T, wants ...string) {
	t.Helper()
	lines := slices.Collect(strings.Lines(f.log.String()))
	if len(lines) != len(wants) {
		t.Fatalf("%d lines, want %d:\n%s", len(lines), len(wants), f.log)
	}
	for i, want := range wants {
		if !strings.Contains(lines[i], " android bridge: ") || !strings.Contains(lines[i], want) {
			t.Fatalf("line %d has no %q:\n%s", i, want, f.log)
		}
	}
}

func TestGuardBridgeIsRegisteredWhileTheOldServerEnds(t *testing.T) {
	f := newGuardBridgeFixture(t)
	real := lookAtBridgeProcess
	looks := 0
	lookAtBridgeProcess = func(pid int) (int, string, error) {
		parent, start, err := real(pid)
		if pid == os.Getpid() { // another parent at every look
			looks++
			parent = 1 + looks%2*(parent-1)
		}
		return parent, start, err
	}
	launch := f.s.guardBridgeLaunch(f.run, f.argv)
	_, started, err := real(f.run)
	if err != nil || launch.Kind != "android" {
		t.Fatalf("launch %+v, %v\n%s", launch, err, f.log)
	}
	f.s.registerGuardBridge(f.run, "another start", launch)
	if len(f.s.guardBridges) != 0 {
		t.Fatalf("another process was registered: %+v", f.s.guardBridges)
	}
	f.s.registerGuardBridge(f.run, started, launch)
	if p := f.s.guardBridges[f.run]; p.Kind != "android" || p.Start != started {
		t.Fatalf("not registered: %+v\n%s", f.s.guardBridges, f.log)
	}
	f.wantLog(t, "ensure started (pid ", "asked to run by its ensure", "not registered: its process is another one now", "registered (pid ")
}

// A look that fails is made again, but not for ever.
func TestGuardBridgeLooksAgain(t *testing.T) {
	for _, tc := range []struct {
		name       string
		fails      int
		registered bool
	}{{"three failures", bridgeLooks - 1, true}, {"only failures", 1 << 30, false}} {
		t.Run(tc.name, func(t *testing.T) {
			f := newGuardBridgeFixture(t)
			_, started, err := lookAtBridgeProcess(f.run)
			if err != nil {
				t.Fatal(err)
			}
			real, left := lookAtBridgeProcess, tc.fails
			lookAtBridgeProcess = func(pid int) (int, string, error) {
				if pid == f.run && left > 0 {
					left--
					return 0, "", syscall.ESRCH
				}
				return real(pid)
			}
			launch := f.s.guardBridgeLaunch(f.run, f.argv)
			if (launch.Kind == "android") != tc.registered {
				t.Fatalf("launch %+v\n%s", launch, f.log)
			}
			if !tc.registered {
				if looked := tc.fails - left; looked != bridgeLooks {
					t.Fatalf("looked %d times", looked)
				}
				f.wantLog(t, "ensure started", "not registered: cannot inspect process ancestry (looked 4 times)")
				// The same at the later step.
				f.s.registerGuardBridge(f.run, started, guardBridgeProcess{Kind: "android"})
				if len(f.s.guardBridges) != 0 {
					t.Fatalf("an unreadable process was registered: %+v", f.s.guardBridges)
				}
				return
			}
			left = tc.fails
			f.s.registerGuardBridge(f.run, started, launch)
			if f.s.guardBridges[f.run].Kind != "android" {
				t.Fatalf("not registered\n%s", f.log)
			}
		})
	}
}

// Only what the server's own ensure started may become a bridge.
func TestGuardBridgeRefusesOthers(t *testing.T) {
	f := newGuardBridgeFixture(t)
	refuse := func(name string, peer int, argv []string, reason string) {
		t.Helper()
		f.log.Reset()
		looks := 0
		real := lookAtBridgeProcess
		lookAtBridgeProcess = func(pid int) (int, string, error) {
			if pid == peer {
				looks++
			}
			return real(pid)
		}
		defer func() { lookAtBridgeProcess = real }()
		if launch := f.s.guardBridgeLaunch(peer, argv); launch.Kind != "" {
			t.Errorf("%s was accepted: %+v", name, launch)
		}
		if looks > 2 { // up to its parents and once more to be sure
			t.Errorf("%s: a final answer was asked for again (%d looks)", name, looks)
		}
		f.wantLog(t, "not registered: "+reason)
	}
	refuse("a process above the server", os.Getppid(), f.argv, errNotUnder.Error())
	// A child of the server that is no ensure, with the arguments of one: a pane's shell.
	pane := exec.Command(f.s.executable, "-c", "sleep 60", "bridge", "android", "ensure")
	if err := pane.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = pane.Process.Kill(); _ = pane.Wait() })
	refuse("a pane", pane.Process.Pid, f.argv, "not under an ensure of this server")
	other := slices.Clone(f.argv)
	other[4] = "slack"
	f.log.Reset()
	if launch := f.s.guardBridgeLaunch(f.run, other); launch.Kind != "" {
		t.Errorf("the ensure of another bridge was accepted: %+v", launch)
	}
	other = slices.Clone(f.argv)
	other[2] = "/tmp/ikesu"
	refuse("another program", f.run, other, "not under an ensure of this server")
	f.s.guardSelf.start = "1"
	refuse("a server with this pid and another start", f.run, f.argv, errNotUnder.Error())
}

func TestGuardBridgeRefusesPanes(t *testing.T) {
	p := newGuardPaneFixture(t)
	argv := []string{"env", p.s.executable, "bridge", "android", "run"}
	for name, peer := range map[string]int{"child": p.child, "orphan": p.orphan} {
		p.do(func() {
			if launch := p.s.guardBridgeLaunch(peer, argv); launch.Kind != "" {
				t.Errorf("%s of a pane was accepted: %+v", name, launch)
			}
		})
	}
}
