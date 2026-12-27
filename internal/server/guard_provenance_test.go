package server

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/guard"
	"github.com/kazuph/ikesu/internal/platform"
	"github.com/kazuph/ikesu/internal/teststate"
	"golang.org/x/sys/unix"
)

// guardPaneFixture は、guard が enforce で効いた AI のペイン（p1）を持つサーバー。ペインのシェルは
// 子（child）と、`( cmd & )` で離れた孤児（orphan。親は launchd、セッションはペインのまま）を作る。
type guardPaneFixture struct {
	s             *Server
	root          string
	child, orphan int
}

func newGuardPaneFixture(t *testing.T) guardPaneFixture {
	t.Helper()
	teststate.Lock(t)
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(root, "config.toml")
	teststate.Setenv(t, config.EnvVar, path)
	teststate.Setenv(t, "SHELL", "/bin/sh")
	if err := os.WriteFile(path, []byte("onboarding = false\n[guard]\nmode = \"enforce\"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	s := newTestServer(t, "guard-provenance")
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	s.cfg = cfg
	s.configPath = path
	s.app.SetGuardRoot(root)
	s.app.SetSidebarConfig(cfg, true)
	s.initDecisionHub()
	marker := filepath.Join(root, "orphan.pid")
	socket := filepath.Join(root, "guard.sock")
	script := `( exec /bin/sleep 61 ) & echo $! > "$1.child"; ( /bin/sleep 62 & echo $! > "$1" ) ; exec /bin/sleep 60`
	pane, err := s.sup.SpawnWith(1, root, 80, 24, []string{"IKESU_SOCKET_PATH=" + socket}, []string{"/bin/sh", "-c", script, "sh", marker})
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() { s.app.Run(); close(done) }()
	t.Cleanup(func() {
		s.app.Stop()
		<-done
		s.sup.KillAll()
		<-pane.Exited()
	})
	if resp := s.dispatch(&api.Request{Method: api.MethodPaneReportAgent, Params: api.MarshalParams(api.PaneReportAgentParams{PaneID: "p1", Agent: "codex", State: "working", Source: "test"})}); resp.Err != nil {
		t.Fatal(resp.Err)
	}
	readPID := func(path string) int {
		t.Helper()
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			if b, err := os.ReadFile(path); err == nil {
				if pid, err := strconv.Atoi(strings.TrimSpace(string(b))); err == nil && pid > 1 {
					return pid
				}
			}
			time.Sleep(10 * time.Millisecond)
		}
		t.Fatalf("no pid in %s", path)
		return 0
	}
	f := guardPaneFixture{s: s, root: root, child: readPID(marker + ".child"), orphan: readPID(marker)}
	t.Cleanup(func() { _ = exec.Command("/bin/kill", strconv.Itoa(f.orphan), strconv.Itoa(f.child)).Run() })
	deadline := time.Now().Add(5 * time.Second)
	for {
		m, active, err := guard.PaneMarker(pane.GuardMarkerPath(), "p1")
		if err == nil && active && m.Agent == "codex" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("guard marker did not become active: %+v %v %v", m, active, err)
		}
		time.Sleep(10 * time.Millisecond)
	}
	// 孤児は親が launchd（pid 1）で、セッションはペインのシェルのまま。
	for time.Now().Before(deadline) {
		if parent, _, err := guard.ApprovalProcess(f.orphan); err == nil && parent == 1 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if parent, _, err := guard.ApprovalProcess(f.orphan); err != nil || parent != 1 {
		t.Fatalf("orphan parent = %d (%v)", parent, err)
	}
	if sid, _, ok := platform.ProcSession(f.orphan); !ok || sid != pane.ShellPID() {
		t.Fatalf("orphan session = %d, pane shell = %d", sid, pane.ShellPID())
	}
	return f
}

func (f guardPaneFixture) do(fn func()) {
	done := make(chan struct{})
	f.s.app.Do(func() { fn(); close(done) })
	<-done
}

// BUG-1（2026-12-14）: guard の効いたペインから頼んだ ikesu run の job は、ペインで打ったのと同じ判定を
// 受ける。ペインの子からでも、`( cmd & )` で離れた孤児からでも、git push -f は始めない。
func TestGuardJobFromPaneIsJudged(t *testing.T) {
	var asked processIdentity
	f := newGuardPaneFixture(t)
	for name, peer := range map[string]int{"child": f.child, "orphan": f.orphan} {
		var resp api.Response
		f.do(func() {
			resp = f.s.runStart("run", api.RunStartParams{Completion: "none", Cwd: f.root, Argv: []string{"git", "push", "-f", "origin", "main"}}, identityOf(t, peer))
		})
		if resp.Err == nil || resp.Err.Code != "guard_denied" {
			t.Fatalf("%s: job bypassed the guard: %+v", name, resp)
		}
		f.do(func() {
			resp = f.s.runStart("run", api.RunStartParams{Completion: "none", Cwd: f.root, Argv: []string{"/bin/sh", "-c", "git push --force origin main"}}, identityOf(t, peer))
		})
		if resp.Err == nil || resp.Err.Code != "guard_denied" {
			t.Fatalf("%s: nested job bypassed the guard: %+v", name, resp)
		}
	}
	// 通る job の子には、ペインのシムの環境を渡す。
	var env []string
	var apiErr *api.Error
	asked = identityOf(t, f.orphan)
	f.do(func() { env, apiErr = f.s.guardJob(asked, f.root, []string{"/bin/echo", "ok"}) })
	if apiErr != nil {
		t.Fatal(apiErr)
	}
	m := guard.EnvMap(env)
	if m["IKESU_PANE_ID"] != "p1" || m["IKESU_GUARD_MARKER"] == "" || m["IKESU_GUARD_BIN"] == "" ||
		!strings.HasPrefix(m["PATH"], m["IKESU_GUARD_BIN"]+string(os.PathListSeparator)) || m["IKESU_GUARD_ENFORCING"] != "1" {
		t.Fatalf("job env lacks the pane's guard: %v", m)
	}
	// ペインと関係ないプロセス（この試験）からの job は、従来どおり（環境も変えない）。
	f.do(func() {
		env, apiErr = f.s.guardJob(identityOf(t, os.Getpid()), f.root, []string{"git", "push", "-f", "origin", "main"})
	})
	if apiErr != nil || env != nil {
		t.Fatalf("outside job changed: %v %v", env, apiErr)
	}
}

// job の中から頼んだ job（ikesu run -- sh -c 'ikesu run -- …'）も、外のペインの guard を受ける。
func TestGuardJobInsideJobIsJudged(t *testing.T) {
	f := newGuardPaneFixture(t)
	runner := exec.Command("/bin/sleep", "30")
	runner.SysProcAttr = detachedAttr()
	if err := runner.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = runner.Process.Kill(); _ = runner.Wait() })
	store, err := f.s.db()
	if err != nil {
		t.Fatal(err)
	}
	if err := store.InsertPaneCommand("j9001", "", "sh", f.root, "", "", "none", filepath.Join(f.root, "j.log"), ""); err != nil {
		t.Fatal(err)
	}
	if err := store.MarkCommandRunning("j9001", int64(runner.Process.Pid)); err != nil {
		t.Fatal(err)
	}
	var env []string
	var apiErr *api.Error
	// 頼んだペインが分からない job の中からは、サーバーの設定で判定する。
	f.do(func() {
		env, apiErr = f.s.guardJob(identityOf(t, runner.Process.Pid), f.root, []string{"git", "push", "-f", "origin", "main"})
	})
	if apiErr == nil || apiErr.Code != "guard_denied" {
		t.Fatalf("job inside a job bypassed the guard: %v %v", env, apiErr)
	}
	// ペインから頼まれた job の中からは、そのペインの guard とシムを受ける。
	f.s.recordGuardJob(runner.Process.Pid, 1)
	f.do(func() {
		env, apiErr = f.s.guardJob(identityOf(t, runner.Process.Pid), f.root, []string{"/bin/echo", "ok"})
	})
	if apiErr != nil || guard.EnvMap(env)["IKESU_PANE_ID"] != "p1" {
		t.Fatalf("job inside a pane job lost the pane guard: %v %v", env, apiErr)
	}
}

