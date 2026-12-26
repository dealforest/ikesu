package cli

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/bridge/core"
	"github.com/kazuph/ikesu/internal/dispatch"
	"github.com/kazuph/ikesu/internal/guard"
	"github.com/kazuph/ikesu/internal/teststate"
	"golang.org/x/sys/unix"
)

const testBridgeEnv = "IKESU_TEST_BRIDGE_STATE"

// runTestBridge is a bridge process as the refresh sees one: its arguments,
// environment, lock and record.
func runTestBridge(dir string) {
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM)
	lock, err := os.OpenFile(filepath.Join(dir, "daemon.lock"), os.O_RDWR|os.O_CREATE, 0600)
	if err == nil {
		// Unlike the real bridge, wait: it has the lock the moment the one
		// before it ends.
		err = unix.Flock(int(lock.Fd()), unix.LOCK_EX)
	}
	if err == nil {
		err = core.WriteDaemonInfo(dir, testBridgeInfo(os.Getpid(), dir, os.Getenv("IKESU_TEST_BRIDGE_VERSION")))
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	for range stop {
		if os.Getenv("IKESU_TEST_BRIDGE_IGNORES") == "" {
			os.Exit(0)
		}
	}
}

func testBridgeInfo(pid int, dir, version string) core.DaemonInfo {
	exe, err := os.Executable()
	if err == nil {
		exe, err = filepath.EvalSymlinks(exe)
	}
	if err != nil {
		panic(err) // PANIC: only in a test process, which cannot go on without its own path.
	}
	return core.DaemonInfo{PID: pid, Bridge: "mac-dialog", Version: version, Executable: exe, StateDir: dir, Owner: fmt.Sprint(pid, version), Started: time.Now().UnixMilli()}
}

// launchTestBridge starts a bridge process and does not wait for its lock.
// The test ends it whatever happens.
func launchTestBridge(t *testing.T, dir, version string, env ...string) int {
	t.Helper()
	cmd := exec.Command(testBridgeInfo(0, dir, version).Executable, "bridge", "mac-dialog", "run")
	cmd.Env = append(os.Environ(), testBridgeEnv+"="+dir, "IKESU_TEST_BRIDGE_VERSION="+version, "IKESU_PLUGIN_STATE_DIR="+dir)
	cmd.Env = append(cmd.Env, env...)
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() { _ = cmd.Wait(); close(done) }()
	t.Cleanup(func() {
		_ = cmd.Process.Kill()
		<-done
	})
	return cmd.Process.Pid
}

func startTestBridge(t *testing.T, dir, version string, env ...string) core.DaemonInfo {
	t.Helper()
	pid := launchTestBridge(t, dir, version, env...)
	deadline := time.Now().Add(4 * time.Second)
	for {
		if info, alive := core.OwnerAlive(dir); alive && info.PID == pid {
			return info
		}
		if time.Now().After(deadline) {
			t.Fatal("test bridge did not start")
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// bridgeServer answers what the refresh asks a server: every bridge is
// registered, and a start request is counted.
func bridgeServer(t *testing.T) (*runner, *atomic.Int32) {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "ikesu-br-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	socket := filepath.Join(dir, "s.sock")
	listener, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { listener.Close() })
	var starts atomic.Int32
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				var req api.Request
				if line, err := bufio.NewReader(conn).ReadBytes('\n'); err != nil || json.Unmarshal(line, &req) != nil {
					return
				}
				result := any(api.OkResult{Type: "ok"})
				var ensure api.GuardBridgeEnsureParams
				switch req.Method {
				case api.MethodGuardBridgeStatus:
					result = api.GuardBridgeStatusResult{Registered: true}
				case api.MethodGuardBridgeEnsure:
					if req.DecodeParams(&ensure) == nil && !ensure.CheckOnly {
						starts.Add(1)
					}
				}
				data, _ := json.Marshal(api.Success(req.ID, result))
				_, _ = conn.Write(append(data, '\n'))
			}()
		}
	}()
	env := map[string]string{"IKESU_SOCKET_PATH": socket, "IKESU_SOCKET_EXPLICIT": "1"}
	return &runner{o: Options{Version: "2.0.0", Getenv: func(key string) string { return env[key] }}}, &starts
}

