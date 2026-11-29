package e2e

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/dispatch"
	"github.com/kazuph/ikesu/internal/machine"
)

// Build stable version strings and an importer with a genuinely incompatible
// protocol. Initial Go builds can exceed five seconds on a cold cache.
func TestBrewUpgradeAndMenu(t *testing.T) {
	t.Parallel()
	latest := strings.TrimPrefix(strings.TrimSpace(upgradeCommand(t, nil, binPath, "--version")), "ikesu ")
	segments := strings.Split(latest, ".")
	oldVersion := segments[0] + "." + segments[1] + ".0"
	if oldVersion == latest {
		oldVersion = segments[0] + "." + segments[1] + ".1"
	}
	old := buildUpgradeFixture(t, "cmd/ikesu/main.go", fmt.Sprintf("const version = %q", latest), fmt.Sprintf("const version = %q", oldVersion))
	incompatible := buildUpgradeFixture(t, "internal/api/api.go", "const Protocol = 1", "const Protocol = 2")
	for _, name := range []string{"handoff", "tap-failure", "version-mismatch", "incompatible", "lock", "first-install", "ordered-machines", "structured-results", "menu"} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newBrewUpgradeFixture(t, old, oldVersion, latest)
			switch name {
			case "handoff":
				for _, path := range []string{f.entry, f.retained(oldVersion)} {
					if err := os.Remove(path); err != nil {
						t.Fatal(err)
					}
				}
				copyUpgradeFixture(t, old, f.entry, 0755)
				start := f.start("one", old)
				another := f.start("two", old)
				out := f.upgrade("--session", "one", "--session", "two", "--session", "stopped")
				if !strings.Contains(out, "stopped: not running") || !strings.Contains(out, "brew version: "+latest) {
					t.Fatal(out)
				}
				f.checkEntry(latest)
				f.checkHandoff("one", start)
				f.checkHandoff("two", another)
				f.checkBrewCall("upgrade ikesu")
				if version := strings.TrimSpace(upgradeCommand(t, f.env, f.retained(oldVersion), "--version")); version != "ikesu "+oldVersion {
					t.Fatal("rollback executable has wrong version", version)
				}
				after := f.ping("one")
				out = f.upgrade("--session", "one", "--session", "two")
				if !strings.Contains(out, "Already up to date") || f.ping("one") != after {
					t.Fatal("latest server was handed off", out)
				}
			case "tap-failure", "version-mismatch", "incompatible", "lock":
				before := f.start("default", old)
				var reason string
				switch name {
				case "tap-failure":
					f.git(f.tap, "remote", "set-url", "origin", filepath.Join(f.root, "missing"))
					reason = "cannot refresh kazuph/tap"
				case "version-mismatch":
					f.env = append(f.env, "UPGRADE_TAP_OVERRIDE=999.999.999")
					reason = "differs from installed executable"
				case "incompatible":
					copyUpgradeFixture(t, incompatible, f.cellar, 0755)
					reason = "live-handoff failed"
				case "lock":
					lockPath := filepath.Join(f.root, ".local/lib/ikesu/upgrade.lock")
					lock, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR, 0600)
					if err != nil {
						t.Fatal(err)
					}
					defer lock.Close()
					if err := unix.Flock(int(lock.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
						t.Fatal(err)
					}
					reason = "another upgrade is running"
				}
				out, err := f.call(f.entry, "upgrade", "--brew", f.brew)
				if err == nil || !strings.Contains(out, reason) {
					t.Fatalf("wanted %q: %v\n%s", reason, err, out)
				}
				f.checkEntry(oldVersion)
				if got := f.ping("default"); got != before {
					t.Fatalf("failed upgrade changed server: before=%+v after=%+v", before, got)
				}
				if name == "lock" {
					f.checkNoBrew()
				}
			case "first-install":
				if err := os.Remove(f.entry); err != nil {
					t.Fatal(err)
				}
				f.env = append(f.env, "UPGRADE_FIRST_INSTALL=1")
				f.upgrade()
				f.checkEntry(latest)
				f.checkBrewCall("install kazuph/tap/ikesu")
				if _, err := os.Lstat(api.APISocketPath(filepath.Join(f.state, "default"))); !os.IsNotExist(err) {
					t.Fatal("first install started a server", err)
				}
			case "ordered-machines":
				f.checkRemoteCases()
			case "structured-results":
				f.checkStructuredResults()
			case "menu":
				f.checkMenu()
			}
		})
	}
}

