package session

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/detect"
	"github.com/kazuph/ikesu/internal/platform"
)

// ClaudeEvidence says what a Claude session id was found by.
type ClaudeEvidence int

const (
	// ClaudeUndetermined: nothing says which session the process is in.
	ClaudeUndetermined ClaudeEvidence = iota
	// ClaudeUnreadable: the process has a record of its own, but it does not
	// give one usable id now (it may be being replaced).
	ClaudeUnreadable
	// ClaudeGuessed: the only conversation in the folder that began near the
	// start of the process, and no other live process is known to be in it.
	ClaudeGuessed
	// ClaudeRecorded: Claude's own record of this very process.
	ClaudeRecorded
)

// ObserveClaudeSession finds the session of the Claude process in job. The id
// is empty unless the evidence is ClaudeGuessed or ClaudeRecorded.
func ObserveClaudeSession(cwd string, start time.Time, job platform.ForegroundJob, environment []string) (string, ClaudeEvidence) {
	root := claudeRoot(environment)
	if id, evidence := observeClaudeRuntime(root, cwd, start, job); evidence != ClaudeUndetermined {
		return id, evidence
	}
	id, ok := observeClaudeRoot(root, cwd, start)
	if !ok || claudeRunsElsewhere(root, id, job, true) {
		return "", ClaudeUndetermined
	}
	// A resumed conversation began long ago: the one that began near this start
	// is of someone else.
	if resumed, ok := ObserveCmdline(job); ok && resumed != id {
		return "", ClaudeUndetermined
	}
	return id, ClaudeGuessed
}

// RecordedClaudeSession only reads Claude's own record of the process.
func RecordedClaudeSession(cwd string, start time.Time, job platform.ForegroundJob, environment []string) (string, ClaudeEvidence) {
	return observeClaudeRuntime(claudeRoot(environment), cwd, start, job)
}

// ClaudeSessionRunsElsewhere reports whether a live Claude process outside job
// records that it is in the session.
func ClaudeSessionRunsElsewhere(id string, job platform.ForegroundJob, environment []string) bool {
	return claudeRunsElsewhere(claudeRoot(environment), id, job, false)
}

// ClaudeRuns reports whether a process of job is Claude itself, not only a
// shell or an editor in a pane where Claude was.
func ClaudeRuns(job platform.ForegroundJob) bool {
	return slices.ContainsFunc(job.Processes, func(p platform.ForegroundProcess) bool {
		argv0 := ""
		if len(p.Argv) > 0 {
			argv0 = p.Argv[0]
		}
		return detect.Identify(p.Name, argv0) == "claude"
	})
}

func claudeRoot(environment []string) string {
	root, home := "", ""
	for _, kv := range environment {
		switch key, value, _ := strings.Cut(kv, "="); key {
		case "CLAUDE_CONFIG_DIR":
			root = value
		case "HOME":
			home = value
		}
	}
	if root != "" {
		return root
	}
	if home == "" {
		home, _ = os.UserHomeDir()
	}
	return filepath.Join(home, ".claude")
}

type claudeRecord struct {
	PID     int    `json:"pid"`
	ID      string `json:"sessionId"`
	Cwd     string `json:"cwd"`
	Started int64  `json:"startedAt"`
}

// of reports whether the record is about the process pid that began at start,
// not about an earlier process with the same number.
func (r claudeRecord) of(pid int, start time.Time) bool {
	return r.PID == pid && r.Started > 0 && absDur(time.UnixMilli(r.Started).Sub(start)) <= sessionFileWindow
}

// Claude publishes a pid-bound runtime record before a conversation has its
// first project transcript. Only the live foreground pid can supply this id.
func observeClaudeRuntime(root, cwd string, start time.Time, job platform.ForegroundJob) (string, ClaudeEvidence) {
	found, unreadable := "", false
	for _, process := range job.Processes {
		if process.PID <= 0 {
			continue
		}
		data, err := os.ReadFile(filepath.Join(root, "sessions", strconv.Itoa(process.PID)+".json"))
		if err != nil {
			unreadable = unreadable || !os.IsNotExist(err)
			continue
		}
		var record claudeRecord
		if json.Unmarshal(data, &record) != nil {
			unreadable = true
			continue
		}
		if !record.of(process.PID, start) {
			continue
		}
		if record.Cwd != cwd || !SafeSessionID(record.ID) || found != "" && found != record.ID {
			unreadable = true
			continue
		}
		found = record.ID
	}
	switch {
	case unreadable:
		return "", ClaudeUnreadable
	case found != "":
		return found, ClaudeRecorded
	}
	return "", ClaudeUndetermined
}

// claudeRunsElsewhere looks for another live process in the session. With
// orUnreadable one whose record cannot be read counts: it may be in it.
func claudeRunsElsewhere(root, id string, job platform.ForegroundJob, orUnreadable bool) bool {
	dir := filepath.Join(root, "sessions")
	entries, err := os.ReadDir(dir)
	if err != nil {
		return orUnreadable && !os.IsNotExist(err)
	}
	for _, entry := range entries {
		name, isRecord := strings.CutSuffix(entry.Name(), ".json")
		pid, err := strconv.Atoi(name)
		if !isRecord || err != nil || slices.ContainsFunc(job.Processes, func(p platform.ForegroundProcess) bool { return p.PID == pid }) {
			continue
		}
		var record claudeRecord
		data, err := os.ReadFile(filepath.Join(dir, entry.Name()))
		if os.IsNotExist(err) {
			continue
		}
		readable := err == nil && json.Unmarshal(data, &record) == nil
		if readable && record.ID != id {
			continue
		}
		if start, live := platform.ProcStart(pid); live && (!readable && orUnreadable || readable && record.of(pid, start)) {
			return true
		}
	}
	return false
}
