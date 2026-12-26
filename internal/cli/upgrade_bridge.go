package cli

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/bridge/core"
	"github.com/kazuph/ikesu/internal/dispatch"
	"github.com/kazuph/ikesu/internal/guard"
	"github.com/kazuph/ikesu/internal/monitor"
	"github.com/kazuph/ikesu/internal/platform"
)

type runningBridge struct {
	PluginDir string
	Info      core.DaemonInfo
}

func findOutdatedGoBridges(home, targetVersion string, warnings io.Writer) []runningBridge {
	pluginsRoot := filepath.Join(home, ".local", "state", "ikesu", "plugins")
	entries, err := os.ReadDir(pluginsRoot)
	if err != nil {
		return nil
	}
	var out []runningBridge
	for _, entry := range entries {
		if !entry.IsDir() || entry.Type()&os.ModeSymlink != 0 {
			continue
		}
		stateDir := filepath.Join(pluginsRoot, entry.Name())
		info, alive := core.OwnerAlive(stateDir)
		if !alive || info.Bridge == "" || info.Version == targetVersion {
			continue
		}
		out = append(out, runningBridge{
			PluginDir: stateDir,
			Info:      info,
		})
	}
	_ = warnings
	return out
}

func (r *runner) bridgeUpgradeRequest(method string, params any) (json.RawMessage, error) {
	raw, err := r.request("cli:guard:bridge-upgrade", method, params)
	if err != nil {
		return nil, err
	}
	var response api.Response
	if err := json.Unmarshal(raw, &response); err != nil {
		return nil, err
	}
	if response.Err != nil {
		return nil, response.Err
	}
	return response.Result, nil
}

func (r *runner) bridgeRegistered(pid int) (bool, error) {
	raw, err := r.bridgeUpgradeRequest(api.MethodGuardBridgeStatus, api.GuardBridgeStatusParams{PID: pid})
	if err != nil {
		return false, err
	}
	var result api.GuardBridgeStatusResult
	err = json.Unmarshal(raw, &result)
	return result.Registered, err
}

func (r *runner) restartUpgradedBridges(targetVersion string, out io.Writer) error {
	root := filepath.Join(api.StateDir(), "plugins")
	var failures []error
	for _, item := range []struct{ id, kind string }{
		{"kazuph.android", "android"}, {"kazuph.slack-decisions", "slack"}, {"kazuph.mac-dialog-decisions", "mac-dialog"},
	} {
		dir := filepath.Join(root, item.id)
		info, alive := core.OwnerAlive(dir)
		if !alive {
			// A refresh that stopped this bridge and then failed to start the new
			// one leaves the marker; start it now rather than treat it as off.
			if _, err := os.Stat(filepath.Join(dir, bridgeRestartMarker)); err == nil {
				if err := r.startUpgradedBridge(dir, item.kind, "stopped", item.id, targetVersion, out); err != nil {
					failures = append(failures, fmt.Errorf("%s bridge: %w", item.kind, err))
				}
			}
			continue
		}
		if info.Bridge != item.kind {
			continue
		}
		if err := r.restartUpgradedBridge(dir, info, item.id, targetVersion, out); err != nil {
			failures = append(failures, fmt.Errorf("%s bridge: %w", item.kind, err))
		}
	}
	return errors.Join(failures...)
}