// Another bridge takes the lock the moment the old one ends. The refresh
// must see that the old one is gone, and count the new one only when it has
// the version of the upgrade.
func TestBridgeRefreshSeesAnotherBridgeTakeOver(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	r, starts := bridgeServer(t)
	old := startTestBridge(t, dir, "1.0.0")
	launchTestBridge(t, dir, "2.0.0")
	time.Sleep(200 * time.Millisecond) // it waits for the lock now
	// The lock may also be seen free for a moment, so replaced can be either.
	if _, err := r.stopBridgeForUpgrade(dir, old); err != nil {
		t.Fatal(err)
	}
	if err := r.awaitUpgradedBridge(dir, "mac-dialog", "1.0.0", "p", "2.0.0", false, 4*time.Second, io.Discard); err != nil {
		t.Fatal(err)
	}
	if n := starts.Load(); n != 0 {
		t.Fatalf("asked for %d more bridges", n)
	}
	// The same race seen a little later: the record already names the new one.
	if replaced, err := r.stopBridgeForUpgrade(dir, old); err != nil || !replaced {
		t.Fatalf("after the takeover: replaced=%v err=%v", replaced, err)
	}
	if now, alive := core.OwnerAlive(dir); !alive || now.Version != "2.0.0" {
		t.Fatalf("the new bridge was stopped: %+v %v", now, alive)
	}
}

func TestBridgeRefreshRefusesAnOlderBridgeThatTookOver(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	r, _ := bridgeServer(t)
	old := startTestBridge(t, dir, "1.0.0")
	launchTestBridge(t, dir, "1.0.0")
	time.Sleep(200 * time.Millisecond) // it waits for the lock now
	// The lock may also be seen free for a moment, so replaced can be either.
	if _, err := r.stopBridgeForUpgrade(dir, old); err != nil {
		t.Fatal(err)
	}
	err := r.awaitUpgradedBridge(dir, "mac-dialog", "1.0.0", "p", "2.0.0", false, 500*time.Millisecond, io.Discard)
	if err == nil || !strings.Contains(err.Error(), "did not register") || !strings.Contains(err.Error(), "version 1.0.0") {
		t.Fatalf("an older bridge was accepted: %v", err)
	}
}

func TestBridgeRefreshAsksAgainWhenTheOtherBridgeEnds(t *testing.T) {
	t.Parallel()
	r, starts := bridgeServer(t)
	err := r.awaitUpgradedBridge(t.TempDir(), "mac-dialog", "1.0.0", "p", "2.0.0", false, 1500*time.Millisecond, io.Discard)
	if err == nil || starts.Load() != 1 {
		t.Fatalf("starts=%d err=%v", starts.Load(), err)
	}
}

// A bridge that really does not stop stays an error, and the error says what
// it is doing.
func TestBridgeRefreshReportsABridgeThatDoesNotStop(t *testing.T) {
	teststate.Lock(t)
	wait := bridgeStopWait
	bridgeStopWait = 500 * time.Millisecond
	t.Cleanup(func() { bridgeStopWait = wait })
	teststate.Setenv(t, "IKESU_STATE_DIR", t.TempDir())
	logs := dispatch.JobLogDir("")
	if err := os.MkdirAll(logs, 0700); err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	r, _ := bridgeServer(t)
	old := startTestBridge(t, dir, "1.0.0", "IKESU_TEST_BRIDGE_IGNORES=1")
	mark := "[mac-dialog-decisions] " + core.StopMark(old.PID)
	lines := "token=hidden\n" + mark + string(core.StopWatch) + "\n" + mark + "hidden text\n" + mark + string(core.StopPanel) + " hidden\n" +
		core.StopMark(old.PID+1) + string(core.StopRelay) + "\nlink=hidden\n"
	// An older job of a bridge that had the same PID.
	before := filepath.Join(logs, "j0001-mac-dialog-decisions.log")
	if err := os.WriteFile(before, []byte(mark+string(core.StopRich)+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(before, time.Unix(1000, 0), time.Unix(1000, 0)); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(logs, "j0002-mac-dialog-decisions.log"), []byte(lines), 0600); err != nil {
		t.Fatal(err)
	}
	replaced, err := r.stopBridgeForUpgrade(dir, old)
	if err == nil || replaced {
		t.Fatalf("replaced=%v err=%v", replaced, err)
	}
	for _, want := range []string{"did not stop", fmt.Sprintf("pid %d", old.PID), "state ", fmt.Sprintf("lock held by pid %d", old.PID), string(core.StopWatch)} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("error does not say %q: %v", want, err)
		}
	}
	for _, hidden := range []string{"hidden", string(core.StopRelay), string(core.StopRich)} {
		if strings.Contains(err.Error(), hidden) {
			t.Errorf("error shows other log lines: %v", err)
		}
	}
}

