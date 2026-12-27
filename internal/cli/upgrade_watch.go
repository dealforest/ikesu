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

	"golang.org/x/sys/unix"

	"github.com/kazuph/ikesu/internal/childenv"
	"github.com/kazuph/ikesu/internal/guard"
	"github.com/kazuph/ikesu/internal/monitor"
	"github.com/kazuph/ikesu/internal/platform"
)

const decisionWatchUpgradeInterval = 2 * time.Second

type decisionWatchProcess struct {
	id      monitor.Identity
	parent  int
	argv    []string
	version string
}

type decisionWatchScan struct {
	releases  string
	processes []decisionWatchProcess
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

func retainedWatchVersion(releases, executable string) string {
	relative, err := filepath.Rel(releases, executable)
	version, file, _ := strings.Cut(relative, string(filepath.Separator))
	base, _, _ := strings.Cut(version, "+")
	if err != nil || file != "ikesu" || !releaseVersion.MatchString(base) {
		return ""
	}
	return base
}

func watchCanSelfExit(version string) bool {
	if !releaseVersion.MatchString(version) {
		return false
	}
	base := strings.Split("0.4.211", ".")
	for i, part := range strings.Split(version, ".") {
		if len(part) != len(base[i]) {
			return len(part) > len(base[i])
		}
		if part != base[i] {
			return part > base[i]
		}
	}
	return false
}

func decisionWatchProcesses(ctx context.Context, releases string) ([]decisionWatchProcess, []int, error) {
	cmd := childenv.CommandContext(ctx, "/bin/ps", "-xww", "-U", strconv.Itoa(os.Getuid()), "-o", "pid=,args=")
	raw, err := cmd.Output()
	if err != nil {
		if ctx.Err() != nil {
			err = ctx.Err()
		}
		return nil, nil, err
	}
	var candidates []decisionWatchProcess
	var unreadable []int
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
		if len(argv) == 0 && monitor.CheckIdentity(p.Identity) == nil {
			unreadable = append(unreadable, pid)
		}
		if isDecisionWatch(argv) {
			candidates = append(candidates, decisionWatchProcess{id: p.Identity, parent: p.Parent, argv: argv})
		}
	}
	processes, unknown := inspectDecisionWatches(ctx, releases, candidates, watchExecutable, monitor.CheckIdentity)
	return processes, append(unreadable, unknown...), ctx.Err()
}

func inspectDecisionWatches(ctx context.Context, releases string, candidates []decisionWatchProcess, executable func(context.Context, int, string) (string, error), check func(monitor.Identity) error) ([]decisionWatchProcess, []int) {
	var processes []decisionWatchProcess
	var unknown []int
	for _, p := range candidates {
		if ctx.Err() != nil {
			unknown = append(unknown, p.id.PID)
			continue
		}
		exe, err := executable(ctx, p.id.PID, releases)
		if check(p.id) != nil {
			continue
		}
		if err != nil || ctx.Err() != nil {
			unknown = append(unknown, p.id.PID)
			continue
		}
		p.version = retainedWatchVersion(releases, exe)
		if p.version != "" {
			processes = append(processes, p)
		}
	}
	return processes, unknown
}

func reportUnconfirmedWatches(w io.Writer, unknown []int, err error) {
	if err != nil {
		fmt.Fprintf(w, "warning: decision watch scan incomplete (unconfirmed): %v\n", err)
	}
	for _, pid := range unknown {
		fmt.Fprintf(w, "warning: decision watch PID %d unconfirmed\n", pid)
	}
}

