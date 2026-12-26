package core

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/kazuph/ikesu/internal/childenv"
)

const (
	ensureDebounce = 30 * time.Second
	ensureLockTTL  = 60 * time.Second
)

// DaemonInfo is written to <stateDir>/daemon.json so CLI/upgrade tooling can verify ownership.
type DaemonInfo struct {
	PID        int    `json:"pid"`
	Bridge     string `json:"bridge,omitempty"`
	Version    string `json:"version,omitempty"`
	Executable string `json:"executable,omitempty"`
	StateDir   string `json:"stateDir"`
	Owner      string `json:"owner,omitempty"`
	Root       string `json:"root,omitempty"`
	Started    int64  `json:"started,omitempty"`
	Script     string `json:"script,omitempty"`
	Node       string `json:"node,omitempty"`
}

// ResolvedExecutable returns the symlink-resolved path of the running ikesu binary.
func ResolvedExecutable() string {
	exe, err := os.Executable()
	if err != nil || exe == "" {
		return "ikesu"
	}
	if resolved, err := filepath.EvalSymlinks(exe); err == nil && resolved != "" {
		return resolved
	}
	return exe
}

// DaemonJSONPath returns the daemon metadata file path under stateDir.
func DaemonJSONPath(stateDir string) string {
	return filepath.Join(stateDir, "daemon.json")
}

// ReadDaemonInfo reads daemon.json without following symlinks when present.
func ReadDaemonInfo(stateDir string) (DaemonInfo, bool, error) {
	path := DaemonJSONPath(stateDir)
	fd, err := unix.Open(path, unix.O_RDONLY|unix.O_NOFOLLOW, 0)
	if err != nil {
		if errors.Is(err, unix.ENOENT) {
			return DaemonInfo{}, false, nil
		}
		return DaemonInfo{}, false, err
	}
	f := os.NewFile(uintptr(fd), path)
	defer f.Close()
	data, err := readBoundedFile(f, 64*1024)
	if err != nil {
		return DaemonInfo{}, false, err
	}
	var info DaemonInfo
	if err := json.Unmarshal(data, &info); err != nil {
		return DaemonInfo{}, false, err
	}
	return info, true, nil
}

// WriteDaemonInfo writes daemon.json atomically with 0600 permissions.
func WriteDaemonInfo(stateDir string, info DaemonInfo) error {
	return WriteAtomicJSON(DaemonJSONPath(stateDir), info)
}

// WriteAtomicJSON writes JSON atomically (0600 temp + fsync + rename) creating parent dirs with 0700.
func WriteAtomicJSON(target string, value any) error {
	if err := os.MkdirAll(filepath.Dir(target), 0700); err != nil {
		return err
	}
	data, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return err
	}
	var randBytes [8]byte
	if _, err := rand.Read(randBytes[:]); err != nil {
		return err
	}
	tmp := filepath.Join(filepath.Dir(target), fmt.Sprintf(".%s-%s", filepath.Base(target), hex.EncodeToString(randBytes[:])))
	fd, err := unix.Open(tmp, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW, 0600)
	if err != nil {
		return err
	}
	f := os.NewFile(uintptr(fd), tmp)
	ok := false
	defer func() {
		if !ok {
			_ = os.Remove(tmp)
		}
	}()
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmp, target); err != nil {
		return err
	}
	ok = true
	return nil
}

// StopPhase is what a stopping bridge waits for next. An error can show it:
// it is one of a few fixed texts.
type StopPhase string

const (
	StopViews   StopPhase = "画面の表示の監視が終わるのを待ちます"
	StopWatch   StopPhase = "decision watch と送信が終わるのを待ちます"
	StopRich    StopPhase = "添付の後片付けを待ちます"
	StopPanel   StopPhase = "パネルが終わるのを待ちます"
	StopRelay   StopPhase = "中継と decision watch が終わるのを待ちます"
	StopReached StopPhase = "終わりました"
)

var StopPhases = []StopPhase{StopViews, StopWatch, StopRich, StopPanel, StopRelay, StopReached}

// StopMark comes before the phase in the log and names the process.
func StopMark(pid int) string { return fmt.Sprintf("停止 (pid %d): ", pid) }

// LogStop logs what a stopping bridge waits for next.
func LogStop(log func(string), phase StopPhase) { log(StopMark(os.Getpid()) + string(phase)) }

// ErrLockHeld indicates that another process already holds a bridge lock.
var ErrLockHeld = errors.New("bridge lock already held")

// AcquireNamedLock holds an exclusive non-blocking flock on <stateDir>/<fileName>.
func AcquireNamedLock(stateDir, fileName string) (func(), error) {
	if err := os.MkdirAll(stateDir, 0700); err != nil {
		return nil, err
	}
	lockPath := filepath.Join(stateDir, fileName)
	fd, err := unix.Open(lockPath, unix.O_RDWR|unix.O_CREAT|unix.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, err
	}
	f := os.NewFile(uintptr(fd), lockPath)
	if err := unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		_ = f.Close()
		if errors.Is(err, unix.EWOULDBLOCK) || errors.Is(err, unix.EAGAIN) {
			return nil, ErrLockHeld
		}
		return nil, err
	}
	return func() {
		_ = unix.Flock(int(f.Fd()), unix.LOCK_UN)
		_ = f.Close()
	}, nil
}

// AcquireDaemonLock holds an exclusive non-blocking flock on <stateDir>/daemon.lock.
func AcquireDaemonLock(stateDir string) (func(), error) {
	return AcquireNamedLock(stateDir, "daemon.lock")
}

// LockHeld reports whether <stateDir>/daemon.lock is currently held by another process.
func LockHeld(stateDir string) bool {
	held, err := LockState(stateDir)
	return err == nil && held
}