func buildUpgradeFixture(t *testing.T, relative, before, after string) string {
	t.Helper()
	dir := t.TempDir()
	source := filepath.Join(repoRoot(), relative)
	data, err := os.ReadFile(source)
	if err != nil || strings.Count(string(data), before) != 1 {
		t.Fatalf("source %s: %v", source, err)
	}
	replacement := filepath.Join(dir, filepath.Base(source))
	writeUpgradeFixture(t, replacement, strings.Replace(string(data), before, after, 1), 0600)
	overlay, err := json.Marshal(map[string]any{"Replace": map[string]string{source: replacement}})
	if err != nil {
		t.Fatal(err)
	}
	overlayPath := filepath.Join(dir, "overlay.json")
	writeUpgradeFixture(t, overlayPath, string(overlay), 0600)
	binary := filepath.Join(dir, "fixture", "ikesu")
	cmd := exec.Command("go", "build", "-overlay", overlayPath, "-o", binary, "./cmd/ikesu")
	cmd.Dir = repoRoot()
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("build %s: %v\n%s", relative, err, output)
	}
	return binary
}

type brewUpgradeFixture struct {
	t                                                                 *testing.T
	root, state, entry, cellar, tap, origin, brew, latest, oldVersion string
	env                                                               []string
}

func newBrewUpgradeFixture(t *testing.T, old, oldVersion, latest string) *brewUpgradeFixture {
	t.Helper()
	root, err := os.MkdirTemp("/tmp", "ik-menu-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(root) })
	path := filepath.Join(root, "bin")
	f := &brewUpgradeFixture{t: t, root: root, state: filepath.Join(root, "state"), entry: filepath.Join(root, ".local/bin/ikesu"), cellar: filepath.Join(root, "cellar/bin/ikesu"), tap: filepath.Join(root, "tap"), origin: filepath.Join(root, "origin"), brew: filepath.Join(path, "brew"), latest: latest, oldVersion: oldVersion}
	config := filepath.Join(root, "isolated.toml")
	writeUpgradeFixture(t, config, "onboarding=false\n[experimental]\nallow_nested=true\n[session]\nresume_agents_on_restore=false\n", 0600)
	f.env = append(migrationEnv(root), "IKESU_STATE_DIR="+f.state, "IKESU_CONFIG="+config, "PATH="+path+":"+os.Getenv("PATH"), "GIT_AUTHOR_NAME=Test", "GIT_COMMITTER_NAME=Test", "GIT_AUTHOR_EMAIL=test@localhost", "GIT_COMMITTER_EMAIL=test@localhost")
	f.git(root, "init", "-q", "-b", "main", f.origin)
	writeUpgradeFixture(t, filepath.Join(f.origin, "stable-version"), oldVersion+"\n", 0600)
	f.git(f.origin, "add", "stable-version")
	f.git(f.origin, "commit", "-qm", "stale formula")
	f.git(root, "clone", "-q", f.origin, f.tap)
	writeUpgradeFixture(t, filepath.Join(f.origin, "stable-version"), latest+"\n", 0600)
	f.git(f.origin, "commit", "-qam", "new formula")
	copyUpgradeFixture(t, old, f.retained(oldVersion), 0555)
	if err := os.MkdirAll(filepath.Dir(f.entry), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(f.retained(oldVersion), f.entry); err != nil {
		t.Fatal(err)
	}
	copyUpgradeFixture(t, binPath, f.cellar, 0755)
	writeUpgradeFixture(t, f.brew, `#!/bin/sh
set -eu
[ "$HOMEBREW_NO_INSTALL_CLEANUP" = 1 ]
[ "$HOMEBREW_NO_AUTO_UPDATE" = 1 ]
printf '%s\n' "$*" >> "$HOME/brew-calls"
case "$*" in
'tap kazuph/tap') ;;
'--repository kazuph/tap') printf '%s/tap\n' "$HOME";;
'info --json=v2 kazuph/tap/ikesu')
  version=${UPGRADE_TAP_OVERRIDE:-$(cat "$HOME/tap/stable-version")}
  printf '{"formulae":[{"versions":{"stable":"%s"}}]}\n' "$version";;
'list --versions ikesu')
  [ "${UPGRADE_FIRST_INSTALL:-0}" != 1 ] || exit 1
  printf 'ikesu installed\n';;
'upgrade ikesu'|'install kazuph/tap/ikesu') ;;
'--prefix ikesu') printf '%s/cellar\n' "$HOME";;
*) exit 2;;
esac
`, 0755)
	return f
}

func writeUpgradeFixture(t *testing.T, path, data string, mode os.FileMode) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(data), mode); err != nil {
		t.Fatal(err)
	}
}