func (r *runner) restartUpgradedBridge(dir string, info core.DaemonInfo, pluginID, version string, out io.Writer) error {
	registered, err := r.bridgeRegistered(info.PID)
	if err != nil {
		return err
	}
	if registered && info.Version == version {
		_ = os.Remove(filepath.Join(dir, bridgeRestartMarker))
		fmt.Fprintf(out, "bridge %s: registered (%d)\n", info.Bridge, info.PID)
		return nil
	}
	params := api.GuardBridgeEnsureParams{PluginID: pluginID, CheckOnly: true}
	if _, err := r.bridgeUpgradeRequest(api.MethodGuardBridgeEnsure, params); err != nil {
		return err
	}
	// The marker survives until the new bridge registers, so a retry after a
	// failed start brings the bridge back instead of skipping a stopped one.
	if err := os.WriteFile(filepath.Join(dir, bridgeRestartMarker), []byte(info.Version+"\n"), 0o600); err != nil {
		return err
	}
	replaced, err := r.stopBridgeForUpgrade(dir, info)
	if err != nil {
		return err
	}
	if replaced {
		return r.awaitUpgradedBridge(dir, info.Bridge, info.Version, pluginID, version, false, bridgeStartWait, out)
	}
	return r.startUpgradedBridge(dir, info.Bridge, info.Version, pluginID, version, out)
}

// bridgeRestartMarker marks a bridge that bridge-refresh stopped and has not
// yet seen registered under the new version.
const bridgeRestartMarker = "upgrade-restart"

func (r *runner) startUpgradedBridge(dir, kind, oldVersion, pluginID, version string, out io.Writer) error {
	if err := r.requestUpgradedBridge(dir, pluginID); err != nil {
		return err
	}
	return r.awaitUpgradedBridge(dir, kind, oldVersion, pluginID, version, true, bridgeStartWait, out)
}

func (r *runner) requestUpgradedBridge(dir, pluginID string) error {
	_ = os.Remove(filepath.Join(dir, "starting.json"))
	_, err := r.bridgeUpgradeRequest(api.MethodGuardBridgeEnsure, api.GuardBridgeEnsureParams{PluginID: pluginID})
	return err
}

// awaitUpgradedBridge waits for a bridge of this version that the server
// knows, whoever started it. One of another version never counts. requested is
// false when someone else started the bridge; if that one ends, ask for one.
func (r *runner) awaitUpgradedBridge(dir, kind, oldVersion, pluginID, version string, requested bool, wait time.Duration, out io.Writer) error {
	free := 0
	deadline := time.Now().Add(wait)
	for time.Now().Before(deadline) {
		if next, alive := core.OwnerAlive(dir); alive && next.Bridge == kind && next.Version == version {
			if ok, err := r.bridgeRegistered(next.PID); err != nil {
				return err
			} else if ok {
				_ = os.Remove(filepath.Join(dir, bridgeRestartMarker))
				fmt.Fprintf(out, "bridge %s: %s -> %s, registered (%d)\n", kind, oldVersion, version, next.PID)
				return nil
			}
		}
		// Looking at the lock takes it for a moment, which could turn away a
		// bridge that is starting, so only look when none was asked for.
		if !requested {
			held, err := core.LockState(dir)
			if err != nil {
				return fmt.Errorf("cannot look at the daemon lock: %w", err)
			}
			if free++; held {
				free = 0
			}
			if free >= bridgeFreePolls {
				requested = true
				if err := r.requestUpgradedBridge(dir, pluginID); err != nil {
					return err
				}
				deadline = time.Now().Add(wait) // a full wait for the bridge just asked for
			}
		}
		time.Sleep(bridgePoll)
	}
	next, alive := core.OwnerAlive(dir)
	if !alive {
		return fmt.Errorf("new bridge did not register: no bridge is running")
	}
	return fmt.Errorf("new bridge did not register: %s", r.describeBridge(next))
}

const (
	bridgePoll      = 100 * time.Millisecond
	bridgeStartWait = 10 * time.Second
	bridgeFreePolls = 10 // looks at a free lock before asking for a bridge
)

var bridgeStopWait = 5 * time.Second

