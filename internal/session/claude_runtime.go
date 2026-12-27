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
func SelectClaudeSession(cwd string, start time.Time, job platform.ForegroundJob, environment []string, previousID string, same bool) (id, source string, update bool) {
	if id, ok := observeClaudeRuntime(claudeRoot(environment), cwd, start, job); ok {
		// Read each time: Claude writes the record a moment after it starts, and
		// it moves to another session on /clear.
		return id, claudeRecordSource, !same || id != previousID
	}
	if same && previousID != "" {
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
// first project transcript. Only the live foreground pid can supply this id,
// and only when the record began with that process: a record is left behind
// when the machine goes down, and the number is given out again.
func observeClaudeRuntime(root, cwd string, start time.Time, job platform.ForegroundJob) (string, bool) {
	found := ""
	for _, process := range job.Processes {
		if process.PID <= 0 {
			continue
		}
		data, err := os.ReadFile(filepath.Join(root, "sessions", strconv.Itoa(process.PID)+".json"))
		if err != nil {
			continue
		}
		var record struct {
			PID     int    `json:"pid"`
			ID      string `json:"sessionId"`
			Cwd     string `json:"cwd"`
			Started int64  `json:"startedAt"`
		}
		if json.Unmarshal(data, &record) != nil || record.PID != process.PID || record.Cwd != cwd || !SafeSessionID(record.ID) || record.Started <= 0 {
			continue
		}
		began := start
		if process.PID != job.ProcessGroupID {
			var live bool
			if began, live = platform.ProcStart(process.PID); !live {
				continue
			}
		}
		if absDur(time.UnixMilli(record.Started).Sub(began)) > sessionFileWindow {
			continue
		}
		if found != "" && found != record.ID {
			return "", false
		}
		found = record.ID
	}
	return found, found != ""
}
