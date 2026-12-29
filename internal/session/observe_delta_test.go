package session

import (
	"encoding/json"
	"github.com/kazuph/ikesu/internal/platform"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"testing"
	"time"
)

func rolloutFile(t *testing.T, root, name, id, cwd string, ts time.Time) string {
	t.Helper()
	path := filepath.Join(root, name)
	if err := os.MkdirAll(root, 0700); err != nil {
		t.Fatal(err)
	}
	data, _ := json.Marshal(map[string]any{"type": "session_meta", "payload": map[string]string{"id": id, "cwd": cwd, "timestamp": ts.Format(time.RFC3339Nano)}})
	if err := os.WriteFile(path, append(data, '\n'), 0600); err != nil {
		t.Fatal(err)
	}
	return path
}
func TestCodexRecentRolloutsFailClosed(t *testing.T) {
	dir := t.TempDir()
	start := time.Now()
	ts := start.UTC().Format(time.RFC3339Nano)
	writeRaw := func(name, line string) string {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte(line+"\n"), 0600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	job := platform.ForegroundJob{Processes: []platform.ForegroundProcess{{PID: os.Getpid()}}}

	// Unopened rollouts on disk are never attributed.
	valid := rolloutFile(t, dir, "rollout-valid.jsonl", "current", "/work", start)
	if id, ok := ObserveProcessSession("codex", "/work", start, job); ok {
		t.Fatalf("unopened rollout attributed: %q", id)
	}

	// One opened matching rollout is attributed; foreign cwd fails closed.
	f1, err := os.Open(valid)
	if err != nil {
		t.Fatal(err)
	}
	if id, ok := ObserveProcessSession("codex", "/work", start, job); !ok || id != "current" {
		f1.Close()
		t.Fatalf("single opened rollout: %q %v", id, ok)
	}
	if id, ok := ObserveProcessSession("codex", "/other", start, job); ok {
		f1.Close()
		t.Fatalf("foreign cwd attributed: %q", id)
	}

	// Two distinct opened sessions for the same cwd fail closed.
	other := rolloutFile(t, dir, "rollout-other.jsonl", "second", "/work", start)
	f2, err := os.Open(other)
	if err != nil {
		f1.Close()
		t.Fatal(err)
	}
	if id, ok := ObserveProcessSession("codex", "/work", start, job); ok {
		f1.Close()
		f2.Close()
		t.Fatalf("ambiguous opened rollouts attributed: %q", id)
	}
	f2.Close()
	f1.Close()

	// Incomplete, missing-cwd, or non-session_meta opened files fail closed.
	bad := writeRaw("rollout-incomplete.jsonl", "{incomplete")
	noCWD := writeRaw("rollout-nocwd.jsonl", `{"type":"session_meta","payload":{"id":"nocwd","timestamp":"`+ts+`"}}`)
	wrongType := writeRaw("rollout-wrong-type.jsonl", `{"type":"event_msg","label":"session_meta","payload":{"id":"wrong","timestamp":"`+ts+`","cwd":"/work"}}`)
	for _, path := range []string{bad, noCWD, wrongType} {
		f, err := os.Open(path)
		if err != nil {
			t.Fatal(err)
		}
		id, ok := ObserveProcessSession("codex", "/work", start, job)
		f.Close()
		if ok {
			t.Fatalf("%s must fail closed, got %q", filepath.Base(path), id)
		}
	}

	// payload.session_id is accepted when payload.id is absent.
	fallback := writeRaw("rollout-fallback.jsonl", `{"type":"session_meta","payload":{"session_id":"sess-fb","timestamp":"`+ts+`","cwd":"/work"}}`)
	f3, err := os.Open(fallback)
	if err != nil {
		t.Fatal(err)
	}
	defer f3.Close()
	if id, ok := ObserveProcessSession("codex", "/work", start, job); !ok || id != "sess-fb" {
		t.Fatalf("session_id fallback: %q %v", id, ok)
	}
}

func TestObserveCodexSessionRechecksOpenFiles(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	start := time.Now()
	first := rolloutFile(t, dir, "rollout-first.jsonl", "first-id", "/work", start)
	second := rolloutFile(t, dir, "rollout-second.jsonl", "second-id", "/work", start)
	job := platform.ForegroundJob{Processes: []platform.ForegroundProcess{{PID: 100}}}
	for _, tc := range []struct {
		name         string
		secondPaths  []string
		secondOK     bool
		wantID       string
		wantAccepted bool
	}{
		{"unchanged", []string{first}, true, "first-id", true},
		{"closed_on_second_read", nil, true, "", false},
		{"another_opened_on_second_read", []string{first, second}, true, "", false},
		{"second_read_unknown", []string{first}, false, "", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			calls := 0
			open := func(int) ([]string, bool) {
				calls++
				if calls == 1 {
					return []string{first}, true
				}
				return tc.secondPaths, tc.secondOK
			}
			id, ok := observeCodexSession(job, "/work", open)
			if id != tc.wantID || ok != tc.wantAccepted {
				t.Fatalf("got (%q, %v), want (%q, %v)", id, ok, tc.wantID, tc.wantAccepted)
			}
		})
	}
}
func TestCodexOpenJSONLCorrelation(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	start := time.Now()
	path := rolloutFile(t, t.TempDir(), "active.jsonl", "opened-id", "/work", start)
	file, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	job := platform.ForegroundJob{Processes: []platform.ForegroundProcess{{PID: os.Getpid()}}}
	id, ok := ObserveProcessSession("codex", "/work", start, job)
	if !ok || id != "opened-id" {
		t.Fatal(id, ok)
	}
	if _, ok := ObserveProcessSession("codex", "/else", start, job); ok {
		t.Fatal("foreign cwd")
	}
}
func TestCodexProcessEvidenceOverridesOtherRollout(t *testing.T) {
	home := t.TempDir()
	start := time.Now()
	root := filepath.Join(home, ".codex", "sessions")
	active := rolloutFile(t, root, "rollout-active.jsonl", "active", "/work", start.Add(-time.Hour))
	rolloutFile(t, root, "rollout-other.jsonl", "other", "/work", start)
	f, err := os.Open(active)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	job := platform.ForegroundJob{Processes: []platform.ForegroundProcess{{PID: os.Getpid()}}}
	id, ok := ObserveProcessSession("codex", "/work", start, job, []string{"HOME=" + home})
	if !ok || id != "active" {
		t.Fatalf("got %q, %v", id, ok)
	}
}