// stopBridgeForUpgrade ends one bridge process. The lock alone does not tell
// whether it ended: another bridge can take the lock between two looks, and
// waiting for a free lock would then wait for that one. replaced reports
// that another bridge already holds it.
func (r *runner) stopBridgeForUpgrade(dir string, info core.DaemonInfo) (replaced bool, err error) {
	start, signalled := "", false
	deadline := time.Now().Add(bridgeStopWait)
	for time.Now().Before(deadline) {
		held, err := core.LockState(dir)
		if err != nil {
			return false, fmt.Errorf("cannot look at the daemon lock: %w", err)
		}
		if !held {
			return false, nil
		}
		current, recorded, recordErr := core.ReadDaemonInfo(dir)
		if recordErr == nil && recorded && current != info {
			return true, nil
		}
		if start == "" {
			start = bridgeProcessStart(info)
		}
		place := bridgePlace(info.PID, dir)
		process := bridgeProcess(info.PID, start)
		if process == bridgeGone || process == bridgeRunning && place == bridgeElsewhere {
			return true, nil // the lock is another bridge's
		}
		// Only a bridge that is still the recorded one gets the signal. A
		// missing record means that it is ending or that its successor has not
		// written one yet, and a process that cannot be read may be any other.
		if !signalled && process == bridgeRunning && place == bridgeHere && recordErr == nil && recorded {
			exe, err := monitor.Executable(info.PID)
			argv := platform.ProcArgs(info.PID)
			// A process on its way out has a start but no arguments any more.
			if err != nil || len(argv) == 0 || bridgeProcess(info.PID, start) != bridgeRunning {
				time.Sleep(bridgePoll)
				continue
			}
			if info.Executable == "" || !sameExecutablePath(exe, info.Executable) ||
				len(argv) != 4 || argv[1] != "bridge" || argv[2] != info.Bridge || argv[3] != "run" {
				return false, fmt.Errorf("daemon executable or arguments changed")
			}
			if err := syscall.Kill(info.PID, syscall.SIGTERM); err != nil && err != syscall.ESRCH {
				return false, err
			}
			signalled = true
		}
		time.Sleep(bridgePoll)
	}
	if !signalled {
		return false, fmt.Errorf("daemon process identity unavailable, so it was not stopped: %s\n"+
			"止めてよいブリッジか確かめられないため、止めていません。`ps -p %d` で見て判断待ちのブリッジなら `kill %d` で止め、もう一度流してください（更新の途中なら ikesu upgrade、それ以外は ikesu guard bridge-refresh）",
			r.describeBridge(info), info.PID, info.PID)
	}
	return false, fmt.Errorf("daemon did not stop: %s", r.describeBridge(info))
}

type bridgeProcessState int

const (
	bridgeUnknown bridgeProcessState = iota
	bridgeRunning
	bridgeGone
)

// anotherProcess stands for the start of a process that began after the
// bridge wrote its record, and so only shares its PID.
const anotherProcess = "after the record"

// bridgeProcessStart returns when the recorded bridge's process started, ""
// while that cannot be read.
func bridgeProcessStart(info core.DaemonInfo) string {
	_, start, err := guard.ApprovalProcess(info.PID)
	if err != nil {
		return ""
	}
	if at, ok := startMillis(start); ok && info.Started > 0 && at > info.Started {
		return anotherProcess
	}
	return start
}

// startMillis reads a macOS process start, "seconds:microseconds". Other
// systems give no time of day.
func startMillis(start string) (int64, bool) {
	seconds, micros, ok := strings.Cut(start, ":")
	if !ok {
		return 0, false
	}
	s, err := strconv.ParseInt(seconds, 10, 64)
	if err != nil {
		return 0, false
	}
	us, err := strconv.ParseInt(micros, 10, 64)
	return s*1000 + us/1000, err == nil
}

type bridgePlaceState int

const (
	bridgePlaceUnknown bridgePlaceState = iota
	bridgeHere
	bridgeElsewhere
)

// bridgePlace tells which state directory a process was started for. A PID in
// an old record can belong to the same kind of bridge of another directory,
// with the same program and arguments.
func bridgePlace(pid int, dir string) bridgePlaceState {
	want, err := filepath.EvalSymlinks(dir)
	if err != nil {
		return bridgePlaceUnknown
	}
	for _, entry := range platform.ProcEnviron(pid) {
		if value, ok := strings.CutPrefix(entry, "IKESU_PLUGIN_STATE_DIR="); ok && value != "" {
			got, err := filepath.EvalSymlinks(value)
			switch {
			case err == nil && got == want:
				return bridgeHere
			case err == nil || errors.Is(err, os.ErrNotExist):
				return bridgeElsewhere
			}
			return bridgePlaceUnknown
		}
	}
	return bridgePlaceUnknown
}