// A process that got the PID of an ended bridge is not that bridge, and one
// that cannot be identified is neither ended nor to be stopped.
func TestBridgeProcessTellsAReusedPID(t *testing.T) {
	t.Parallel()
	_, start, err := guard.ApprovalProcess(os.Getpid())
	if err != nil {
		t.Fatal(err)
	}
	gone := exec.Command("/usr/bin/true")
	if err := gone.Run(); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name  string
		pid   int
		start string
		want  bridgeProcessState
	}{
		{"same", os.Getpid(), start, bridgeRunning},
		{"reused", os.Getpid(), "1:1", bridgeGone},
		{"start not read", os.Getpid(), "", bridgeUnknown},
		{"ended", gone.Process.Pid, start, bridgeGone},
		{"ended, start not read", gone.Process.Pid, "", bridgeGone},
	} {
		if got := bridgeProcess(tc.pid, tc.start); got != tc.want {
			t.Errorf("%s: %v, want %v", tc.name, got, tc.want)
		}
	}
	info := core.DaemonInfo{PID: os.Getpid(), Started: time.Now().UnixMilli()}
	if got := bridgeProcessStart(info); got != start {
		t.Errorf("start %q, want %q", got, start)
	}
	// Within the same second: the record is from a millisecond earlier.
	if at, ok := startMillis(start); ok {
		for before, want := range map[int64]string{0: start, 1: anotherProcess} {
			info.Started = at - before
			if got := bridgeProcessStart(info); got != want {
				t.Errorf("record %d ms before the process: %q, want %q", before, got, want)
			}
		}
	}
	if info.Started = 1000; strings.Contains(start, ":") && bridgeProcessStart(info) != anotherProcess {
		t.Error("a process younger than the record was taken for the bridge")
	}
}

// Each state of the record and the lock that the signal must not follow: this
// test process holds the PID and would end if it got one.
func TestBridgeRefreshSignalsOnlyTheRecordedBridge(t *testing.T) {
	t.Parallel()
	r, _ := bridgeServer(t)
	info := testBridgeInfo(os.Getpid(), "", "1.0.0")
	other := info
	other.Owner = "new"
	young := info
	young.Started = 1000
	for name, tc := range map[string]struct {
		info     core.DaemonInfo
		record   *core.DaemonInfo
		lock     bool
		replaced bool
		fails    string
	}{
		"free lock":               {info, &info, false, false, ""},
		"another record":          {info, &other, true, true, ""},
		"younger than the record": {young, &young, true, runtime.GOOS == "darwin", map[bool]string{false: "was not stopped"}[runtime.GOOS == "darwin"]},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			dir := t.TempDir()
			if err := core.WriteDaemonInfo(dir, *tc.record); err != nil {
				t.Fatal(err)
			}
			if tc.lock {
				unlock, err := core.AcquireDaemonLock(dir)
				if err != nil {
					t.Fatal(err)
				}
				defer unlock()
			}
			replaced, err := r.stopBridgeForUpgrade(dir, tc.info)
			if replaced != tc.replaced || (err != nil) != (tc.fails != "") || err != nil && !strings.Contains(err.Error(), tc.fails) {
				t.Fatalf("replaced=%v err=%v", replaced, err)
			}
		})
	}
}