func TestCodexUnownedRolloutNotAttributed(t *testing.T) {
	home := t.TempDir()
	start := time.Now()
	rolloutFile(t, filepath.Join(home, ".codex", "sessions"), "rollout-other.jsonl", "other", "/work", start)
	if id, ok := ObserveProcessSession("codex", "/work", start, platform.ForegroundJob{}, []string{"HOME=" + home}); ok {
		t.Fatalf("unowned session attributed: %s", id)
	}
}

func TestCodexResumeLastIsNotID(t *testing.T) {
	job := platform.ForegroundJob{Processes: []platform.ForegroundProcess{{Argv: []string{"codex", "resume", "--last"}}}}
	if id, ok := ObserveCmdline(job); ok {
		t.Fatal(id)
	}
}

func TestPaneLaunchSessionRootsOverrideServerHome(t *testing.T) {
	server := t.TempDir()
	t.Setenv("HOME", server)
	child := t.TempDir()
	start := time.Now()
	root := filepath.Join(child, ".codex", "sessions")
	childPath := rolloutFile(t, root, "rollout-child.jsonl", "child-id", "/work", start)
	childFile, err := os.Open(childPath)
	if err != nil {
		t.Fatal(err)
	}
	job := platform.ForegroundJob{Processes: []platform.ForegroundProcess{{PID: os.Getpid()}}}
	id, ok := ObserveProcessSession("codex", "/work", start, job, []string{"HOME=" + child})
	if !ok || id != "child-id" {
		t.Fatal(id, ok)
	}
	childFile.Close()
	custom := t.TempDir()
	customPath := rolloutFile(t, filepath.Join(custom, "sessions"), "rollout-custom.jsonl", "configured-id", "/work", start)
	customFile, err := os.Open(customPath)
	if err != nil {
		t.Fatal(err)
	}
	defer customFile.Close()
	id, ok = ObserveProcessSession("codex", "/work", start, job, []string{"HOME=" + child, "CODEX_HOME=" + custom})
	if !ok || id != "configured-id" {
		t.Fatal(id, ok)
	}
}

