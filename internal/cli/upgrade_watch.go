package cli

import (
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/childenv"
	"github.com/kazuph/ikesu/internal/monitor"
	"github.com/kazuph/ikesu/internal/platform"
)

type decisionWatchProcess struct {
	id      monitor.Identity
	parent  int
	argv    []string
	version string
	path    string
}

func isDecisionWatch(args []string) bool {
	if len(args) == 0 || filepath.Base(args[0]) != "ikesu" {
		return false
	}
	args = args[1:]
	for len(args) > 0 {
		switch {
		case args[0] == "--session" && len(args) >= 2:
			args = args[2:]
		case strings.HasPrefix(args[0], "--session="):
			args = args[1:]
		default:
			return len(args) >= 2 && args[0] == "decision" && args[1] == "watch"
		}
	}
	return false
}

func decisionWatchProcesses(ctx context.Context, releases string) ([]decisionWatchProcess, error) {
	cmd := childenv.CommandContext(ctx, "/bin/ps", "-xww", "-U", strconv.Itoa(os.Getuid()), "-o", "pid=,args=")
	raw, err := cmd.Output()
	if err != nil {
		return nil, err
	}
	var processes []decisionWatchProcess
	for _, line := range strings.Split(string(raw), "\n") {
		pidText, command, _ := strings.Cut(strings.TrimSpace(line), " ")
		if !strings.Contains(command, "decision watch") {
			continue
		}
		pid, err := strconv.Atoi(pidText)
		if err != nil || pid <= 1 {
			continue
		}
		p, err := monitor.LookupProcess(pid)
		if err != nil {
			continue
		}
		argv := platform.ProcArgs(pid)
		if !isDecisionWatch(argv) {
			continue
		}
		exe, err := watchExecutable(ctx, pid, releases)
		if err != nil {
			continue
		}
		relative, err := filepath.Rel(releases, exe)
		version, file, _ := strings.Cut(relative, string(filepath.Separator))
		base, _, _ := strings.Cut(version, "+")
		if err != nil || file != "ikesu" || !releaseVersion.MatchString(base) || monitor.CheckIdentity(p.Identity) != nil {
			continue
		}
		processes = append(processes, decisionWatchProcess{p.Identity, p.Parent, argv, base, exe})
	}
	return processes, nil
}

func restartDecisionWatches(home, version string, out, warnings io.Writer) {
	releases, err := filepath.EvalSymlinks(filepath.Join(home, ".local", "lib", "ikesu", "releases"))
	if err != nil {
		fmt.Fprintf(warnings, "warning: cannot locate decision watch releases: %v\n", err)
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	initial, err := decisionWatchProcesses(ctx, releases)
	cancel()
	if err != nil {
		fmt.Fprintf(warnings, "warning: cannot list decision watch processes: %v\n", err)
		return
	}
	seen := map[monitor.Identity]bool{}
	var waiting []decisionWatchProcess
	for _, p := range initial {
		seen[p.id] = true
		if p.version == version {
			continue
		}
		if err := terminateDecisionWatch(p); err != nil {
			fmt.Fprintf(warnings, "warning: decision watch PID %d (%s): %v\n", p.id.PID, p.version, err)
			continue
		}
		fmt.Fprintf(out, "decision watch stopped: PID %d (%s)\n", p.id.PID, p.version)
		waiting = append(waiting, p)
	}
	if len(waiting) == 0 {
		return
	}
	ctx, cancel = context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	tick := time.NewTicker(200 * time.Millisecond)
	defer tick.Stop()
	for len(waiting) != 0 && ctx.Err() == nil {
		current, _ := decisionWatchProcesses(ctx, releases)
		waiting = slices.DeleteFunc(waiting, func(old decisionWatchProcess) bool {
			for _, p := range current {
				if !seen[p.id] && p.parent == old.parent && p.version == version && slices.Equal(p.argv[1:], old.argv[1:]) {
					seen[p.id] = true
					fmt.Fprintf(out, "decision watch restarted: PID %d -> %d (%s)\n", old.id.PID, p.id.PID, version)
					return true
				}
			}
			return false
		})
		if len(waiting) == 0 {
			return
		}
		select {
		case <-ctx.Done():
		case <-tick.C:
		}
	}
	for _, p := range waiting {
		fmt.Fprintf(warnings, "warning: restart not observed for decision watch PID %d (%s)\n", p.id.PID, p.version)
	}
}

func (p decisionWatchProcess) recheck() error {
	if !slices.Equal(platform.ProcArgs(p.id.PID), p.argv) {
		return fmt.Errorf("decision watch arguments changed")
	}
	return monitor.CheckTarget(monitor.Target{Identity: p.id, Path: p.path})
}
