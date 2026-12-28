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

func TestSessionObservationStaysUnknownWhenForegroundJobIsIncomplete(t *testing.T) {
	t.Run("codex ignores incomplete listing for session id but still reads open rollout for questions", func(t *testing.T) {
		cwd := t.TempDir()
		rollout := filepath.Join(t.TempDir(), "rollout-1.jsonl")
		meta := `{"type":"session_meta","payload":{"id":"sess-one","cwd":` + strconv.Quote(cwd) + `,"timestamp":"2026-12-27T00:00:00Z"}}` + "\n"
		if err := os.WriteFile(rollout, []byte(meta), 0o600); err != nil {
			t.Fatal(err)
		}
		f, err := os.Open(rollout)
		if err != nil {
			t.Fatal(err)
		}
		defer f.Close()
		child := exec.Command("sleep", "60")
		child.ExtraFiles = []*os.File{f}
		if err := child.Start(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = child.Process.Kill(); _ = child.Wait() })

		complete := platform.ForegroundJob{
			ProcessGroupID: child.Process.Pid,
			Processes:      []platform.ForegroundProcess{{PID: child.Process.Pid, Name: "codex", Argv: []string{"codex"}}},
		}
		if id, ok := ObserveProcessSession("codex", cwd, time.Now(), complete); !ok || id != "sess-one" {
			t.Fatalf("complete job got (%q, %v), want (sess-one, true)", id, ok)
		}

		incomplete := complete
		incomplete.Incomplete = true
		if id, ok := ObserveProcessSession("codex", cwd, time.Now(), incomplete); ok || id != "" {
			t.Fatalf("incomplete job must not decide codex session id, got (%q, %v)", id, ok)
		}
		// Question lookup intentionally uses what could be read.
		if _, id, err := OpenCodexRollout(incomplete); err != nil || id != "sess-one" {
			t.Fatalf("OpenCodexRollout on incomplete job got (%q, %v), want (sess-one, nil)", id, err)
		}
	})

	t.Run("claude keeps existing record and declines new id when job is incomplete", func(t *testing.T) {
		root := t.TempDir()
		if err := os.MkdirAll(filepath.Join(root, "sessions"), 0o700); err != nil {
			t.Fatal(err)
		}
		pid := os.Getpid()
		start, ok := platform.ProcStart(pid)
		if !ok {
			t.Fatal("no start time")
		}
		raw, err := json.Marshal(map[string]any{"pid": pid, "sessionId": "claude-own", "cwd": "/work", "startedAt": start.UnixMilli()})
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(root, "sessions", strconv.Itoa(pid)+".json"), raw, 0o600); err != nil {
			t.Fatal(err)
		}
		env := []string{"CLAUDE_CONFIG_DIR=" + root}

		complete := platform.ForegroundJob{
			ProcessGroupID: pid,
			Processes:      []platform.ForegroundProcess{{PID: pid, Name: "claude", Argv: []string{"claude", "--resume", "claude-old"}}},
		}
		if id, ok := ObserveProcessSession("claude", "/work", start, complete, env); !ok || id != "claude-own" {
			t.Fatalf("complete claude got (%q, %v), want (claude-own, true)", id, ok)
		}

		incomplete := complete
		incomplete.Incomplete = true
		if id, ok := ObserveProcessSession("claude", "/work", start, incomplete, env); ok || id != "" {
			t.Fatalf("incomplete ObserveProcessSession(claude) got (%q, %v), want empty/false", id, ok)
		}
		if id, src, update := SelectClaudeSession(start, incomplete, env, "", false); update || id != "" || src != "" {
			t.Fatalf("incomplete SelectClaudeSession adopted (%q, %q, %v)", id, src, update)
		}
		// Must also not clear a previous session when the visible processes lack a runtime record.
		noRecord := platform.ForegroundJob{
			ProcessGroupID: pid + 1,
			Incomplete:     true,
			Processes:      []platform.ForegroundProcess{{PID: pid + 1, Name: "claude", Argv: []string{"claude"}}},
		}
		if id, src, update := SelectClaudeSession(start, noRecord, env, "prev-id", false); update || id != "" || src != "" {
			t.Fatalf("incomplete SelectClaudeSession cleared previous id: (%q, %q, %v)", id, src, update)
		}
	})

	t.Run("cmdline rejects incomplete job", func(t *testing.T) {
		complete := platform.ForegroundJob{
			ProcessGroupID: 42,
			Processes:      []platform.ForegroundProcess{{PID: 42, Name: "codex", Argv: []string{"codex", "resume", "sess-123"}}},
		}
		if id, ok := ObserveCmdline(complete); !ok || id != "sess-123" {
			t.Fatalf("complete ObserveCmdline got (%q, %v), want (sess-123, true)", id, ok)
		}
		incomplete := complete
		incomplete.Incomplete = true
		if id, ok := ObserveCmdline(incomplete); ok || id != "" {
			t.Fatalf("incomplete ObserveCmdline got (%q, %v), want empty/false", id, ok)
		}
	})

	t.Run("agy returns unknown and preserves previous id when job is incomplete", func(t *testing.T) {
		home := t.TempDir()
		oldStart := time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC)
		newStart := oldStart.Add(time.Minute)
		incomplete := platform.ForegroundJob{
			ProcessGroupID: 22,
			Incomplete:     true,
			Processes: []platform.ForegroundProcess{
				{PID: 22, Name: "agy", Argv: []string{"agy", "--conversation", "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"}},
			},
		}
		if id, state := observeAgyPresence(home, incomplete); state != AgyPresenceUnknown || id != "" {
			t.Fatalf("incomplete observeAgyPresence got (%q, %v), want (\"\", Unknown)", id, state)
		}
		if id, src, update := SelectAgySession(AgyPresenceAbsent, "", incomplete, oldStart, newStart, 11, 22, "agy", "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", "observed:file"); update || id != "" || src != "" {
			t.Fatalf("incomplete SelectAgySession changed record: (%q, %q, %v)", id, src, update)
		}
	})
}