func copyUpgradeFixture(t *testing.T, source, path string, mode os.FileMode) {
	t.Helper()
	data, err := os.ReadFile(source)
	if err != nil {
		t.Fatal(err)
	}
	writeUpgradeFixture(t, path, string(data), mode)
}

func upgradeCommand(t *testing.T, env []string, bin string, args ...string) string {
	t.Helper()
	cmd := exec.Command(bin, args...)
	cmd.Env = env
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("%s %v: %v\n%s", bin, args, err, out)
	}
	return string(out)
}

func (f *brewUpgradeFixture) git(dir string, args ...string) {
	f.t.Helper()
	upgradeCommand(f.t, f.env, "git", append([]string{"-C", dir}, args...)...)
}

func (f *brewUpgradeFixture) retained(version string) string {
	return filepath.Join(f.root, ".local/lib/ikesu/releases", version, "ikesu")
}

func (f *brewUpgradeFixture) call(binary string, args ...string) (string, error) {
	cmd := exec.Command(binary, args...)
	cmd.Env = f.env
	out, err := cmd.CombinedOutput()
	return string(out), err
}

func (f *brewUpgradeFixture) upgrade(args ...string) string {
	f.t.Helper()
	return upgradeCommand(f.t, f.env, binPath, append([]string{"upgrade", "--brew", f.brew}, args...)...)
}

type upgradePingIdentity struct{ Version, Generation, Executable string }

func (f *brewUpgradeFixture) start(name, binary string) upgradePingIdentity {
	f.t.Helper()
	cmd := exec.Command(binary, "--session", name, "server")
	cmd.Env = f.env
	cmd.Dir = f.root
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		f.t.Fatal(err)
	}
	s := &session{t: f.t, stateDir: f.state, name: name}
	f.t.Cleanup(func() { s.stopServer(); _ = cmd.Wait() })
	waitUpgradeCondition(f.t, func() bool {
		_, err := f.call(binPath, "--session", name, "server", "ping")
		return err == nil
	})
	return f.ping(name)
}

func waitUpgradeCondition(t *testing.T, check func() bool) {
	t.Helper()
	timer := time.NewTimer(12 * time.Second)
	defer timer.Stop()
	tick := time.NewTicker(20 * time.Millisecond)
	defer tick.Stop()
	for !check() {
		select {
		case <-tick.C:
		case <-timer.C:
			t.Fatal("isolated upgrade condition timed out")
		}
	}
}

func (f *brewUpgradeFixture) ping(name string) upgradePingIdentity {
	f.t.Helper()
	raw := upgradeCommand(f.t, f.env, binPath, "--session", name, "server", "ping")
	var message struct{ Result upgradePingIdentity }
	if err := json.Unmarshal([]byte(raw), &message); err != nil || message.Result.Version == "" {
		f.t.Fatal(raw, err)
	}
	return message.Result
}

func (f *brewUpgradeFixture) checkEntry(version string) {
	f.t.Helper()
	path, err := os.Readlink(f.entry)
	if err != nil || path != f.retained(version) {
		f.t.Fatalf("entry points to %q, want %s: %v", path, f.retained(version), err)
	}
	actual := strings.TrimSpace(upgradeCommand(f.t, f.env, f.entry, "--version"))
	if actual != "ikesu "+version {
		f.t.Fatal(actual)
	}
}