func TestClaudeRuntimePIDAndStartAreExact(t *testing.T) {
	root := t.TempDir()
	os.MkdirAll(filepath.Join(root, "sessions"), 0700)
	pid := os.Getpid()
	start, ok := platform.ProcStart(pid)
	if !ok {
		t.Fatal("no start time")
	}
	file := filepath.Join(root, "sessions", strconv.Itoa(pid)+".json")
	for _, test := range []struct {
		pid    int
		cwd    string
		offset time.Duration
		want   bool
	}{{pid, "/work", 0, true}, {pid + 1, "/work", 0, false}, {pid, "/renamed", 0, true}, {pid, "/work", -121 * time.Second, false}} {
		raw, _ := json.Marshal(map[string]any{"pid": test.pid, "cwd": test.cwd, "startedAt": start.Add(test.offset).UnixMilli(), "sessionId": "current-runtime"})
		os.WriteFile(file, raw, 0600)
		// The process is the leader of the job, or was started long after it.
		for _, group := range []int{pid, 1 << 30} {
			leader := start
			if group != pid {
				leader = start.Add(-time.Hour)
			}
			job := platform.ForegroundJob{ProcessGroupID: group, Processes: []platform.ForegroundProcess{{PID: pid}}}
			id, _ := observeClaudeRuntime(root, leader, job)
			ok := id != ""
			if ok != test.want || ok && id != "current-runtime" {
				t.Fatal(test, group, id, ok)
			}
		}
	}
}

func TestObserveCodexThatCannotBeRead(t *testing.T) {
	t.Parallel()
	if os.Geteuid() == 0 {
		t.Skip("root may read every process")
	}
	job := platform.ForegroundJob{ProcessGroupID: 1, Processes: []platform.ForegroundProcess{{PID: 1, Name: "codex", Argv: []string{"codex"}}}}
	if id, ok := ObserveProcessSession("codex", t.TempDir(), time.Now(), job); ok || id != "" {
		t.Fatalf("got %q", id)
	}
}

// With two processes in the job, the conversation of one is not recorded for the
// pane when the other may have another one open.
func TestCodexJobThatIsPartlyUnreadable(t *testing.T) {
	t.Parallel()
	if os.Geteuid() == 0 {
		t.Skip("root may read every process")
	}
	cwd := t.TempDir()
	file, err := os.Open(rolloutFile(t, t.TempDir(), "rollout-one.jsonl", "one", cwd, time.Now()))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	child := exec.Command("sleep", "60")
	child.ExtraFiles = []*os.File{file}
	if err := child.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = child.Process.Kill(); _ = child.Wait() })
	ended := exec.Command("true")
	if err := ended.Run(); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name string
		with int
		want string
	}{{"alone", 0, "one"}, {"with a process that has ended", ended.Process.Pid, "one"}, {"with a process of another user", 1, ""}} {
		job := platform.ForegroundJob{Processes: []platform.ForegroundProcess{{PID: child.Process.Pid}}}
		if tc.with != 0 {
			job.Processes = append(job.Processes, platform.ForegroundProcess{PID: tc.with})
		}
		if id, ok := ObserveProcessSession("codex", cwd, time.Now(), job); id != tc.want || ok != (tc.want != "") {
			t.Errorf("%s: session %q %v", tc.name, id, ok)
		}
		// A question is looked for in what can be read, and must be found there.
		if _, id, err := OpenCodexRollout(job); id != "one" || err != nil {
			t.Errorf("%s: questions of %q, %v", tc.name, id, err)
		}
	}
}

