package server

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/platform"
	"github.com/kazuph/ikesu/internal/runtime"
)

// besideCodex puts a process of root into the foreground group of the pane and
// takes it away. top is setuid root, so its open files cannot be read.
type besideCodex struct {
	path string
	pane *runtime.Pane
}

func codexBeside(t *testing.T) (s *Server, beside besideCodex, rollout, keys string) {
	t.Helper()
	if os.Geteuid() == 0 {
		t.Skip("root may read every process")
	}
	beside.path = filepath.Join(t.TempDir(), "beside")
	s, beside.pane, rollout, keys = startCodexRollout(t, beside.path)
	return s, beside, rollout, keys
}

func (b besideCodex) running() bool {
	for _, process := range b.pane.ForegroundJob().Processes {
		if process.Name == "top" {
			return true
		}
	}
	return false
}

func (b besideCodex) start(t *testing.T) {
	t.Helper()
	if err := os.WriteFile(b.path, []byte("/usr/bin/top -l 0 -s 60"), 0o600); err != nil {
		t.Fatal(err)
	}
	waitPromptCondition(t, b.running)
	for _, process := range b.pane.ForegroundJob().Processes {
		if _, err := platform.OpenRegularFiles(process.PID); err == nil && process.Name == "top" {
			t.Fatal("top can be read")
		}
	}
}

func (b besideCodex) stop(t *testing.T) {
	t.Helper()
	if err := os.Remove(b.path); err != nil {
		t.Fatal(err)
	}
	waitPromptCondition(t, func() bool { return !b.running() })
}

// askInRollout records the question that is on the screen, as Codex does.
func askInRollout(t *testing.T, s *Server, rollout string, at time.Time, more ...string) {
	t.Helper()
	var params api.DecisionCreateParams
	s.app.Do(func() { params = s.readScreenPrompt(1).Params })
	options := []map[string]string{}
	for _, o := range params.Options {
		description := ""
		if o.Description != nil {
			description = *o.Description
		}
		options = append(options, map[string]string{"label": o.Label, "description": description})
	}
	arguments, _ := json.Marshal(map[string]any{"questions": []any{
		map[string]any{"id": "q", "question": params.Title, "options": options},
		map[string]any{"id": "q2", "question": "Scope?", "options": []any{map[string]string{"label": "Small"}}}}})
	record, _ := json.Marshal(map[string]any{"timestamp": at.UTC().Format(time.RFC3339Nano), "type": "response_item",
		"payload": map[string]any{"type": "function_call", "name": "request_user_input", "call_id": "call", "arguments": string(arguments)}})
	appendRollout(t, rollout, append([]string{string(record)}, more...)...)
}

