package session

import (
	"bufio"
	"encoding/json"
	"github.com/kazuph/ikesu/internal/platform"
	"io"
	"os"
	"slices"
	"strings"
	"time"
)

// The existing SPEC G3 window requires a unique cwd/start-time match.
const sessionFileWindow = 120 * time.Second

// procStartOf returns the start time of the foreground job's leader.
func ProcessStart(job platform.ForegroundJob) (time.Time, bool) {
	pid := job.ProcessGroupID
	if pid <= 0 && len(job.Processes) > 0 {
		pid = job.Processes[0].PID
	}
	if pid <= 0 {
		return time.Time{}, false
	}
	return platform.ProcStart(pid)
}

// jsonStringField reads a string field from one complete JSON record.
func jsonStringField(line, key string) string {
	var fields map[string]json.RawMessage
	if json.Unmarshal([]byte(line), &fields) != nil {
		return ""
	}
	var value string
	if json.Unmarshal(fields[key], &value) != nil {
		return ""
	}
	return value
}

func payloadField(line, key string) string {
	var fields map[string]json.RawMessage
	if json.Unmarshal([]byte(line), &fields) != nil {
		return ""
	}
	return jsonStringField(string(fields["payload"]), key)
}

// parseSessionTS parses an RFC3339 timestamp from a session record.
func parseSessionTS(v string) (time.Time, bool) {
	ts, err := time.Parse(time.RFC3339Nano, v)
	if err != nil {
		if ts, err = time.Parse("2006-01-02T15:04:05.000Z", v); err != nil {
			return time.Time{}, false
		}
	}
	return ts, true
}

// headLines calls fn for each of the first n lines of path, stopping
// early when fn returns false.
func headLines(path string, n int, fn func(line string) bool) {
	f, err := os.Open(path)
	if err != nil {
		return
	}
	defer f.Close()
	sc := bufio.NewScanner(io.LimitReader(f, 4<<20))
	sc.Buffer(make([]byte, 1<<20), 1<<20)
	for n > 0 && sc.Scan() {
		n--
		if !fn(sc.Text()) {
			return
		}
	}
}

// codexSessionMeta reads a rollout file's session_meta record (the first
// line carrying one) and returns payload.id (or payload.session_id),
// payload.cwd, and payload.timestamp.
func codexSessionMeta(path string) (id, cwd string, ts time.Time, ok bool) {
	headLines(path, 8, func(line string) bool {
		if jsonStringField(line, "type") != "session_meta" {
			return true
		}
		id = payloadField(line, "id")
		if id == "" {
			id = payloadField(line, "session_id")
		}
		cwd = payloadField(line, "cwd")
		ts, _ = parseSessionTS(payloadField(line, "timestamp"))
		ok = true
		return false
	})
	return id, cwd, ts, ok && id != "" && !ts.IsZero()
}

// ObserveProcessSession observes live process session files.
func ObserveProcessSession(agent, cwd string, start time.Time, job platform.ForegroundJob, environments ...[]string) (string, bool) {
	env := os.Environ()
	if len(environments) > 0 {
		env = environments[0]
	}
	switch agent {
	case "claude":
		id, _ := observeClaudeRuntime(claudeRoot(env), start, job)
		return id, id != ""
	case "codex":
		return observeCodexSession(job, cwd, platform.OpenJSONLFiles)
	}
	return "", false
}

func observeCodexSession(job platform.ForegroundJob, cwd string, open func(int) ([]string, bool)) (string, bool) {
	before, ok := openedCodexFiles(job, open)
	if !ok {
		return "", false
	}
	id, found := observeOpenedCodexFiles(before, cwd)
	if !found {
		return "", false
	}
	// codex resume lists candidates by opening rollout files one by one;
	// accept only a conversation that stays open across a second read.
	after, ok := openedCodexFiles(job, open)
	if !ok || !slices.Equal(before, after) {
		return "", false
	}
	return id, true
}

// openedCodexFiles returns the files of the whole job. ok is false when the
// foreground job listing is incomplete or the files of any process cannot be
// told: another conversation may be open. paths are then those that could be
// read.
func openedCodexFiles(job platform.ForegroundJob, open func(pid int) ([]string, bool)) (paths []string, ok bool) {
	ok = !job.Incomplete
	for _, process := range job.Processes {
		opened, all := open(process.PID)
		paths, ok = append(paths, opened...), ok && all
	}
	return paths, ok
}

func observeOpenedCodexFiles(paths []string, cwd string) (string, bool) {
	ids := map[string]bool{}
	for _, path := range paths {
		id, fileCwd, _, ok := codexSessionMeta(path)
		if ok && fileCwd == cwd {
			ids[id] = true
		}
	}
	if len(ids) == 1 {
		for id := range ids {
			return id, true
		}
	}
	return "", false
}

// observeCmdline reads the resume-shape argv of the pane's running
// processes: `X --resume <id>`, `X --resume=<id>`, `X resume <id>`. It is
// a launch-shape fallback only — the caller never lets it overwrite a
// file-observed or reported id. All candidate processes must agree on one
// id or the observation is ambiguous.
func ObserveCmdline(job platform.ForegroundJob) (string, bool) {
	if job.Incomplete {
		return "", false
	}
	found := ""
	for _, pr := range job.Processes {
		if id, native, ok := ObserveNativeResume(pr); native {
			if !ok {
				return "", false
			}
			if id != "" {
				if found != "" && found != id {
					return "", false
				}
				found = id
			}
			continue
		}
		if slices.Contains(pr.Argv, "--fork-session") {
			continue // it names the conversation this one was copied from
		}
		for i, arg := range pr.Argv {
			var v string
			switch {
			case arg == "--resume" && i+1 < len(pr.Argv):
				v = pr.Argv[i+1]
			case strings.HasPrefix(arg, "--resume="):
				v = strings.TrimPrefix(arg, "--resume=")
			case arg == "resume" && i > 0 && i+1 < len(pr.Argv):
				// codex-style `… resume <id>`; argv[i-1] is the binary.
				v = pr.Argv[i+1]
			}
			if v == "" || strings.HasPrefix(v, "-") {
				continue
			}
			if found == "" {
				found = v
			} else if found != v {
				return "", false
			}
		}
	}
	return found, found != ""
}

func absDur(d time.Duration) time.Duration {
	if d < 0 {
		return -d
	}
	return d
}
