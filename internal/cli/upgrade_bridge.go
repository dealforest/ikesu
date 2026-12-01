package cli

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/kazuph/ikesu/internal/bridge/core"
	"github.com/kazuph/ikesu/internal/childenv"
	"github.com/kazuph/ikesu/internal/monitor"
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

func restartUpgradedBridges(home, targetBin, targetVersion string, out, warnings io.Writer) {
	if targetBin == "" || targetVersion == "" {
		return
	}
	bridges := findOutdatedGoBridges(home, targetVersion, warnings)
	for _, b := range bridges {
		beforeVer := b.Info.Version
		if beforeVer == "" {
			beforeVer = "unknown"
		}
		if b.Info.Executable != "" {
			exe, err := monitor.Executable(b.Info.PID)
			if err != nil || !sameExecutablePath(exe, b.Info.Executable) {
				fmt.Fprintf(warnings, "warning: skipping %s bridge PID %d: executable mismatch (%v)\n", b.Info.Bridge, b.Info.PID, exe)
				continue
			}
		}
		if err := syscall.Kill(b.Info.PID, syscall.SIGTERM); err != nil && err != syscall.ESRCH {
			fmt.Fprintf(warnings, "warning: could not stop %s bridge PID %d (%s): %v\n", b.Info.Bridge, b.Info.PID, beforeVer, err)
			continue
		}
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			if !core.ProcessAlive(b.Info.PID) || !core.LockHeld(b.PluginDir) {
				break
			}
			time.Sleep(100 * time.Millisecond)
		}
		if core.ProcessAlive(b.Info.PID) && core.LockHeld(b.PluginDir) {
			fmt.Fprintf(warnings, "warning: %s bridge PID %d (%s) did not stop in time\n", b.Info.Bridge, b.Info.PID, beforeVer)
			continue
		}
		// Clear ensure debounce marker before restarting into the new release.
		_ = os.Remove(filepath.Join(b.PluginDir, "starting.json"))
		cmd := childenv.Command(targetBin, "bridge", b.Info.Bridge, "ensure")
		if msg, err := cmd.CombinedOutput(); err != nil {
			fmt.Fprintf(warnings, "warning: failed to restart %s bridge: %v (%s)\n", b.Info.Bridge, err, strings.TrimSpace(string(msg)))
			continue
		}
		fmt.Fprintf(out, "bridge %s: %s -> %s\n", b.Info.Bridge, beforeVer, targetVersion)
	}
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