func detachedAttr() *syscall.SysProcAttr { return &syscall.SysProcAttr{Setsid: true} }

// startDoubleForkJob は、job の中で `( cmd & )` のように孫を離し、job の runner が終わるのを待つ。
// 孫は親が launchd（pid 1）になり、job の runner の pid は鎖に現れない。ownGroup なら孫は
// `set -m` で自分のプロセスグループへ移り、job の行も終わる（runner の終了を見届けて行を閉じる）。どちらでも、孫のセッションだけは
// job のもの（監視役が setsid したセッション）のまま残る。
func (f guardPaneFixture) startDoubleForkJob(t *testing.T, peer int, name string, ownGroup bool) int {
	t.Helper()
	pidFile := filepath.Join(f.root, name+".pid")
	var resp api.Response
	f.do(func() {
		script := `/bin/sleep 60 </dev/null >/dev/null 2>&1 & echo $! > "$0"`
		if ownGroup {
			script = "set -m; " + script
		}
		resp = f.s.runStart("run", api.RunStartParams{Completion: "none", Cwd: f.root, Argv: []string{"/bin/sh", "-c", script, pidFile}}, identityOf(t, peer))
	})
	if resp.Err != nil {
		t.Fatalf("start job: %+v", resp.Err)
	}
	var started api.RunStartedResult
	if err := json.Unmarshal(resp.Result, &started); err != nil {
		t.Fatal(err)
	}
	job := started.Job
	store, err := f.s.db()
	if err != nil {
		t.Fatal(err)
	}
	var grandchild int
	deadline := time.Now().Add(10 * time.Second)
	for {
		if b, err := os.ReadFile(pidFile); err == nil {
			if pid, err := strconv.Atoi(strings.TrimSpace(string(b))); err == nil && pid > 1 {
				grandchild = pid
			}
		}
		row, err := store.CommandRow(job)
		if err != nil {
			t.Fatal(err)
		}
		parent, _, perr := guard.ApprovalProcess(grandchild)
		if grandchild > 1 && perr == nil && parent == 1 && row != nil && row.RunnerPID != nil {
			runner := int(*row.RunnerPID)
			if !ownGroup {
				break
			}
			pgid, err := unix.Getpgid(grandchild)
			if err == nil && pgid != runner && syscall.Kill(runner, 0) == syscall.ESRCH {
				if _, err := store.MarkCommandFinished(job, new(int64)); err != nil {
					t.Fatal(err)
				}
				break
			}
		}
		if time.Now().After(deadline) {
			t.Fatalf("job %s did not end with a detached grandchild: row=%+v grandchild=%d parent=%d", job, row, grandchild, parent)
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Cleanup(func() { _ = syscall.Kill(grandchild, syscall.SIGKILL) })
	return grandchild
}

// 2026-12-14 レビュー（重大）: job から二重 fork で離れた孫は、親が launchd になり、job の行が終わると
// runner の pid も消える。job の監視役のセッションに残っている限り、孫は job の中のプロセスとして
// 扱う（ikesu run はサーバーの設定で判定し、判断待ちの回答の窓口にもならない）。
func TestGuardJobDoubleForkedGrandchildStaysInJob(t *testing.T) {
	var asked processIdentity
	f := newGuardPaneFixture(t)
	var env []string
	var apiErr *api.Error
	var grandchildren []int
	for _, ownGroup := range []bool{false, true} {
		grandchild := f.startDoubleForkJob(t, os.Getpid(), fmt.Sprint("outside-", ownGroup), ownGroup)
		grandchildren = append(grandchildren, grandchild)
		prov, err := f.s.guardProvenance(grandchild)
		if err != nil {
			t.Fatal(err)
		}
		if !prov.inJob {
			t.Fatalf("double-forked grandchild escaped the job (own group %v): %+v", ownGroup, prov)
		}
		asked = identityOf(t, grandchild)
		f.do(func() { env, apiErr = f.s.guardJob(asked, f.root, []string{"npm", "publish"}) })
		if apiErr == nil || apiErr.Code != "guard_denied" {
			t.Fatalf("grandchild started npm publish unjudged (own group %v): %v %v", ownGroup, env, apiErr)
		}
		for _, approval := range []bool{false, true} {
			if err := f.s.guardAnswerHuman(grandchild, false, approval); err == nil {
				t.Fatalf("grandchild answered a guard decision (own group %v, approval=%v)", ownGroup, approval)
			}
		}
	}
	// guard の効いたペインから頼んだ job の孫は、job が終わった後もそのペインの guard とシムを受ける。
	fromPane := f.startDoubleForkJob(t, f.child, "pane", true)
	f.do(func() {
		env, apiErr = f.s.guardJob(identityOf(t, fromPane), f.root, []string{"git", "push", "-f", "origin", "main"})
	})
	if apiErr == nil || apiErr.Code != "guard_denied" {
		t.Fatalf("pane job grandchild bypassed the guard: %v %v", env, apiErr)
	}
	asked = identityOf(t, fromPane)
	f.do(func() { env, apiErr = f.s.guardJob(asked, f.root, []string{"/bin/echo", "ok"}) })
	if apiErr != nil || guard.EnvMap(env)["IKESU_PANE_ID"] != "p1" {
		t.Fatalf("pane job grandchild lost the pane guard: %v %v", env, apiErr)
	}
	// 孫が消えてセッションが空になれば、覚えた job のセッションも消える。
	for _, pid := range append(grandchildren, fromPane) {
		_ = syscall.Kill(pid, syscall.SIGKILL)
	}
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, err := f.s.guardProvenance(os.Getpid()); err != nil {
			t.Fatal(err)
		}
		f.s.guardJobMu.Lock()
		n := len(f.s.guardJobSessions)
		f.s.guardJobMu.Unlock()
		if n == 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("empty job sessions were kept: %d", n)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// `script` のように新しいセッション（と端末）を作って子を走らせても、その親が job のセッションに
// いる間は、子も job の中のプロセスとして扱う（2026-12-14 レビュー、重大）。
func TestGuardJobNewSessionUnderDetachedJobProcess(t *testing.T) {
	f := newGuardPaneFixture(t)
	pidFile := filepath.Join(f.root, "setsid.pid")
	script := `( /usr/bin/perl -MPOSIX -e 'POSIX::setsid() or die; open(F, ">", $ARGV[0]) or die; print F $$; close F; exec "/bin/sleep", "60"' "$0"; : ) </dev/null >/dev/null 2>&1 &`
	var resp api.Response
	f.do(func() {
		resp = f.s.runStart("run", api.RunStartParams{Completion: "none", Cwd: f.root, Argv: []string{"/bin/sh", "-c", script, pidFile}}, identityOf(t, os.Getpid()))
	})
	if resp.Err != nil {
		t.Fatal(resp.Err)
	}
	var child int
	deadline := time.Now().Add(10 * time.Second)
	for {
		if b, err := os.ReadFile(pidFile); err == nil {
			child, _ = strconv.Atoi(strings.TrimSpace(string(b)))
		}
		if child > 1 {
			parent, _, err := guard.ApprovalProcess(child)
			grand, _, gerr := guard.ApprovalProcess(parent)
			sid, _, ok := platform.ProcSession(child)
			if err == nil && gerr == nil && grand == 1 && ok && sid == child {
				break
			}
		}
		if time.Now().After(deadline) {
			t.Fatalf("no detached new-session child: %d", child)
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Cleanup(func() { _ = syscall.Kill(child, syscall.SIGKILL) })
	prov, err := f.s.guardProvenance(child)
	if err != nil {
		t.Fatal(err)
	}
	if !prov.inJob {
		t.Fatalf("new-session child of a job process escaped the job: %+v", prov)
	}
	if err := f.s.guardAnswerHuman(child, false, false); err == nil {
		t.Fatal("new-session child answered a guard decision")
	}
}

// 2026-12-14 レビュー（重大）: job を頼んだペインが閉じた・目印が消えたときも、サーバーの guard が
// 効いていれば、サーバーの設定で判定する（目印が無いことを「guard の無いペイン」と見なさない）。
func TestGuardJobFromClosedOrUnmarkedPaneIsJudged(t *testing.T) {
	var asked processIdentity
	f := newGuardPaneFixture(t)
	runner := exec.Command("/bin/sleep", "30")
	runner.SysProcAttr = detachedAttr()
	if err := runner.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = runner.Process.Kill(); _ = runner.Wait() })
	push := []string{"git", "push", "-f", "origin", "main"}
	var env []string
	var apiErr *api.Error
	// 頼んだペイン（p2）はもう無い。
	f.s.recordGuardJob(runner.Process.Pid, 2)
	asked = identityOf(t, runner.Process.Pid)
	f.do(func() { env, apiErr = f.s.guardJob(asked, f.root, push) })
	if apiErr == nil || apiErr.Code != "guard_denied" {
		t.Fatalf("job of a closed pane bypassed the guard: %v %v", env, apiErr)
	}
	// 頼んだペイン（p1）の目印が消えた。job の中からも、AI のいるペインの中からも、判定する。
	f.s.recordGuardJob(runner.Process.Pid, 1)
	var marker string
	f.do(func() { marker = f.s.sup.Get(1).GuardMarkerPath() })
	if err := os.Remove(marker); err != nil {
		t.Fatal(err)
	}
	for name, peer := range map[string]int{"job": runner.Process.Pid, "pane": f.child} {
		asked = identityOf(t, peer)
		f.do(func() { env, apiErr = f.s.guardJob(asked, f.root, push) })
		if apiErr == nil || apiErr.Code != "guard_denied" {
			t.Fatalf("%s: unmarked pane bypassed the guard: %v %v", name, env, apiErr)
		}
		asked = identityOf(t, peer)
		f.do(func() { env, apiErr = f.s.guardJob(asked, f.root, []string{"/bin/echo", "ok"}) })
		if apiErr != nil {
			t.Fatalf("%s: allowed job refused: %v", name, apiErr)
		}
	}
}

// 2026-12-14 レビュー（軽微）: guard が効いているのに頼んだプロセスを確かめられない（すぐ終わった・
// 読めない）ときは、argv が通っても job を始めない。シムなしで走らせない（fail closed）。
func TestGuardJobUnidentifiedRequesterIsRefused(t *testing.T) {
	f := newGuardPaneFixture(t)
	gone := exec.Command("/usr/bin/true")
	if err := gone.Run(); err != nil {
		t.Fatal(err)
	}
	for _, peer := range []int{0, gone.Process.Pid} {
		var env []string
		var apiErr *api.Error
		f.do(func() { env, apiErr = f.s.guardJob(processIdentity{pid: peer}, f.root, []string{"/bin/echo", "ok"}) })
		if apiErr == nil || apiErr.Code != "guard_denied" {
			t.Fatalf("peer %d: unidentified requester started a job without the shim: %v %v", peer, env, apiErr)
		}
	}
}

// 覚えた job のセッションの番号が、別のプロセス（人の端末・ペインのシェル）のセッションに使い
// 回されたら、そのセッションを job と見なさない（先頭の開始時刻が違う）。同じ先頭なら job のまま。
func TestGuardJobSessionForgetsReusedLeader(t *testing.T) {
	f := newGuardPaneFixture(t)
	leader := exec.Command("/bin/sleep", "30")
	leader.SysProcAttr = detachedAttr()
	if err := leader.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = leader.Process.Kill(); _ = leader.Wait() })
	pid := leader.Process.Pid
	identity, err := jobProcessIdentity(pid)
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		identity string
		inJob    bool
	}{{identity, true}, {"1:1", false}} {
		f.s.guardJobMu.Lock()
		f.s.guardJobSessions = map[int]guardJobSession{pid: {runner: 0, identity: tc.identity}}
		f.s.guardJobsRecovered = true
		f.s.guardJobMu.Unlock()
		prov, err := f.s.guardProvenance(pid)
		if err != nil {
			t.Fatal(err)
		}
		if prov.inJob != tc.inJob {
			t.Fatalf("identity %q: inJob = %v, want %v", tc.identity, prov.inJob, tc.inJob)
		}
	}
}

// The process that asked may end, and its pid may belong to one outside every
// pane, before the server looks where the request came from.
func TestGuardJobIsNotJudgedByALaterProcess(t *testing.T) {
	f := newGuardPaneFixture(t)
	outside := exec.Command("sleep", "60")
	if err := outside.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = outside.Process.Kill(); _ = outside.Wait() })
	now := identityOf(t, outside.Process.Pid)
	for _, argv := range [][]string{{"git", "push", "-f", "origin", "main"}, {"/bin/echo", "ok"}} {
		for _, start := range []string{"", "1:1"} {
			var resp api.Response
			f.do(func() {
				resp = f.s.runStart("run", api.RunStartParams{Completion: "none", Cwd: f.root, Argv: argv}, processIdentity{pid: now.pid, start: start})
			})
			if resp.Err == nil || resp.Err.Code != "guard_denied" {
				t.Fatalf("%v from a process that has ended (%q): %+v", argv, start, resp)
			}
		}
	}
	var err *api.Error
	f.do(func() { _, err = f.s.guardJob(now, f.root, []string{"/bin/echo", "ok"}) })
	if err != nil {
		t.Fatalf("the process itself was refused: %+v", err)
	}
}