func appendRollout(t *testing.T, rollout string, lines ...string) {
	t.Helper()
	f, err := os.OpenFile(rollout, os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if _, err := f.WriteString(strings.Join(lines, "\n") + "\n"); err != nil {
		t.Fatal(err)
	}
}

func boundQuestion(s *Server) (bound bool) {
	scanScreen(s)
	s.app.Do(func() {
		w := s.screenPrompts.watches[1]
		bound = w != nil && w.codex != nil && w.codex.question.CallID == "call"
	})
	return bound
}

// waitCodexQuestion waits for the decision of the question on the screen.
func waitCodexQuestion(t *testing.T, s *Server) api.Decision {
	t.Helper()
	waitPromptCondition(t, func() (made bool) {
		scanScreen(s)
		s.app.Do(func() { w := s.screenPrompts.watches[1]; made = w != nil && w.decisionID != "" })
		return made
	})
	return screenRecord(t, s)
}

// lateCodexBeside leaves a question that Codex went on without, as a new server
// finds it: the decision, and a screen that has moved on.
func lateCodexBeside(t *testing.T) (*Server, besideCodex, string, string) {
	t.Helper()
	s, beside, rollout, keys := codexBeside(t)
	waitPromptCondition(t, func() (made bool) {
		scanScreen(s)
		s.app.Do(func() {
			w := s.screenPrompts.watches[1]
			made = w != nil && w.decisionID != "" && w.codexAnchorPath != ""
		})
		return made
	})
	d := screenRecord(t, s)
	askInRollout(t, s, rollout, time.UnixMilli(d.CreatedUnixMS-1),
		`{"timestamp":"`+time.Now().UTC().Format(time.RFC3339Nano)+`","type":"response_item","payload":{"type":"function_call_output","call_id":"call","output":"{\"answers\":{}}"}}`)
	s.app.Do(func() { delete(s.screenPrompts.watches, 1) })
	paintScreen(beside.pane, "working")
	return s, beside, keys, d.DecisionID
}

func waitLateQuestion(t *testing.T, s *Server, id string) *lateCodexQuestion {
	t.Helper()
	var late *lateCodexQuestion
	waitPromptCondition(t, func() bool {
		s.app.Do(func() { late = s.screenPrompts.late[id] })
		return late != nil
	})
	return late
}

func typedTimes(t *testing.T, keys, text string) int {
	t.Helper()
	typed, err := os.ReadFile(keys)
	if err != nil {
		t.Fatal(err)
	}
	return strings.Count(string(typed), text)
}

// The questions and answers of Codex go on while a process beside it cannot be
// read.
func TestCodexQuestionsBesideAnotherUser(t *testing.T) {
	t.Run("a question appears", func(t *testing.T) {
		s, beside, rollout, _ := codexBeside(t)
		beside.start(t)
		d := waitCodexQuestion(t, s)
		askInRollout(t, s, rollout, time.UnixMilli(d.CreatedUnixMS-1))
		waitPromptCondition(t, func() bool { return boundQuestion(s) })
		if got := screenRecord(t, s); got.DecisionID != d.DecisionID || got.Status != "pending" {
			t.Fatalf("question: %+v", got)
		}
	})
	t.Run("a new server restores a question", func(t *testing.T) {
		s, beside, _, id := lateCodexBeside(t)
		beside.start(t)
		s.app.Do(s.restoreLateCodexQuestions)
		waitLateQuestion(t, s, id)
	})
	t.Run("an accepted answer is delivered", func(t *testing.T) {
		const answer = "the answer"
		s, beside, keys, id := lateCodexBeside(t)
		s.app.Do(s.restoreLateCodexQuestions)
		late := waitLateQuestion(t, s, id)
		beside.start(t)
		s.app.Do(func() {
			s.app.SetReported(1, "codex", "idle")
			late.delivery = &api.DecisionDelivery{Status: "pending", Text: answer}
		})
		waitPromptCondition(t, func() bool { scanScreen(s); return typedTimes(t, keys, answer) == 1 })
		appendRollout(t, late.w.codex.path, `{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"`+answer+`"}]}}`)
		waitPromptCondition(t, func() (delivered bool) {
			scanScreen(s)
			s.app.Do(func() { delivered = late.delivery.Status == "delivered" })
			return delivered
		})
		if n := typedTimes(t, keys, answer); n != 1 {
			t.Fatalf("typed %d times", n)
		}
	})
	t.Run("the question on the screen is answered", func(t *testing.T) {
		s, beside, _, keys := codexBeside(t)
		d := waitCodexQuestion(t, s)
		beside.start(t)
		if response := answerScreen(s, d, d.Options[0].ID, nil); response.Err != nil {
			t.Fatal(response.Err)
		}
		waitPromptCondition(t, func() bool { return typedTimes(t, keys, "") > 1 })
	})
	t.Run("a question that left the screen is answered", func(t *testing.T) {
		s, beside, keys, id := lateCodexBeside(t)
		startCodexMail(t, s)
		beside.start(t)
		d, err := s.store.Decision(id)
		if err != nil {
			t.Fatal(err)
		}
		s.app.Do(func() { s.app.SetReported(1, "codex", "working") })
		if response := answerScreen(s, d, d.Options[0].ID, nil); response.Err != nil {
			t.Fatal(response.Err)
		}
		waitPromptCondition(t, func() bool { return typedTimes(t, keys, d.Title) == 1 })
	})
}

// The number of a conversation is only recorded when every process can be read,
// and one that is recorded stays.
func TestCodexSessionStaysWhileUnreadable(t *testing.T) {
	s, beside, rollout, _ := codexBeside(t)
	cwd, err := filepath.EvalSymlinks(filepath.Dir(rollout))
	if err != nil {
		t.Fatal(err)
	}
	meta, _ := json.Marshal(map[string]any{"type": "session_meta", "payload": map[string]string{
		"id": "session", "cwd": cwd, "timestamp": time.Now().UTC().Format(time.RFC3339Nano)}})
	if err := os.WriteFile(rollout, append(meta, '\n'), 0o600); err != nil {
		t.Fatal(err)
	}
	observed := func() string {
		s.app.Do(func() { s.observePaneSession(1) })
		s.ledgerWG.Wait()
		var id, ledger string
		s.app.Do(func() {
			record, _ := s.app.SessionRecord(1)
			id, ledger = record.Value, s.ledgerEntries()[1].SessionID
		})
		if id != ledger {
			t.Errorf("record %q, ledger %q", id, ledger)
		}
		return id
	}

	beside.start(t)
	if id := observed(); id != "" {
		t.Fatalf("session %q recorded while a process cannot be read", id)
	}
	beside.stop(t)
	if id := observed(); id != "session" {
		t.Fatalf("session %q once readable", id)
	}
	beside.start(t)
	if id := observed(); id != "session" {
		t.Fatalf("recorded session became %q", id)
	}
	// A new server does not know when the recorded process began.
	s.app.Do(func() { s.observedStart = nil })
	if id := observed(); id != "session" {
		t.Fatalf("recorded session became %q in a new server", id)
	}
	beside.stop(t)
	if id := observed(); id != "session" {
		t.Fatalf("session %q after all", id)
	}
}