func TestSelectClaudeSessionByProcess(t *testing.T) {
	root := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, "sessions"), 0o700); err != nil {
		t.Fatal(err)
	}
	child := exec.Command("sleep", "60")
	if err := child.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = child.Process.Kill(); _ = child.Wait() })
	leader := os.Getpid()
	start, ok := platform.ProcStart(leader)
	if !ok {
		t.Fatal("no start time")
	}
	record := func(pid int, id string) {
		t.Helper()
		path := filepath.Join(root, "sessions", strconv.Itoa(pid)+".json")
		if id == "" {
			if err := os.RemoveAll(path); err != nil {
				t.Fatal(err)
			}
			return
		}
		began, ok := platform.ProcStart(pid)
		if !ok {
			t.Fatal("no start time")
		}
		// The folder was renamed after Claude had started in it.
		raw, err := json.Marshal(map[string]any{"pid": pid, "sessionId": id, "cwd": "/before", "startedAt": began.UnixMilli()})
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, raw, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	claude := []string{"claude", "--resume", "resumed-long-ago"}
	node := []string{"node", "/opt/claude", "--resume", "resumed-long-ago"}
	shell := []string{"sh", "-c", "claude"}
	for _, test := range []struct {
		name          string
		argv          []string // of the leader
		leader, child string   // the sessions in their records
		previous      string
		same          bool
		want          string
		update        bool
	}{
		{name: "renamed folder, new to the server", argv: claude, leader: "own", previous: "own", want: "own", update: true},
		{name: "renamed folder, known process", argv: claude, leader: "own", previous: "own", same: true, want: "own"},
		{name: "renamed folder, after /clear", argv: claude, leader: "after-clear", previous: "own", same: true, want: "after-clear", update: true},
		{name: "a child Claude has its own session", argv: claude, leader: "own", child: "child", want: "own", update: true},
		{name: "a child Claude, known process", argv: claude, leader: "own", child: "child", previous: "own", same: true, want: "own"},
		{name: "only the child of a Claude has a record", argv: claude, child: "child", previous: "own", same: true},
		{name: "a wrapper started Claude", argv: node, child: "own", want: "own", update: true},
		{name: "a script started Claude", argv: shell, child: "own", want: "own", update: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			record(leader, test.leader)
			record(child.Process.Pid, test.child)
			job := platform.ForegroundJob{ProcessGroupID: leader, Processes: []platform.ForegroundProcess{
				{PID: child.Process.Pid, Name: "claude", Argv: []string{"claude", "-p"}},
				{PID: leader, Name: test.argv[0], Argv: test.argv},
			}}
			id, _, update := SelectClaudeSession(start, job, []string{"CLAUDE_CONFIG_DIR=" + root}, test.previous, test.same)
			if update != test.update || update && id != test.want {
				t.Fatalf("got %q %v, want %q %v", id, update, test.want, test.update)
			}
		})
	}
	t.Run("two candidates keep what is known", func(t *testing.T) {
		record(leader, "one")
		record(child.Process.Pid, "two")
		job := platform.ForegroundJob{ProcessGroupID: 1 << 30, Processes: []platform.ForegroundProcess{
			{PID: child.Process.Pid, Name: "claude", Argv: claude},
			{PID: leader, Name: "claude", Argv: claude},
		}}
		for _, same := range []bool{true, false} {
			if id, _, update := SelectClaudeSession(start, job, []string{"CLAUDE_CONFIG_DIR=" + root}, "known", same); update {
				t.Fatalf("same=%v: became %q", same, id)
			}
		}
	})
}
