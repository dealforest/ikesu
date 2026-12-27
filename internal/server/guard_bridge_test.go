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

	"github.com/kazuph/ikesu/internal/api"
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

// guardBridgeFixture is a server, the test itself, that has started the ensure of
// the Android bridge. The ensure's child, run, asks to run the bridge.
type guardBridgeFixture struct {
	s    *Server
	argv []string
	run  processIdentity
	log  *bytes.Buffer
}

// identityOf may be called on the app loop, which t.Fatal would leave waiting.
func identityOf(t *testing.T, pid int) processIdentity {
	t.Helper()
	_, start, err := guard.ApprovalProcess(pid)
	if err != nil {
		t.Error(err)
	}
	return processIdentity{pid: pid, start: start}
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
	return guardBridgeFixture{s, []string{"env", "A=b", bash, "bridge", "android", "run"}, identityOf(t, run), log}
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
	if launch.Kind != "android" {
		t.Fatalf("launch %+v\n%s", launch, f.log)
	}
	f.s.registerGuardBridge(f.run.pid, "another start", launch)
	if len(f.s.guardBridges) != 0 {
		t.Fatalf("another process was registered: %+v", f.s.guardBridges)
	}
	f.s.registerGuardBridge(f.run.pid, f.run.start, launch)
	if p := f.s.guardBridges[f.run.pid]; p.Kind != "android" || p.Start != f.run.start {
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
			real, left := lookAtBridgeProcess, tc.fails
			lookAtBridgeProcess = func(pid int) (int, string, error) {
				if pid == f.run.pid && left > 0 {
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
				f.s.registerGuardBridge(f.run.pid, f.run.start, guardBridgeProcess{Kind: "android"})
				if len(f.s.guardBridges) != 0 {
					t.Fatalf("an unreadable process was registered: %+v", f.s.guardBridges)
				}
				return
			}
			left = tc.fails
			f.s.registerGuardBridge(f.run.pid, f.run.start, launch)
			if f.s.guardBridges[f.run.pid].Kind != "android" {
				t.Fatalf("not registered\n%s", f.log)
			}
		})
	}
}