// LockState is LockHeld for callers that must not take a lock they cannot
// look at for a free one.
func LockState(stateDir string) (held bool, err error) {
	lockPath := filepath.Join(stateDir, "daemon.lock")
	fd, err := unix.Open(lockPath, unix.O_RDWR|unix.O_NOFOLLOW, 0600)
	if errors.Is(err, unix.ENOENT) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	f := os.NewFile(uintptr(fd), lockPath)
	defer f.Close()
	if err := unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		if errors.Is(err, unix.EWOULDBLOCK) || errors.Is(err, unix.EAGAIN) {
			return true, nil
		}
		return false, err
	}
	_ = unix.Flock(int(f.Fd()), unix.LOCK_UN)
	return false, nil
}

// ProcessAlive reports whether pid exists on the local host.
func ProcessAlive(pid int) bool {
	if pid <= 1 {
		return false
	}
	err := syscall.Kill(pid, 0)
	return err == nil || errors.Is(err, syscall.EPERM)
}

// OwnerAlive checks daemon.json and whether the recorded PID is alive and still owns the state lock.
func OwnerAlive(stateDir string) (DaemonInfo, bool) {
	info, ok, err := ReadDaemonInfo(stateDir)
	if err != nil || !ok || !ProcessAlive(info.PID) {
		return info, false
	}
	return info, LockHeld(stateDir)
}

// EnsureOptions configures EnsureDaemon.
type EnsureOptions struct {
	BridgeName string
	Label      string
	IkesuBin   string
	ConfigDir  string
	StateDir   string
	Env        []string
	ExtraEnv   []string
	Getenv     func(string) string
	Log        func(string)
}

type startingRecord struct {
	Started int64 `json:"started"`
}

// EnsureDaemon starts "<ikesuBin> bridge <BridgeName> run" via `ikesu run --label <Label>` if not running.
func EnsureDaemon(opts EnsureOptions) error {
	if opts.Log == nil {
		opts.Log = func(string) {}
	}
	if opts.Getenv == nil {
		opts.Getenv = os.Getenv
	}
	if opts.Label == "" {
		opts.Label = opts.BridgeName
	}
	if err := os.MkdirAll(opts.StateDir, 0700); err != nil {
		return err
	}
	lockDir := filepath.Join(opts.StateDir, "ensure.lock")
	if err := os.Mkdir(lockDir, 0700); err != nil {
		if !errors.Is(err, os.ErrExist) {
			return err
		}
		if info, statErr := os.Stat(lockDir); statErr == nil && time.Since(info.ModTime()) <= ensureLockTTL {
			return nil
		}
		_ = os.Remove(lockDir)
		if err := os.Mkdir(lockDir, 0700); err != nil {
			if errors.Is(err, os.ErrExist) {
				return nil
			}
			return err
		}
	}
	defer func() { _ = os.Remove(lockDir) }()

	if info, alive := OwnerAlive(opts.StateDir); alive {
		if info.StateDir == "" {
			return nil
		}
		realState, err := filepath.EvalSymlinks(opts.StateDir)
		if err == nil && info.StateDir != realState {
			opts.Log("稼働中プロセスの所有先が異なるため起動しません")
		}
		return nil
	}

	startingPath := filepath.Join(opts.StateDir, "starting.json")
	if raw, err := os.ReadFile(startingPath); err == nil {
		var rec startingRecord
		if json.Unmarshal(raw, &rec) == nil && time.Since(time.UnixMilli(rec.Started)) < ensureDebounce {
			return nil
		}
	}

	ikesuBin := opts.IkesuBin
	if ikesuBin == "" {
		var err error
		ikesuBin, err = os.Executable()
		if err != nil {
			ikesuBin = "ikesu"
		}
	}

	envArgs := make([]string, 0, 14+len(opts.ExtraEnv))
	for _, key := range []string{"HOME", "PATH", "IKESU_SOCKET_PATH", "IKESU_SOCKET_PATH_EXPLICIT", "IKESU_CONFIG_PATH", "IKESU_BIN_PATH"} {
		if v := opts.Getenv(key); v != "" {
			envArgs = append(envArgs, key+"="+v)
		}
	}
	if opts.Getenv("IKESU_SOCKET_PATH") != "" {
		envArgs = append(envArgs, "IKESU_SOCKET_EXPLICIT=1")
	}
	if opts.ConfigDir != "" {
		envArgs = append(envArgs, "IKESU_PLUGIN_CONFIG_DIR="+opts.ConfigDir)
	}
	envArgs = append(envArgs, "IKESU_PLUGIN_STATE_DIR="+opts.StateDir)
	for _, entry := range opts.ExtraEnv {
		if entry != "" {
			envArgs = append(envArgs, entry)
		}
	}

	args := []string{"run"}
	if paneID := opts.Getenv("IKESU_PANE_ID"); paneID != "" {
		args = append(args, "--caller", paneID)
	}
	cwd := opts.ConfigDir
	if cwd == "" {
		cwd = opts.StateDir
	}
	args = append(args,
		"--label", opts.Label,
		"--cwd", cwd,
		"--completion", "none",
		"--", "env",
	)
	args = append(args, envArgs...)
	args = append(args, ikesuBin, "bridge", opts.BridgeName, "run")

	var cmd *exec.Cmd
	if len(opts.Env) > 0 {
		cmd = exec.Command(ikesuBin, args...)
		cmd.Env = opts.Env
	} else {
		cmd = childenv.Command(ikesuBin, args...)
	}
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("ikesu run 失敗: %w (%s)", err, strings.TrimSpace(string(out)))
	}
	_ = WriteAtomicJSON(startingPath, startingRecord{Started: time.Now().UnixMilli()})
	return nil
}