func (f *brewUpgradeFixture) checkHandoff(name string, before upgradePingIdentity) {
	f.t.Helper()
	after := f.ping(name)
	path, err := filepath.EvalSymlinks(f.retained(f.latest))
	if err != nil || after.Version != f.latest || after.Generation == before.Generation || after.Executable != path {
		f.t.Fatalf("handoff %s before=%+v after=%+v installed=%q: %v", name, before, after, path, err)
	}
}

func (f *brewUpgradeFixture) checkBrewCall(call string) {
	f.t.Helper()
	data, err := os.ReadFile(filepath.Join(f.root, "brew-calls"))
	if err != nil || !strings.Contains(string(data), call+"\n") {
		f.t.Fatalf("missing %q in brew calls: %v %s", call, err, data)
	}
}

func (f *brewUpgradeFixture) checkNoBrew() {
	f.t.Helper()
	if _, err := os.Stat(filepath.Join(f.root, "brew-calls")); !os.IsNotExist(err) {
		f.t.Fatal("Homebrew was invoked", err)
	}
}

func (f *brewUpgradeFixture) watch(binary string) (*exec.Cmd, chan error) {
	f.t.Helper()
	cmd := exec.Command(binary, "decision", "watch")
	cmd.Env = f.env
	reader, writer, err := os.Pipe()
	if err != nil {
		f.t.Fatal(err)
	}
	cmd.Stdout = writer
	if err := cmd.Start(); err != nil {
		f.t.Fatal(err)
	}
	writer.Close()
	done := make(chan error, 1)
	exited := make(chan struct{})
	go func() { done <- cmd.Wait(); close(exited) }()
	f.t.Cleanup(func() { _ = cmd.Process.Kill(); <-exited })
	ready := make(chan string, 1)
	go func() {
		defer reader.Close()
		r := bufio.NewReader(reader)
		line, _ := r.ReadString('\n')
		ready <- line
		_, _ = io.Copy(io.Discard, r)
	}()
	select {
	case line := <-ready:
		if !strings.Contains(line, `"machine_up"`) {
			f.t.Fatal("decision watch not ready", line)
		}
	case <-time.After(5 * time.Second):
		f.t.Fatal("decision watch readiness timeout")
	}
	return cmd, done
}

func (f *brewUpgradeFixture) writeMachines(state, session string, profiles []machine.Profile) {
	f.t.Helper()
	data, err := json.Marshal(profiles)
	if err != nil {
		f.t.Fatal(err)
	}
	writeUpgradeFixture(f.t, filepath.Join(state, session, "machines.json"), string(data), 0600)
}

func (f *brewUpgradeFixture) fakeSSH() {
	f.t.Helper()
	writeUpgradeFixture(f.t, filepath.Join(f.root, "bin", "ssh"), `#!/bin/sh
set -eu
case "$*" in *__endpoint*) exit 255;; esac
while [ "$1" != "--" ]; do shift; done
shift
host=$1
shift
printf '%s %s\n' "$host" "$*" >> "$HOME/ssh-calls"
if [ "$host" = offline.test ]; then
  printf 'connection refused\n' >&2
  exit 255
fi
case "$*" in
*"--version"*) printf 'ikesu 7.0.0\n';;
*"upgrade"*"--help"*)
  if [ "$host" = legacy.test ]; then
    printf 'ikesu: stdin is not a terminal\n' >&2
    exit 1
  fi
  printf 'Usage: ikesu upgrade [--session <name>] [--json]\n';;
*"upgrade"*"--json"*)
  case "$host" in
  failing.test)
    printf '{"machines":[{"machine":{"id":"local"},"status":"failed","before":"7.0.0","after":"7.0.0","reason":"remote live-handoff failed"}]}\n'
    exit 1;;
  interrupted.test)
    printf 'connection lost after start\n' >&2
    exit 255;;
  override.test)
    case "$*" in *old-version/ikesu*) ;; *) exit 2;; esac;;
  esac
  : > "$HOME/$host-version"
  printf '{"machines":[{"machine":{"id":"local"},"status":"success","before":"7.0.0","after":"7.0.1","changed":true}]}\n';;
*) exit 2;;
esac
`, 0755)
}