// The old bridge removed its record and ended; the next one has the lock but
// no record yet (the Slack one asks the network first).
func TestBridgeRefreshWaitsForTheNextRecord(t *testing.T) {
	t.Parallel()
	r, _ := bridgeServer(t)
	dir := t.TempDir()
	gone := exec.Command("/usr/bin/true")
	if err := gone.Run(); err != nil {
		t.Fatal(err)
	}
	unlock, err := core.AcquireDaemonLock(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	if replaced, err := r.stopBridgeForUpgrade(dir, core.DaemonInfo{PID: gone.Process.Pid, Bridge: "mac-dialog"}); err != nil || !replaced {
		t.Fatalf("replaced=%v err=%v", replaced, err)
	}
}

func TestBridgeRefreshDoesNotTakeAnUnreadableLockForAFreeOne(t *testing.T) {
	t.Parallel()
	r, _ := bridgeServer(t)
	dir := t.TempDir()
	if err := os.Symlink(filepath.Join(dir, "elsewhere"), filepath.Join(dir, "daemon.lock")); err != nil {
		t.Fatal(err)
	}
	if _, err := r.stopBridgeForUpgrade(dir, core.DaemonInfo{PID: os.Getpid()}); err == nil {
		t.Fatal("a lock that cannot be read was taken for a free one")
	}
}

// An old record names a PID that now belongs to a bridge of the same kind,
// program and arguments, which works for another directory; the lock is held
// by a bridge that has not written its record yet. The other directory's
// bridge must not get the signal.
func TestBridgeRefreshSparesTheBridgeOfAnotherDirectory(t *testing.T) {
	t.Parallel()
	r, _ := bridgeServer(t)
	for name, started := range map[string]func(core.DaemonInfo) int64{
		"record without a start (older Android)": func(core.DaemonInfo) int64 { return 0 },
		"record written after the start":         func(info core.DaemonInfo) int64 { return info.Started },
		"record of the same second": func(info core.DaemonInfo) int64 {
			_, start, _ := guard.ApprovalProcess(info.PID)
			at, _ := startMillis(start)
			return at
		},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			elsewhere, dir := t.TempDir(), t.TempDir()
			other := startTestBridge(t, elsewhere, "1.0.0")
			old := other
			old.StateDir, old.Owner, old.Started = dir, "ended", started(other)
			if err := core.WriteDaemonInfo(dir, old); err != nil {
				t.Fatal(err)
			}
			unlock, err := core.AcquireDaemonLock(dir)
			if err != nil {
				t.Fatal(err)
			}
			defer unlock()
			if replaced, err := r.stopBridgeForUpgrade(dir, old); err != nil || !replaced {
				t.Errorf("replaced=%v err=%v", replaced, err)
			}
			time.Sleep(50 * time.Millisecond) // a signal would have ended it
			if now, alive := core.OwnerAlive(elsewhere); !alive || now != other {
				t.Fatalf("the bridge of the other directory was stopped: %+v %v", now, alive)
			}
		})
	}
}

// The bridge of this directory without a start in its record, as the Android
// one of an older version, is stopped: its environment names the directory.
func TestBridgeRefreshStopsABridgeWithoutAStartInItsRecord(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	r, _ := bridgeServer(t)
	old := startTestBridge(t, dir, "1.0.0")
	old.Started, old.Owner = 0, ""
	if err := core.WriteDaemonInfo(dir, old); err != nil {
		t.Fatal(err)
	}
	if replaced, err := r.stopBridgeForUpgrade(dir, old); err != nil || replaced {
		t.Fatalf("replaced=%v err=%v", replaced, err)
	}
}

