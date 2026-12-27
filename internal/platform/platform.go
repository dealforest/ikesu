// Package platform collects the OS-specific bits ikesu needs: foreground
// process of a PTY, process names, argv, cwd, and input flushing.
// Everything else in the codebase stays platform-neutral.
package platform

import (
	"github.com/kazuph/ikesu/internal/childenv"
	"strconv"
	"strings"
	"time"
)

// ForegroundPID returns the process-group leader pid of the process in the
// foreground of the terminal behind fd (a PTY master), or 0 on failure.
func ForegroundPID(fd int) int { return foregroundPID(fd) }

// ProcName returns the short process name (comm) of pid.
func ProcName(pid int) string { return procName(pid) }

// ProcArgs returns the argv of pid, best effort.
func ProcArgs(pid int) []string { return procArgs(pid) }

// ProcEnviron returns the environment pid was started with, or nil when the
// system does not show it.
func ProcEnviron(pid int) []string { return procEnviron(pid) }

// ProcCwd returns the current working directory of pid, best effort.
func ProcCwd(pid int) string { return procCwd(pid) }

// FlushInput discards pending terminal input on fd.
func FlushInput(fd int) error { return flushInput(fd) }

// LineEditing reports whether the terminal behind fd (a PTY master) is out
// of canonical mode: a program such as a shell's line editor (zle, readline)
// reads keys one by one instead of the kernel collecting whole lines.
func LineEditing(fd int) bool { return lineEditing(fd) }

// ForegroundProcess describes one member of a foreground process group.
type ForegroundProcess struct {
	PID     int
	Name    string   // comm / short executable name
	Argv    []string // argv, best effort; Argv[0] is argv0
	Cmdline string   // argv joined with spaces, best effort
}

// ForegroundJob is the set of processes in the terminal's foreground
// process group. Incomplete is true when the group could not be enumerated
// in full or a live member could not be inspected by name, so Processes may
// omit a running process.
type ForegroundJob struct {
	ProcessGroupID int
	Sudo           bool
	Incomplete     bool
	Processes      []ForegroundProcess
}

// ForegroundJobOf returns the foreground process group of the terminal
// behind fd (a PTY master), or an empty job on failure.
func ForegroundJobOf(fd int) ForegroundJob { return foregroundJob(fd) }

type foregroundProbe struct {
	list func(pgid int) ([]int, bool)
	pgrp func(pid int) (pgid int, gone bool, err error)
	name func(pid int) (string, error)
	args func(pid int) []string
	sudo func(pgid int) bool
}

func foregroundJobWith(pgid int, probe foregroundProbe) ForegroundJob {
	if pgid <= 0 {
		return ForegroundJob{}
	}
	job := ForegroundJob{ProcessGroupID: pgid, Sudo: probe.sudo(pgid)}
	pids, ok := probe.list(pgid)
	if !ok {
		job.Incomplete = true
		return job
	}
	checked := 0
	for _, pid := range pids {
		if pid <= 0 {
			continue
		}
		checked++
		// Re-validate membership; the pid may have been reused or moved
		// between the listing and this check.
		g, gone, err := probe.pgrp(pid)
		if err != nil {
			if !gone {
				job.Incomplete = true
			}
			continue
		}
		if g != pgid {
			continue
		}
		name, err := probe.name(pid)
		if err != nil || name == "" {
			// Confirm whether the process ended or left the group meanwhile.
			// If it is still in pgid (or membership cannot be confirmed as gone),
			// a live member was omitted from Processes.
			if g2, gone2, err2 := probe.pgrp(pid); err2 != nil && !gone2 || err2 == nil && g2 == pgid {
				job.Incomplete = true
			}
			continue
		}
		argv := probe.args(pid)
		// Re-confirm membership after reading name/argv so a process that
		// exited or moved to another group mid-read is not included.
		if g2, gone2, err2 := probe.pgrp(pid); err2 != nil {
			if !gone2 {
				job.Incomplete = true
			}
			continue
		} else if g2 != pgid {
			continue
		}
		job.Sudo = job.Sudo || name == "sudo"
		job.Processes = append(job.Processes, ForegroundProcess{
			PID:     pid,
			Name:    name,
			Argv:    argv,
			Cmdline: strings.Join(argv, " "),
		})
	}
	if checked == 0 {
		if g, gone, err := probe.pgrp(pgid); err != nil && !gone || err == nil && g == pgid {
			job.Incomplete = true
		}
	}
	return job
}

// PPID returns the parent pid of pid, or 0 when unknown. Implemented via
// `ps` so it works on both darwin and linux without extra plumbing; this is
// called a handful of times per pane.current request, not in hot loops.
func PPID(pid int) int {
	out, err := childenv.Command("ps", "-o", "ppid=", "-p", strconv.Itoa(pid)).Output()
	if err != nil {
		return 0
	}
	n, _ := strconv.Atoi(strings.TrimSpace(string(out)))
	return n
}

// ProcStart returns the start time of pid, best effort, via `ps etimes`.
// Used by the session-file observer to correlate a freshly created agent
// session file with the process that started it.
// ProcessIdentity returns pid's start time at the platform's full precision
// as an opaque string. Two processes that ever held the same pid differ, so a
// recorded identity proves a later signal still targets the same process.
func ProcessIdentity(pid int) (string, bool) {
	if pid <= 0 {
		return "", false
	}
	return processIdentity(pid)
}

func ProcStart(pid int) (time.Time, bool) {
	// macOS は sysctl で読む。ps を起動すると、ペインの観察のたびにプロセスを作り、サーバーの CPU を食っていた
	// （2026-11-17 の CPU プロファイルで ps の起動と環境の掃除が約2割）。
	return procStartTime(pid)
}

// ProcSession reports the session id of pid and whether it has a controlling
// terminal. ok is false when either cannot be read; callers that use it for
// authorization must treat that as "unknown", never as "outside".
func ProcSession(pid int) (sid int, hasTTY bool, ok bool) { return procSession(pid) }

// LiveSessions reports which of sids still have a live (non-zombie) member
// process. ok is false when the process table cannot be read; callers that use
// it for authorization must then keep treating every sid as live.
func LiveSessions(sids map[int]bool) (live map[int]bool, ok bool) {
	if len(sids) == 0 {
		return map[int]bool{}, true
	}
	return liveSessions(sids)
}