func findDecisionWatches(home string, warnings io.Writer) decisionWatchScan {
	releases, err := filepath.EvalSymlinks(filepath.Join(home, ".local", "lib", "ikesu", "releases"))
	if err != nil {
		reportUnconfirmedWatches(warnings, nil, err)
		return decisionWatchScan{}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	processes, unknown, err := decisionWatchProcesses(ctx, releases)
	reportUnconfirmedWatches(warnings, unknown, err)
	return decisionWatchScan{releases, processes}
}

func observeDecisionWatches(scan decisionWatchScan, version string, out, warnings io.Writer) {
	seen := map[monitor.Identity]bool{}
	var waiting []decisionWatchProcess
	for _, p := range scan.processes {
		seen[p.id] = true
		if p.version == version {
			continue
		}
		if !watchCanSelfExit(p.version) {
			fmt.Fprintf(warnings, "warning: legacy decision watch PID %d (%s); stop it manually so its supervisor starts the new version\n", p.id.PID, p.version)
			continue
		}
		waiting = append(waiting, p)
	}
	if len(waiting) == 0 {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
	defer cancel()
	tick := time.NewTicker(200 * time.Millisecond)
	defer tick.Stop()
	for len(waiting) > 0 && ctx.Err() == nil {
		current, unknown, err := decisionWatchProcesses(ctx, scan.releases)
		if len(unknown) > 0 || err != nil {
			reportUnconfirmedWatches(warnings, unknown, err)
		}
		waiting = slices.DeleteFunc(waiting, func(old decisionWatchProcess) bool {
			if monitor.CheckIdentity(old.id) == nil {
				return false
			}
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
		fmt.Fprintf(warnings, "warning: restart unconfirmed for decision watch PID %d (%s)\n", p.id.PID, p.version)
	}
}

// decisionWatchEntry follows the installed ikesu command for a watch that runs
// executable.
type decisionWatchEntry struct {
	entry, executable, version string
	known                      entryLink // the entry itself as the watch found it; zero if it is newer than the watch
}

// newDecisionWatchEntry is for a watch whose process began at began.
func newDecisionWatchEntry(entry, executable, version string, began time.Time) *decisionWatchEntry {
	known, err := lookAtEntry(entry)
	if err != nil || !known.placed.Before(began) {
		known = entryLink{}
	}
	return &decisionWatchEntry{entry, executable, version, known}
}

// entryLink tells one placing of the entry from another. The time is that of the
// last change of the file itself, which its renaming into place is.
type entryLink struct {
	inode  uint64
	placed time.Time
}

func lookAtEntry(entry string) (entryLink, error) {
	var st unix.Stat_t
	if err := unix.Lstat(entry, &st); err != nil {
		return entryLink{}, err
	}
	return entryLink{st.Ino, time.Unix(st.Ctim.Unix())}, nil
}

func currentDecisionWatchEntry(version string) (*decisionWatchEntry, bool) {
	if !watchCanSelfExit(version) {
		return nil, false
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return nil, false
	}
	executable, err := os.Executable()
	if err != nil {
		return nil, false
	}
	executable, err = filepath.EvalSymlinks(executable)
	if err != nil {
		return nil, false
	}
	releases, err := filepath.EvalSymlinks(filepath.Join(home, ".local", "lib", "ikesu", "releases"))
	if err != nil || retainedWatchVersion(releases, executable) != version {
		return nil, false
	}
	began, ok := platform.ProcStart(os.Getpid())
	if !ok {
		return nil, false
	}
	return newDecisionWatchEntry(filepath.Join(home, ".local", "bin", "ikesu"), executable, version, began), true
}

// changed reports whether the command is another version and was switched since
// the watch began. An upgrade starts the new bridges before it switches the
// command, so their watches first see the old one there. They must not end for
// it: they would be started again and again if the upgrade stopped halfway.
func (w *decisionWatchEntry) changed(ctx context.Context) bool {
	if now, err := lookAtEntry(w.entry); err != nil || now == w.known {
		return false
	}
	target, err := filepath.EvalSymlinks(w.entry)
	if err != nil || target == w.executable || guard.CheckExecutable(target) != nil {
		return false
	}
	ctx, cancel := context.WithTimeout(ctx, decisionWatchUpgradeInterval)
	defer cancel()
	output, err := childenv.CommandContext(ctx, target, "--version").Output()
	if err != nil {
		return false
	}
	version, err := parseUpgradeVersion(strings.TrimSpace(string(output)))
	if err != nil || version == w.version {
		return false
	}
	current, err := filepath.EvalSymlinks(w.entry)
	return err == nil && current == target
}