func upgradeProfile(label, target string, enabled bool) machine.Profile {
	return machine.Profile{ID: label, Label: label, Target: target + ".test", Session: "work", Enabled: enabled}
}

func (f *brewUpgradeFixture) checkRemoteCases() {
	f.t.Helper()
	f.fakeSSH()
	last := upgradeProfile("later", "later", true)
	for _, tc := range []struct{ name, want string }{
		{"failing", "remote live-handoff failed"},
		{"legacy", "scripts/ikesu-upgrade.sh"},
	} {
		f.writeMachines(f.state, "default", []machine.Profile{upgradeProfile(tc.name, tc.name, true), last})
		out, err := f.call(binPath, "upgrade", "--all-machines", "--brew", f.brew)
		if err == nil || !strings.Contains(out, tc.want) || !strings.Contains(out, tc.name+": ") {
			f.t.Fatalf("remote %s: %v\n%s", tc.name, err, out)
		}
		data, _ := os.ReadFile(filepath.Join(f.root, "ssh-calls"))
		if strings.Contains(string(data), "later.test") {
			f.t.Fatal("later machine was contacted", string(data))
		}
		f.checkNoBrew()
		f.checkEntry(f.oldVersion)
	}
	// A successful earlier remote remains upgraded when a later remote fails.
	f.writeMachines(f.state, "default", []machine.Profile{upgradeProfile("earlier", "earlier", true), upgradeProfile("failing", "failing", true), last})
	if output, err := f.call(binPath, "upgrade", "--all-machines", "--brew", f.brew); err == nil || !strings.Contains(output, "earlier: 7.0.0 -> 7.0.1") {
		f.t.Fatalf("partial success: %v\n%s", err, output)
	}
	f.checkNoBrew()
	f.checkEntry(f.oldVersion)

	f.writeMachines(f.state, "default", []machine.Profile{upgradeProfile("offline", "offline", true), upgradeProfile("disabled", "disabled", false), last})
	out := f.upgrade("--all-machines")
	for _, want := range []string{"offline: unavailable -> unavailable; unreachable", "later: 7.0.0 -> 7.0.1", "Machines not updated: offline"} {
		if !strings.Contains(out, want) {
			f.t.Fatalf("missing %q: %s", want, out)
		}
	}
	if strings.Index(out, "Updating later...") > strings.Index(out, "tap latest: ") || strings.Contains(out, "disabled") {
		f.t.Fatal("update order or enabled selection", out)
	}
	f.checkEntry(f.latest)
}