// Without the directory in its environment the process cannot be told from
// another one: it keeps running, and the error says what to do.
func TestBridgeRefreshLeavesABridgeItCannotIdentify(t *testing.T) {
	wait := bridgeStopWait
	bridgeStopWait = 500 * time.Millisecond
	t.Cleanup(func() { bridgeStopWait = wait })
	dir := t.TempDir()
	r, _ := bridgeServer(t)
	old := startTestBridge(t, dir, "1.0.0", "IKESU_PLUGIN_STATE_DIR=")
	if replaced, err := r.stopBridgeForUpgrade(dir, old); err == nil || replaced ||
		!strings.Contains(err.Error(), "was not stopped") || !strings.Contains(err.Error(), fmt.Sprintf("kill %d", old.PID)) || !strings.Contains(err.Error(), "ikesu upgrade") {
		t.Fatalf("replaced=%v err=%v", replaced, err)
	}
	if now, alive := core.OwnerAlive(dir); !alive || now != old {
		t.Fatalf("the bridge was stopped: %+v %v", now, alive)
	}
}

func TestBridgeRefreshReportsALockItCannotReadWhileWaiting(t *testing.T) {
	t.Parallel()
	r, starts := bridgeServer(t)
	dir := t.TempDir()
	if err := os.Symlink(filepath.Join(dir, "elsewhere"), filepath.Join(dir, "daemon.lock")); err != nil {
		t.Fatal(err)
	}
	if err := r.awaitUpgradedBridge(dir, "mac-dialog", "1.0.0", "p", "2.0.0", false, 4*time.Second, io.Discard); err == nil || !strings.Contains(err.Error(), "daemon lock") || starts.Load() != 0 {
		t.Fatalf("starts=%d err=%v", starts.Load(), err)
	}
}

// The same place written in another way is the same place.
func TestBridgePlaceComparesRealDirectories(t *testing.T) {
	t.Parallel()
	dir, other := t.TempDir(), t.TempDir()
	link := filepath.Join(t.TempDir(), "link")
	if err := os.Symlink(dir, link); err != nil {
		t.Fatal(err)
	}
	for name, tc := range map[string]struct {
		env  string
		look string
		want bridgePlaceState
	}{
		"same":              {dir, dir, bridgeHere},
		"slash at the end":  {dir + "/", dir, bridgeHere},
		"link in the start": {link, dir, bridgeHere},
		"link in the look":  {dir, link + "/", bridgeHere},
		"dots":              {dir + "/../" + filepath.Base(dir), dir, bridgeHere},
		"another":           {other, dir, bridgeElsewhere},
		"removed":           {filepath.Join(other, "gone"), dir, bridgeElsewhere},
		"empty":             {"", dir, bridgePlaceUnknown},
	} {
		pid := launchTestBridge(t, t.TempDir(), "1.0.0", "IKESU_PLUGIN_STATE_DIR="+tc.env)
		deadline := time.Now().Add(2 * time.Second)
		got := bridgePlace(pid, tc.look)
		// The process shows the test's environment until it runs its program.
		for got != tc.want && time.Now().Before(deadline) {
			time.Sleep(5 * time.Millisecond)
			got = bridgePlace(pid, tc.look)
		}
		if got != tc.want {
			t.Errorf("%s: %v, want %v", name, got, tc.want)
		}
	}
}

// Only a bridge of the recorded kind gets the signal, also in its own
// directory.
func TestBridgeRefreshSparesABridgeOfAnotherKind(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	r, _ := bridgeServer(t)
	old := startTestBridge(t, dir, "1.0.0")
	old.Started, old.Owner, old.Bridge = 0, "", "android"
	if err := core.WriteDaemonInfo(dir, old); err != nil {
		t.Fatal(err)
	}
	if replaced, err := r.stopBridgeForUpgrade(dir, old); err == nil || replaced || !strings.Contains(err.Error(), "arguments changed") {
		t.Fatalf("replaced=%v err=%v", replaced, err)
	}
	if now, alive := core.OwnerAlive(dir); !alive || now != old {
		t.Fatalf("the bridge was stopped: %+v %v", now, alive)
	}
}
