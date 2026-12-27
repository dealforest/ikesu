package session

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/detect"
	"github.com/kazuph/ikesu/internal/platform"
)

// The sources of a Claude session id. There is no guess: another pane's
// conversation in the same folder looks just like the pane's own.
const (
	claudeRecordSource  = "observed:file"
	claudeCmdlineSource = "observed:cmdline"
	claudeNoneSource    = "observed:none"
)

// SelectClaudeSession decides what to record for a pane whose foreground job
// began at start. previousID is what is recorded now and same whether that was
// recorded for this very process. Without update the record stays; an update
// without an id says that the session is not known.
func SelectClaudeSession(start time.Time, job platform.ForegroundJob, environment []string, previousID string, same bool) (id, source string, update bool) {
	if job.Incomplete {
		return "", "", false
	}
	recorded, candidates := observeClaudeRuntime(claudeRoot(environment), start, job)
	if recorded != "" {
		// Read each time: Claude writes the record a moment after it starts, and
		// it moves to another session on /clear.
		return recorded, claudeRecordSource, !same || recorded != previousID
	}
	if candidates > 1 || same && previousID != "" {
		return "", "", false
	}
	runs := claudeRuns(job)
	if previousID != "" && !runs {
		return "", "", false // only a shell is left: what ran before can be resumed
	}
	if id, ok := ObserveCmdline(job); ok {
		return id, claudeCmdlineSource, true
	}
	// What is recorded is of the process that ran in the pane before this one.
	return "", claudeNoneSource, previousID != ""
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

// claudeRuns sees through the wrappers (node, a shell script) that the pane's
// own agent detection knows.
func claudeRuns(job platform.ForegroundJob) bool {
	seen := detect.Job{ProcessGroupID: job.ProcessGroupID}
	for _, p := range job.Processes {
		seen.Processes = append(seen.Processes, detect.JobProcess{PID: p.PID, Name: p.Name, Argv: p.Argv, Cmdline: p.Cmdline})
	}
	id, _ := detect.IdentifyJob(seen)
	return id == "claude"
}

// Claude publishes a pid-bound runtime record before a conversation has its
// first project transcript. The pid and the start time together name the
// process, so nothing else is compared: the folder can be renamed while Claude
// runs. A record is left behind when the machine goes down, and the number is
// given out again.
//
// A Claude can start another one (claude -p) in the same job. The leader's own
// record decides; the others count only where the leader is not Claude itself.
func observeClaudeRuntime(root string, start time.Time, job platform.ForegroundJob) (id string, candidates int) {
	if job.Incomplete {
		return "", 0
	}
	found := map[string]bool{}
	for _, process := range job.Processes {
		began, live := start, true
		if process.PID != job.ProcessGroupID {
			began, live = platform.ProcStart(process.PID)
		}
		recorded := ""
		if live {
			recorded = claudeProcessRecord(root, process.PID, began)
		}
		if process.PID == job.ProcessGroupID {
			argv0 := ""
			if len(process.Argv) > 0 {
				argv0 = process.Argv[0]
			}
			if recorded != "" {
				return recorded, 1
			}
			if detect.Identify(process.Name, argv0) == "claude" {
				return "", 0
			}
		}
		if recorded != "" {
			found[recorded] = true
		}
	}
	if len(found) == 1 {
		for id = range found {
			return id, 1
		}
	}
	return "", len(found)
}

// claudeProcessRecord is the session in Claude's record of the process pid that
// began at start.
func claudeProcessRecord(root string, pid int, start time.Time) string {
	data, err := os.ReadFile(filepath.Join(root, "sessions", strconv.Itoa(pid)+".json"))
	if err != nil {
		return ""
	}
	var record struct {
		PID     int    `json:"pid"`
		ID      string `json:"sessionId"`
		Started int64  `json:"startedAt"`
	}
	if json.Unmarshal(data, &record) != nil || record.PID != pid || !SafeSessionID(record.ID) || record.Started <= 0 || absDur(time.UnixMilli(record.Started).Sub(start)) > sessionFileWindow {
		return ""
	}
	return record.ID
}