func (f *brewUpgradeFixture) checkMenu() {
	t := f.t
	f.fakeSSH()
	path := filepath.Join(f.root, "bin") + ":" + os.Getenv("PATH")
	s := startVersionMode(t, map[string]string{"HOME": f.root, "PATH": path}, false, f.entry, "")
	s.waitFor("old client and menu", 10*time.Second, func(text string) bool {
		return strings.Contains(text, "ikesu v"+f.oldVersion) && strings.Contains(text, "[menu]")
	})
	f.state = s.stateDir
	f.env = append(f.env, "IKESU_STATE_DIR="+s.stateDir)
	before := f.ping(s.name)
	unavailable := upgradeProfile("Unavailable Mini", "offline", true)
	changed := upgradeProfile("Changed Host", "original", true)
	f.writeMachines(s.stateDir, s.name, []machine.Profile{unavailable, changed, upgradeProfile("Disabled Host", "disabled", false)})
	open := func() {
		t.Helper()
		x, y := s.find("[menu]")
		s.click(x, y)
		s.waitFor("update menu item", 5*time.Second, func(text string) bool { return strings.Contains(text, api.UpgradeJobLabel) })
		x, y = s.find(api.UpgradeJobLabel)
		s.click(x, y)
		s.waitFor("update confirmation", 5*time.Second, func(text string) bool {
			return strings.Contains(text, "Update & auto reload?") && strings.Contains(text, "Unavailable Mini (offline.test)") && strings.Contains(text, "Local")
		})
		if strings.Contains(s.text(), "Disabled Host (disabled.test)") {
			t.Fatal("disabled machine shown", s.text())
		}
	}
	open()
	s.send("\x1b")
	s.waitFor("cancelled update", 5*time.Second, func(text string) bool { return !strings.Contains(text, "Update & auto reload?") })
	f.checkNoBrew()
	open()
	changed.Target = "changed.test"
	f.writeMachines(s.stateDir, s.name, []machine.Profile{unavailable, changed, upgradeProfile("Added Host", "added", true)})
	s.send("\r")
	s.waitFor("updated client and skipped notification", 15*time.Second, func(text string) bool {
		return strings.Contains(text, "ikesu v"+f.latest) && strings.Contains(text, "Machines not updated: Unavailable Mini")
	})
	f.checkEntry(f.latest)
	f.checkHandoff(s.name, before)
	store, err := dispatch.OpenReadOnly(filepath.Join(s.stateDir, "sessions", s.name, "ikesu.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	jobs, err := store.CommandRows(0)
	if err != nil || len(jobs) != 1 {
		t.Fatalf("expected one menu job: %+v %v", jobs, err)
	}
	job := jobs[0]
	if job.Label != api.UpgradeJobLabel || !strings.Contains(job.Command, "--session "+s.name+" upgrade --all-machines --confirmed-machines") || job.Status != "exited" || job.ExitCode == nil || *job.ExitCode != 0 {
		t.Fatalf("wrong menu job: %+v", job)
	}
	report := readUpgradeFixtureResult(t, job.LogPath+api.UpgradeResultSuffix)
	if len(report.Machines) != 3 || report.Machines[0].Status != api.UpgradeUnreachable ||
		report.Machines[1].Machine.Target != "original.test" || report.Machines[1].Status != api.UpgradeUnstarted ||
		report.Machines[2].Status != api.UpgradeSucceeded {
		t.Fatalf("confirmation snapshot changed: %+v", report)
	}
	calls, err := os.ReadFile(filepath.Join(f.root, "ssh-calls"))
	if err != nil || strings.Contains(string(calls), "added.test") || strings.Contains(string(calls), "changed.test") ||
		strings.Contains(string(calls), "original.test") {
		t.Fatalf("SSH reached an unconfirmed or changed host: %v\n%s", err, calls)
	}
	log, err := os.ReadFile(job.LogPath)
	if err != nil || !strings.Contains(string(log), "Machines not updated: Unavailable Mini") {
		t.Fatalf("detached job did not retain result after server handoff: %v\n%s", err, log)
	}
	output, err := s.cli("run", "list")
	if err != nil || !strings.Contains(output, job.ID) || !strings.Contains(output, api.UpgradeJobLabel) {
		t.Fatalf("menu job absent from jobs: %v\n%s", err, output)
	}
}

func readUpgradeFixtureResult(t *testing.T, path string) api.UpgradeResult {
	t.Helper()
	var report api.UpgradeResult
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &report); err != nil {
		t.Fatal(err, string(data))
	}
	return report
}

func (f *brewUpgradeFixture) checkStructuredResults() {
	t := f.t
	f.fakeSSH()
	f.env = append(f.env, "IKESU_MACHINE_REMOTE_BINARY=/releases/old-version/ikesu")
	for _, scenario := range []struct {
		host   string
		status api.UpgradeStatus
	}{{"failing", api.UpgradeFailed}, {"interrupted", api.UpgradeUnknown}} {
		f.writeMachines(f.state, "default", []machine.Profile{
			upgradeProfile("Pinned", "override", true),
			upgradeProfile("Offline", "offline", true),
			upgradeProfile("Problem", scenario.host, true),
			upgradeProfile("Next", "never", true),
		})
		file := filepath.Join(f.root, "result-"+scenario.host+".json")
		out, err := f.call(binPath, "upgrade", "--all-machines", "--brew", f.brew, "--result-file", file)
		if err == nil || !strings.Contains(out, "Pinned: 7.0.0 -> 7.0.1") {
			t.Fatalf("missing verified remote version or expected failure: %v\n%s", err, out)
		}
		report := readUpgradeFixtureResult(t, file)
		want := []api.UpgradeStatus{api.UpgradeSucceeded, api.UpgradeUnreachable, scenario.status, api.UpgradeUnstarted, api.UpgradeUnstarted}
		if len(report.Machines) != len(want) {
			t.Fatalf("results: %+v", report)
		}
		for i, status := range want {
			if report.Machines[i].Status != status {
				t.Fatalf("row %d: got %+v want %s", i, report.Machines[i], status)
			}
		}
		if report.Machines[0].After != "7.0.1" || report.Machines[4].Machine.ID != "local" {
			t.Fatalf("remote or local result: %+v", report)
		}
	}
	calls, err := os.ReadFile(filepath.Join(f.root, "ssh-calls"))
	if err != nil || strings.Contains(string(calls), "never.test") || strings.Contains(string(calls), "--version") {
		t.Fatalf("unexpected subsequent call or fixed-binary version probe: %v\n%s", err, calls)
	}
	f.checkNoBrew()
}

// Two quiet observation windows cover the watcher interval before the entry changes.
func TestUpgradeDecisionWatchSelfExitAndLegacyWarning(t *testing.T) {
	t.Parallel()
	current := strings.TrimPrefix(strings.TrimSpace(upgradeCommand(t, nil, binPath, "--version")), "ikesu ")
	versioned := func(version string) string {
		if version == current {
			return binPath
		}
		return buildUpgradeFixture(t, "cmd/ikesu/main.go", fmt.Sprintf("const version = %q", current), fmt.Sprintf("const version = %q", version))
	}
	legacyVersion, oldVersion, latest := "0.4.211", "0.4.212", "0.4.213"
	old, newBin := versioned(oldVersion), versioned(latest)
	legacyBin := versioned(legacyVersion)
	f := newBrewUpgradeFixture(t, old, oldVersion, latest)
	copyUpgradeFixture(t, newBin, f.cellar, 0755)
	f.start("default", old)
	copyUpgradeFixture(t, legacyBin, f.retained(legacyVersion), 0555)
	legacy, legacyDone := f.watch(f.retained(legacyVersion))
	outside, outsideDone := f.watch(old)
	watch, done := f.watch(f.retained(oldVersion))
	assertRunning := func(done <-chan error) {
		t.Helper()
		select {
		case err := <-done:
			t.Fatalf("watcher terminated before a different readable entry: %v", err)
		case <-time.After(2200 * time.Millisecond):
		}
	}
	assertRunning(done) // Same executable for more than one check interval.
	if err := os.Remove(f.entry); err != nil {
		t.Fatal(err)
	}
	assertRunning(done) // An absent entry cannot trigger shutdown.
	if err := os.Symlink(f.retained(oldVersion), f.entry); err != nil {
		t.Fatal(err)
	}
	restarted := make(chan *exec.Cmd, 1)
	stop := make(chan struct{})
	defer close(stop)
	go func() {
		select {
		case err := <-done:
			if err != nil {
				restarted <- nil
				return
			}
		case <-stop:
			return
		}
		cmd := exec.Command(f.entry, "decision", "watch")
		cmd.Env = f.env
		if err := cmd.Start(); err != nil {
			restarted <- nil
			return
		}
		restarted <- cmd
	}()
	out := f.upgrade()
	var next *exec.Cmd
	select {
	case next = <-restarted:
		if next == nil {
			t.Fatal("watch did not self-exit successfully")
		}
	default:
		t.Fatal("watch did not self-exit", out)
	}
	t.Cleanup(func() { _ = next.Process.Kill(); _ = next.Wait() })
	for _, want := range []string{
		fmt.Sprintf("decision watch restarted: PID %d -> %d (%s)", watch.Process.Pid, next.Process.Pid, latest),
		fmt.Sprintf("legacy decision watch PID %d (%s); stop it manually", legacy.Process.Pid, legacyVersion),
	} {
		if !strings.Contains(out, want) {
			t.Fatalf("missing %q in %s", want, out)
		}
	}
	for _, survivor := range []<-chan error{legacyDone, outsideDone} {
		select {
		case err := <-survivor:
			t.Fatal("out-of-scope watch exited", err)
		default:
		}
	}
	if err := outside.Process.Signal(unix.Signal(0)); err != nil {
		t.Fatal(err)
	}
}