// Only what the server's own ensure started may become a bridge.
func TestGuardBridgeRefusesOthers(t *testing.T) {
	f := newGuardBridgeFixture(t)
	refuse := func(name string, peer processIdentity, argv []string, reason string) {
		t.Helper()
		f.log.Reset()
		looks := 0
		real := lookAtBridgeProcess
		lookAtBridgeProcess = func(pid int) (int, string, error) {
			if pid == peer.pid {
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
	refuse("a process above the server", identityOf(t, os.Getppid()), f.argv, errNotUnder.Error())
	// A child of the server that is no ensure, with the arguments of one: a pane's shell.
	pane := exec.Command(f.s.executable, "-c", "sleep 60", "bridge", "android", "ensure")
	if err := pane.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = pane.Process.Kill(); _ = pane.Wait() })
	refuse("a pane", identityOf(t, pane.Process.Pid), f.argv, "not under an ensure of this server")
	other := slices.Clone(f.argv)
	other[4] = "slack"
	f.log.Reset()
	if launch := f.s.guardBridgeLaunch(f.run, other); launch.Kind != "" {
		t.Errorf("the ensure of another bridge was accepted: %+v", launch)
	}
	other = slices.Clone(f.argv)
	other[2] = "/tmp/ikesu"
	refuse("another program", f.run, other, "not under an ensure of this server")
	for _, start := range []string{"", "1:1", "1"} {
		refuse("another process with the pid of the one that asked", processIdentity{pid: f.run.pid, start: start}, f.argv, errNotPeer.Error())
	}
	f.s.guardSelf.start = "1"
	refuse("a server with this pid and another start", f.run, f.argv, errNotUnder.Error())
}

func TestGuardBridgeRefusesPanes(t *testing.T) {
	p := newGuardPaneFixture(t)
	argv := []string{"env", p.s.executable, "bridge", "android", "run"}
	for name, peer := range map[string]int{"child": p.child, "orphan": p.orphan} {
		p.do(func() {
			if launch := p.s.guardBridgeLaunch(identityOf(t, peer), argv); launch.Kind != "" {
				t.Errorf("%s of a pane was accepted: %+v", name, launch)
			}
		})
	}
}

// The pid of a process that could not be read may belong to another one, under
// the same ensure, by the next look.
func TestGuardBridgeRetryKeepsThePeer(t *testing.T) {
	f := newGuardBridgeFixture(t)
	real, first := lookAtBridgeProcess, true
	lookAtBridgeProcess = func(pid int) (int, string, error) {
		if pid == f.run.pid && first {
			first = false
			return 0, "", syscall.ESRCH
		}
		return real(pid)
	}
	ended := processIdentity{pid: f.run.pid, start: "1:1"}
	if launch := f.s.guardBridgeLaunch(ended, f.argv); launch.Kind != "" {
		t.Fatalf("a new process was taken for the one that asked: %+v", launch)
	}
	f.wantLog(t, "ensure started", "not registered: "+errNotPeer.Error())
}

func TestGuardBridgeKeepsAnEnsureThatCannotBeRead(t *testing.T) {
	f := newGuardBridgeFixture(t)
	real := lookAtBridgeProcess
	lookAtBridgeProcess = func(int) (int, string, error) { return 0, "", syscall.EAGAIN }
	pruneGuardBridgeProcesses(f.s.guardBridgeEnsures)
	if len(f.s.guardBridgeEnsures) != 1 {
		t.Fatal("a running ensure was forgotten")
	}
	lookAtBridgeProcess = real
	ended := exec.Command(f.s.executable, "-c", ":")
	if err := ended.Run(); err != nil {
		t.Fatal(err)
	}
	f.s.guardBridgeEnsures[ended.Process.Pid] = guardBridgeProcess{Kind: "android", Start: "1:1"}
	f.s.guardBridgeEnsures[os.Getpid()] = guardBridgeProcess{Kind: "android", Start: "1:1"}
	pruneGuardBridgeProcesses(f.s.guardBridgeEnsures)
	if len(f.s.guardBridgeEnsures) != 1 {
		t.Fatalf("ended or replaced processes were kept: %+v", f.s.guardBridgeEnsures)
	}
}

// TestGuardBridgeMatchesWhileOldServerEnds verifies deterministically that a
// registered bridge (and its child) still passes guardBridgeMatches,
// guardAnswerHuman, and guardDecisionForPeer while ancestors above the bridge
// (or the bridge's own parent link) reparent or disappear right after handoff,
// while any change at or below the bridge still fails closed.
func TestGuardBridgeMatchesWhileOldServerEnds(t *testing.T) {
	bash, err := exec.LookPath("bash")
	if err != nil {
		t.Skip("bash is needed")
	}
	dir := t.TempDir()
	// "bash bridge android run" spawns a long-lived child and prints both pids.
	if err := os.WriteFile(filepath.Join(dir, "bridge"), []byte("sleep 0.05; sleep 60 & echo $$ $!; read line; kill $!\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(bash, "bridge", "android", "run")
	cmd.Dir = dir
	in, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = in.Close(); _ = cmd.Wait() })
	line, err := bufio.NewReader(out).ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	fields := strings.Fields(line)
	if len(fields) != 2 {
		t.Fatalf("unexpected pids line %q", line)
	}
	bridgePID, err := strconv.Atoi(fields[0])
	if err != nil {
		t.Fatal(err)
	}
	childPID, err := strconv.Atoi(fields[1])
	if err != nil {
		t.Fatal(err)
	}
	bridgeID := identityOf(t, bridgePID)
	childID := identityOf(t, childPID)
	s := &Server{
		executable: bash,
		guardBridges: map[int]guardBridgeProcess{
			bridgePID: {Kind: "android", Start: bridgeID.start, Binary: bash},
		},
	}

	real := lookAtBridgeProcess
	realExe := bridgeExecutableMatches
	realArgs := bridgeProcArgs
	realWaitEntry := guardWaitEntryArgv
	t.Cleanup(func() {
		lookAtBridgeProcess = real
		bridgeExecutableMatches = realExe
		bridgeProcArgs = realArgs
		guardWaitEntryArgv = realWaitEntry
	})

	// Reparenting of the bridge's parent link and disappearance of ancestors above
	// the bridge must not reject the bridge or its child.
	looks := 0
	lookAtBridgeProcess = func(pid int) (int, string, error) {
		if pid == os.Getpid() {
			return 0, "", syscall.ESRCH
		}
		parent, start, err := real(pid)
		if pid == bridgePID {
			looks++
			if looks%2 == 0 {
				parent = 1
			}
		}
		return parent, start, err
	}
	for name, tc := range map[string]struct {
		pid   int
		start string
	}{
		"bridge": {bridgePID, bridgeID.start},
		"child":  {childPID, childID.start},
	} {
		if !s.guardBridgeMatchesPeer(tc.pid, tc.start) {
			t.Fatalf("%s rejected while ancestors above bridge were changing", name)
		}
		if err := s.guardAnswerHumanPeer(tc.pid, tc.start, false, true); err != nil {
			t.Fatalf("%s guardAnswerHumanPeer failed: %v", name, err)
		}
	}
	decision := api.Decision{
		Kind: "command_guard",
		Options: []api.DecisionOption{
			{ID: "approve", Label: "Approve", Role: "approve"},
			{ID: "space_10m", Label: "10m", Role: "approve"},
		},
	}
	if got := s.guardDecisionForPeerStart(decision, bridgePID, bridgeID.start); len(got.Options) != 2 {
		t.Fatalf("bridge lost space options during handoff: %+v", got.Options)
	}

	// Fail closed when peerStart does not match the current process (PID reused
	// after API entry check by a registered bridge, its child, a terminal, or
	// a guard entry process).
	lookAtBridgeProcess = real
	if s.guardBridgeMatchesPeer(bridgePID, "1:1") {
		t.Fatal("stale peerStart was accepted on bridge pid")
	}
	if s.guardBridgeMatchesPeer(childPID, "1:1") {
		t.Fatal("stale peerStart was accepted on bridge child pid")
	}
	if err := s.guardAnswerHumanPeer(bridgePID, "1:1", false, true); err == nil {
		t.Fatal("stale peerStart passed guardAnswerHumanPeer on bridge pid")
	}
	guardWaitEntryArgv = func(int) []string { return []string{"ikesu", "guard", "exec"} }
	if !guardWaitPeerIsEntry(bridgePID, bridgeID.start) {
		t.Fatal("matching peerStart failed guardWaitPeerIsEntry")
	}
	if guardWaitPeerIsEntry(bridgePID, "1:1") {
		t.Fatal("stale peerStart passed guardWaitPeerIsEntry")
	}
	waitLooks := 0
	lookAtBridgeProcess = func(pid int) (int, string, error) {
		parent, start, err := real(pid)
		if pid == bridgePID {
			waitLooks++
			if waitLooks >= 2 {
				start = "999999999:0"
			}
		}
		return parent, start, err
	}
	if guardWaitPeerIsEntry(bridgePID, bridgeID.start) {
		t.Fatal("peerStart changing across guardEntryArgv passed guardWaitPeerIsEntry")
	}
	lookAtBridgeProcess = real
	guardWaitEntryArgv = realWaitEntry

	// Fail closed when executable or argv changes between the two image checks
	// (simulating an in-place exec with the same PID and start time).
	exeCalls := 0
	bridgeExecutableMatches = func(pid int, path string) bool {
		exeCalls++
		if exeCalls >= 2 {
			return false
		}
		return realExe(pid, path)
	}
	if s.guardBridgeMatchesPeer(bridgePID, bridgeID.start) {
		t.Fatal("bridge whose executable changed between image checks was accepted")
	}
	bridgeExecutableMatches = realExe

	argCalls := 0
	bridgeProcArgs = func(pid int) []string {
		argCalls++
		if argCalls >= 2 {
			return []string{bash, "other"}
		}
		return realArgs(pid)
	}
	if s.guardBridgeMatchesPeer(bridgePID, bridgeID.start) {
		t.Fatal("bridge whose argv changed between image checks was accepted")
	}
	bridgeProcArgs = realArgs

	// Fail closed if the child's parent changes during verification.
	childLooks := 0
	lookAtBridgeProcess = func(pid int) (int, string, error) {
		parent, start, err := real(pid)
		if pid == childPID {
			childLooks++
			if childLooks >= 2 {
				parent = 1
			}
		}
		return parent, start, err
	}
	if s.guardBridgeMatchesPeer(childPID, childID.start) {
		t.Fatal("child whose parent changed during verification was accepted")
	}

	// Fail closed if the bridge's start changes after executable/argv inspection
	// (3rd look, guarding against PID reuse during verification).
	bridgeLooks := 0
	lookAtBridgeProcess = func(pid int) (int, string, error) {
		parent, start, err := real(pid)
		if pid == bridgePID {
			bridgeLooks++
			if bridgeLooks >= 3 {
				start = "999999999:0"
			}
		}
		return parent, start, err
	}
	if s.guardBridgeMatchesPeer(bridgePID, bridgeID.start) {
		t.Fatal("bridge whose start changed on final re-check was accepted")
	}

	// Fail closed on wrong kind, wrong binary, or unregistered process.
	lookAtBridgeProcess = real
	sWrongKind := &Server{
		executable:   bash,
		guardBridges: map[int]guardBridgeProcess{bridgePID: {Kind: "slack", Start: bridgeID.start, Binary: bash}},
	}
	if sWrongKind.guardBridgeMatchesPeer(bridgePID, bridgeID.start) {
		t.Fatal("bridge with mismatched kind was accepted")
	}
	sWrongBin := &Server{
		executable:   bash,
		guardBridges: map[int]guardBridgeProcess{bridgePID: {Kind: "android", Start: bridgeID.start, Binary: "/nonexistent/ikesu"}},
	}
	if sWrongBin.guardBridgeMatchesPeer(bridgePID, bridgeID.start) {
		t.Fatal("bridge with mismatched binary was accepted")
	}
	if s.guardBridgeMatches(os.Getpid()) {
		t.Fatal("unregistered parent process was accepted as bridge")
	}
}

// TestGuardBridgeAnswerWhileOldServerEnds exercises real OS reparenting when a
// retiring parent or grandparent exits while a registered bridge keeps sending
// approvals.
func TestGuardBridgeAnswerWhileOldServerEnds(t *testing.T) {
	bash, err := exec.LookPath("bash")
	if err != nil {
		t.Skip("bash is needed")
	}
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "bridge"), []byte("echo $$\nsleep 60\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name         string
		script       string
		directParent bool
	}{
		{
			name:   "grandparent exits",
			script: bash + ` -c '` + bash + ` bridge android run & sleep 60' & read line; exit 0`,
		},
		{
			name:         "direct parent exits",
			script:       bash + ` bridge android run & read line; exit 0`,
			directParent: true,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			for attempt := range 5 {
				retiring := exec.Command(bash, "-c", tc.script)
				retiring.Dir = dir
				retiring.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
				in, err := retiring.StdinPipe()
				if err != nil {
					t.Fatal(err)
				}
				out, err := retiring.StdoutPipe()
				if err != nil {
					t.Fatal(err)
				}
				if err := retiring.Start(); err != nil {
					t.Fatal(err)
				}
				retiringPID := retiring.Process.Pid
				cleanup := func() { _ = syscall.Kill(-retiringPID, syscall.SIGKILL) }
				t.Cleanup(cleanup)
				bridgeLine, err := bufio.NewReader(out).ReadString('\n')
				if err != nil {
					cleanup()
					t.Fatal(err)
				}
				bridgePID, err := strconv.Atoi(strings.TrimSpace(bridgeLine))
				if err != nil {
					cleanup()
					t.Fatal(err)
				}
				bridgeID := identityOf(t, bridgePID)
				s := &Server{
					executable: bash,
					guardBridges: map[int]guardBridgeProcess{
						bridgePID: {Kind: "android", Start: bridgeID.start, Binary: bash},
					},
				}
				if err := s.guardAnswerHumanPeer(bridgePID, bridgeID.start, false, true); err != nil {
					cleanup()
					t.Fatalf("attempt %d: before retiring exit: %v", attempt, err)
				}
				if err := in.Close(); err != nil {
					cleanup()
					t.Fatal(err)
				}
				done := make(chan struct{})
				go func() {
					_ = retiring.Wait()
					close(done)
				}()
				var deniedErr *api.Error
				for {
					if err := s.guardAnswerHumanPeer(bridgePID, bridgeID.start, false, true); err != nil {
						deniedErr = err
						break
					}
					select {
					case <-done:
						goto afterExit
					default:
					}
				}
			afterExit:
				<-done
				if tc.directParent {
					if parent, _, err := lookAtBridgeProcess(bridgePID); err != nil || parent == retiringPID {
						cleanup()
						t.Fatalf("attempt %d: bridge did not reparent off exited parent %d (parent=%d err=%v)", attempt, retiringPID, parent, err)
					}
				}
				if deniedErr == nil {
					deniedErr = s.guardAnswerHumanPeer(bridgePID, bridgeID.start, false, true)
				}
				cleanup()
				if deniedErr != nil {
					t.Fatalf("attempt %d: registered bridge approval was denied while retiring server ended: %v", attempt, deniedErr)
				}
			}
		})
	}
}
