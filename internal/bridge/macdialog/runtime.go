package macdialog

import (
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"time"

	"github.com/kazuph/ikesu/internal/bridge/core"
)

func randomUUIDv4() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16]), nil
}

// hostIdleRetire is how long the panel process stays without a window.
const hostIdleRetire = 5 * time.Second

// Run starts the long-running macOS dialog bridge daemon until ctx is cancelled or fatal error.
func Run(ctx context.Context, cfg Config, logFn func(string)) error {
	if runtime.GOOS != "darwin" {
		return errors.New("mac-dialog bridge は macOS 専用です")
	}
	if logFn == nil {
		logFn = func(msg string) { fmt.Fprintf(os.Stderr, "[mac-dialog-decisions] %s\n", msg) }
	}
	if !cfg.Enabled {
		logFn("設定で無効化されています (enabled=false)")
		return nil
	}

	nativeBin, appRoot, _, err := ResolveNativeDialog(ctx, cfg, logFn)
	if err != nil {
		return err
	}

	if err := os.MkdirAll(cfg.StateDir, 0700); err != nil {
		return err
	}
	unlockDaemon, err := core.AcquireDaemonLock(cfg.StateDir)
	if errors.Is(err, core.ErrLockHeld) {
		logFn("同じstateのデーモンは起動済みです")
		return nil
	}
	if err != nil {
		return err
	}
	defer unlockDaemon()

	unlockRun, err := core.AcquireNamedLock(cfg.StateDir, "run.lock")
	if errors.Is(err, core.ErrLockHeld) {
		logFn("同じstateのデーモンは起動済みです")
		return nil
	}
	if err != nil {
		return err
	}
	defer unlockRun()

	ownerToken, err := randomUUIDv4()
	if err != nil {
		return err
	}
	cfg.Owner = ownerToken
	if appRoot != "" {
		cfg.Root = appRoot
	} else {
		cfg.Root = cfg.ConfigDir
	}

	realStateDir, err := filepath.EvalSymlinks(cfg.StateDir)
	if err != nil {
		realStateDir = cfg.StateDir
	}
	exePath := core.ResolvedExecutable()

	if err := core.WriteDaemonInfo(cfg.StateDir, core.DaemonInfo{
		PID:        os.Getpid(),
		Bridge:     "mac-dialog",
		Version:    cfg.Version,
		Executable: exePath,
		StateDir:   realStateDir,
		Owner:      cfg.Owner,
		Root:       cfg.Root,
		Started:    time.Now().UnixMilli(),
	}); err != nil {
		return err
	}
	defer func() {
		if info, ok, _ := core.ReadDaemonInfo(cfg.StateDir); ok && info.PID == os.Getpid() && info.Owner == cfg.Owner {
			_ = os.Remove(core.DaemonJSONPath(cfg.StateDir))
		}
	}()

	specDir := filepath.Join(cfg.StateDir, "dialogs")
	_ = os.RemoveAll(specDir)

	var host *NativeDialogHost
	if len(cfg.HelperCmd) == 0 {
		host = NewNativeDialogHost(nativeBin, specDir, logFn)
		host.IdleRetire = hostIdleRetire
		host.Resolve = func() (string, error) {
			binary, _, _, err := ResolveNativeDialog(ctx, cfg, logFn)
			return binary, err
		}
	}

	rich := core.NewRichService(cfg.PluginID, cfg.IkesuBin, cfg.StateDir, logFn)
	if nativeBin != "" {
		rich.ImageValidator = func(vctx context.Context, filePath string) error {
			return ValidateImageInfo(vctx, nativeBin, filePath)
		}
	}

	fatalCh := make(chan error, 1)
	statePath := filepath.Join(cfg.StateDir, "daemon-state.json")

	d := NewDaemon(DaemonOptions{
		Config:      cfg,
		ClientViews: coreClientViewSource{cv: core.NewClientViews(nil)},
		Rich:        rich,
		SpawnDialog: func(specPath string, _ core.DialogSpec) (DialogHandle, error) {
			if host != nil {
				return host.Open(specPath)
			}
			return SpawnHelperDialog(cfg.HelperCmd, specPath, logFn), nil
		},
		ReplaceUnregistered: func(reason string) bool {
			return requestReplacement(cfg.IkesuBin, cfg.StateDir, reason, logFn)
		},
		OnFatal: func(err error) {
			select {
			case fatalCh <- err:
			default:
			}
		},
		OnStateChange: func(st DaemonState) {
			if err := core.WriteAtomicJSON(statePath, st); err != nil {
				logFn(fmt.Sprintf("状態の保存に失敗: %v", err))
			}
		},
		Log: logFn,
	})

	if err := d.Start(ctx); err != nil {
		return err
	}
	logFn("watch 開始 (ikesu decision watch --all-machines)")
	// A bridge the server did not start cannot send approvals; have it
	// replaced before the person answers anything.
	go func() {
		select {
		case <-ctx.Done():
			return
		case <-time.After(2 * time.Second):
		}
		if registered, ok := bridgeRegistered(ctx, os.Getenv("IKESU_SOCKET_PATH"), os.Getpid()); ok && !registered {
			requestReplacement(cfg.IkesuBin, cfg.StateDir, "このブリッジはサーバーが起動したものでないため、承認を送れません", logFn)
		}
	}()

	var runErr error
	select {
	case <-ctx.Done():
	case err := <-fatalCh:
		runErr = err
	}

	d.Stop()
	if host != nil {
		core.LogStop(logFn, core.StopPanel)
		host.Stop()
	}
	core.LogStop(logFn, core.StopReached)
	return runErr
}
