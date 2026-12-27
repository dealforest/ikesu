package session

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/platform"
)

func TestClaudeGuessYieldsToOtherEvidence(t *testing.T) {
	root := t.TempDir()
	start := time.Now()
	other := exec.Command("sleep", "60")
	if err := other.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = other.Process.Kill(); _ = other.Wait() })
	otherStart, ok := platform.ProcStart(other.Process.Pid)
	if !ok {
		t.Fatal("no start time")
	}
	write := func(path string, value any) {
		t.Helper()
		data, isText := value.(string)
		if !isText {
			raw, err := json.Marshal(value)
			if err != nil {
				t.Fatal(err)
			}
			data = string(raw)
		}
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(data+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write(filepath.Join(root, "projects", "project", "near.jsonl"), map[string]string{"sessionId": "near", "cwd": "/work", "timestamp": start.Format(time.RFC3339Nano)})
	record := func(pid int, id, cwd string, at time.Time) map[string]any {
		return map[string]any{"pid": pid, "sessionId": id, "cwd": cwd, "startedAt": at.UnixMilli()}
	}
	const own = 1 << 30 // no such process
	for _, test := range []struct {
		name         string
		own, other   any
		argv         []string
		want         string
		wantEvidence ClaudeEvidence
	}{
		{name: "alone", want: "near", wantEvidence: ClaudeGuessed},
		{name: "its own record", own: record(own, "mine", "/work", start), want: "mine", wantEvidence: ClaudeRecorded},
		{name: "its own record in another folder", own: record(own, "mine", "/other", start), wantEvidence: ClaudeUnreadable},
		{name: "its own record half written", own: `{"pid":`, wantEvidence: ClaudeUnreadable},
		{name: "a record of an earlier process with its number", own: record(own, "old", "/work", start.Add(-time.Hour)), want: "near", wantEvidence: ClaudeGuessed},
		{name: "another live process is in it", other: record(other.Process.Pid, "near", "/work", otherStart)},
		{name: "another live process is in another one", other: record(other.Process.Pid, "far", "/work", otherStart), want: "near", wantEvidence: ClaudeGuessed},
		{name: "the other process with that number is gone", other: record(other.Process.Pid, "near", "/work", otherStart.Add(-time.Hour)), want: "near", wantEvidence: ClaudeGuessed},
		{name: "another live process has a half written record", other: `{"pid":`},
		{name: "resumed", argv: []string{"claude", "--resume", "long-ago"}},
		{name: "resumed the near one", argv: []string{"claude", "--resume", "near"}, want: "near", wantEvidence: ClaudeGuessed},
		{name: "forked", argv: []string{"claude", "--resume", "long-ago", "--fork-session"}, want: "near", wantEvidence: ClaudeGuessed},
	} {
		t.Run(test.name, func(t *testing.T) {
			if err := os.RemoveAll(filepath.Join(root, "sessions")); err != nil {
				t.Fatal(err)
			}
			if test.own != nil {
				write(filepath.Join(root, "sessions", strconv.Itoa(own)+".json"), test.own)
			}
			if test.other != nil {
				write(filepath.Join(root, "sessions", strconv.Itoa(other.Process.Pid)+".json"), test.other)
			}
			job := platform.ForegroundJob{ProcessGroupID: own, Processes: []platform.ForegroundProcess{{PID: own, Argv: test.argv}}}
			env := []string{"CLAUDE_CONFIG_DIR=" + root}
			if id, evidence := ObserveClaudeSession("/work", start, job, env); id != test.want || evidence != test.wantEvidence {
				t.Fatalf("got %q %v, want %q %v", id, evidence, test.want, test.wantEvidence)
			}
			if resumed, ok := ObserveCmdline(job); ok != (len(test.argv) == 3) || ok && resumed != test.argv[2] {
				t.Fatalf("command line = %q %v", resumed, ok) // a fork is not the session it names
			}
			// The question reader asks the same way.
			if id, ok := ObserveProcessSession("claude", "/work", start, job, env); id != test.want || ok != (test.want != "") {
				t.Fatalf("ObserveProcessSession = %q %v, want %q", id, ok, test.want)
			}
		})
	}
}