// bridgeProcess tells the process that started at start from another one
// that got its PID later.
func bridgeProcess(pid int, start string) bridgeProcessState {
	_, now, err := guard.ApprovalProcess(pid)
	switch {
	case err == nil && now != "" && start != "" && now == start:
		return bridgeRunning
	case err == nil && now != "" && start != "":
		return bridgeGone
	case errors.Is(syscall.Kill(pid, 0), syscall.ESRCH):
		return bridgeGone
	}
	return bridgeUnknown
}

// describeBridge says what a bridge that did not do its part is doing: its
// process, its children, who holds the lock, and what it said it waits for.
func (r *runner) describeBridge(info core.DaemonInfo) string {
	var b strings.Builder
	fmt.Fprintf(&b, "pid %d version %s", info.PID, info.Version)
	children := 0
	if list, err := exec.Command("/bin/ps", "-axo", "ppid=,pid=,stat=,etime=,comm=").Output(); err == nil {
		for line := range strings.Lines(string(list)) {
			f := strings.Fields(line)
			if len(f) < 5 {
				continue
			}
			if f[1] == strconv.Itoa(info.PID) {
				fmt.Fprintf(&b, ", state %s for %s", f[2], f[3])
			} else if f[0] == strconv.Itoa(info.PID) && children < 5 {
				children++
				fmt.Fprintf(&b, ", child %s %s (%s for %s)", f[1], filepath.Base(f[4]), f[2], f[3])
			}
		}
	}
	if owner, alive := core.OwnerAlive(info.StateDir); alive {
		fmt.Fprintf(&b, "; lock held by pid %d version %s", owner.PID, owner.Version)
	} else {
		fmt.Fprintf(&b, "; lock held=%v by no known bridge", core.LockHeld(info.StateDir))
	}
	if last := r.lastBridgeStop(info); last != "" {
		fmt.Fprintf(&b, "; its log: %s", last)
	}
	return b.String()
}

// lastBridgeStop returns what this bridge last said it waits for while
// stopping. Only the fixed texts are shown: the rest of a log can hold a
// sign-in link or a helper's output. The newest log wins, as an older bridge
// can have had the same PID.
func (r *runner) lastBridgeStop(info core.DaemonInfo) string {
	names, _ := filepath.Glob(filepath.Join(dispatch.JobLogDir(r.o.Session), "*-"+info.Bridge+"-decisions.log"))
	written := map[string]time.Time{}
	for _, name := range names {
		if stat, err := os.Stat(name); err == nil {
			written[name] = stat.ModTime()
		}
	}
	slices.SortFunc(names, func(a, b string) int { return written[b].Compare(written[a]) })
	mark := core.StopMark(info.PID)
	for _, name := range names[:min(len(names), 5)] {
		f, err := os.Open(name)
		if err != nil {
			continue
		}
		var tail [4096]byte
		size, _ := f.Seek(0, io.SeekEnd)
		n, _ := f.ReadAt(tail[:], max(0, size-int64(len(tail))))
		f.Close()
		lines := strings.Split(string(tail[:n]), "\n")
		for _, line := range slices.Backward(lines) {
			if _, text, ok := strings.Cut(line, mark); ok && slices.Contains(core.StopPhases, core.StopPhase(text)) {
				return text
			}
		}
	}
	return ""
}

func sameExecutablePath(actual, recorded string) bool {
	if actual == recorded {
		return true
	}
	norm := func(p string) string {
		if r, err := filepath.EvalSymlinks(p); err == nil && r != "" {
			return r
		}
		return filepath.Clean(p)
	}
	return norm(actual) == norm(recorded)
}
