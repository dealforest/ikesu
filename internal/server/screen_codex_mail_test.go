package server

import (
	"encoding/json"
	"os"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/session"
)

func TestWithdrawnCodexBellSendsOnce(t *testing.T) {
	for _, mode := range []string{"no-result", "legacy-after-handoff", "verifying", "confirmed-empty"} {
		t.Run(mode, func(t *testing.T) {
			s, pane, _, keys := codexRolloutTerminal(t)
			d := screenRecord(t, s)
			startCodexMail(t, s)
			paintScreen(pane, "Working (esc to interrupt)")
			s.app.Do(func() {
				w := s.screenPrompts.watches[1]
				switch mode {
				case "legacy-after-handoff":
					s.cancelScreenPrompt(w)
					delete(s.screenPrompts.watches, 1)
					params := w.prompt.Params
					params.Origin = d.Origin
					var err error
					d, err = s.store.CreateDecision(params, time.Now())
					if err != nil {
						t.Error(err)
					}
					s.decisionChanged("decision_created", d)
				case "verifying":
					s.screenPrompts.verifying = map[string]*lateCodexQuestion{d.DecisionID: {pid: 1, w: w}}
					delete(s.screenPrompts.watches, 1)
				case "confirmed-empty":
					if !s.retainLateCodexQuestion(1, w) {
						t.Error("retain")
					}
					delete(s.screenPrompts.watches, 1)
				}
				s.app.SetReported(1, "codex", "working")
				s.scanScreenPrompts()
				projection, err := s.decisionProjection()
				if err != nil || len(projection.Pending) != 1 || !projection.Pending[0].LateAnswer {
					t.Errorf("late bell not selectable: %+v %v", projection, err)
				}
			})
			choice, note := d.Options[0].ID, "補足を含めて"
			p := api.DecisionAnswerParams{DecisionID: d.DecisionID, OptionID: &choice, Text: &note, Responder: "mac-client"}
			request := &api.Request{ID: "answer", Method: api.MethodDecisionAnswer, Params: api.MarshalParams(p)}
			for i := 0; i < 2; i++ {
				var r api.Response
				s.app.Do(func() { r = s.decisionRequest(request) })
				if r.Err != nil {
					t.Fatal(r.Err)
				}
				var got api.DecisionResult
				if err := json.Unmarshal(r.Result, &got); err != nil || got.Decision.Status != "answered" || got.Decision.Delivery == nil {
					t.Fatalf("response=%+v err=%v", got, err)
				}
			}
			pending, err := s.store.Decisions("pending")
			if err != nil || len(pending) != 0 {
				t.Fatalf("stuck bell: %v %v", pending, err)
			}
			expected := "さっきの質問『" + d.Title + "』への回答：" + d.Options[0].Label + "（メモ：" + note + "）"
			waitPromptCondition(t, func() bool {
				b, _ := os.ReadFile(keys)
				got, _ := s.store.Decision(d.DecisionID)
				return len(b) > 0 && got.Delivery != nil && got.Delivery.Status == "delivered"
			})
			b, _ := os.ReadFile(keys)
			if string(b) != expected+"\r" {
				t.Fatalf("unexpected PTY input %q", b)
			}
			history, err := s.store.History("default", nil, 10)
			if err != nil || len(history) != 1 || history[0].Body != expected || history[0].ToAgent != "p1" || history[0].CodexSession != "session" {
				t.Fatalf("send history %+v %v", history, err)
			}
			msgs, err := s.store.PendingForAgentCreationOrder("p1")
			if err != nil || len(msgs) != 0 {
				t.Fatalf("pending mail %+v %v", msgs, err)
			}
			s.app.Do(func() {
				if s.app.PaneStatusKey(1) == "blocked" || s.screenPrompts.verifying[d.DecisionID] != nil {
					t.Error("stuck decision attention")
				}
				if _, held := s.heldDeliveries()[d.DecisionID]; !held {
					t.Error("a brief list would not look for the delivery in the store")
				}
			})
		})
	}
}

func TestWithdrawnCodexMailRejectsSessionSwitch(t *testing.T) {
	s, pane, _, keys := codexRolloutTerminal(t)
	d := screenRecord(t, s)
	paintScreen(pane, "Working")
	p := api.DecisionAnswerParams{DecisionID: d.DecisionID, OptionID: &d.Options[0].ID}
	var gen string
	s.app.Do(func() { gen = s.app.State().PaneGeneration(1) })
	if _, err := s.store.QueueCodexAnswer(d.DecisionID, &p, time.Now(), "other", gen, "test"); err == nil {
		t.Fatal("overwrote original Codex session")
	}
	got, err := s.store.Decision(d.DecisionID)
	if err != nil || got.Status != "pending" {
		t.Fatalf("partial commit %+v %v", got, err)
	}
	m, err := s.store.PendingForAgentCreationOrder("p1")
	if err != nil || len(m) > 0 {
		t.Fatalf("mail escaped rollback %v %v", m, err)
	}
	if ok, err := s.deliverMailWrite(mailWrite{pane: 1, owner: pane, codexSession: "other", payload: []byte("wrong\r")}); ok || err == nil {
		t.Fatal("wrote to a different session")
	}
	b, _ := os.ReadFile(keys)
	if len(b) > 0 {
		t.Fatalf("unexpected input: %q", b)
	}
}

func TestCodexMailScope(t *testing.T) {
	label := "Question 1/1 (1 unanswered)"
	d := api.Decision{Kind: "agent_prompt", QuestionLabel: &label, Origin: &api.DecisionOrigin{Agent: "codex", Reason: "screen_prompt", PaneID: "p1"}}
	if !codexScreenQuestion(d) {
		t.Fatal("not detected")
	}
	for _, kind := range []string{"command_guard", "tool_permission", "ask"} {
		d.Kind = kind
		if codexScreenQuestion(d) {
			t.Fatal(kind)
		}
	}
	d.Kind = "agent_prompt"
	for _, agent := range []string{"claude", "agy"} {
		d.Origin.Agent = agent
		if codexScreenQuestion(d) {
			t.Fatal(agent)
		}
	}
	d.Origin.Agent = "codex"
	d.Origin.Tool = "mcp"
	if codexScreenQuestion(d) {
		t.Fatal("tool")
	}
}

func startCodexMail(t *testing.T, s *Server) {
	t.Helper()
	s.app.Do(func() {
		s.mailCh = make(chan mailWrite, 4)
		s.mailInFlight = map[int64]bool{}
		s.jobInFlight = map[string]bool{}
	})
	done := make(chan struct{})
	go func() { s.mailWorker(); close(done) }()
	t.Cleanup(func() {
		s.stopMailQueries()
		s.mailQueryWG.Wait()
		close(s.mailCh)
		<-done
		s.mailAckWG.Wait()
	})
}

func TestWithdrawnCodexDuringAnswer(t *testing.T) {
	s, pane, _, keys := codexRolloutTerminal(t)
	startCodexMail(t, s)
	d := screenRecord(t, s)
	next := screenDialog(t, "codex-question-last")
	choice := d.Options[0].ID
	params := api.DecisionAnswerParams{DecisionID: d.DecisionID, OptionID: &choice}
	s.app.Do(func() {
		r := s.decisionRequest(&api.Request{ID: "answer", Method: api.MethodDecisionAnswer, Params: api.MarshalParams(params)})
		if r.Err != nil {
			t.Error(r.Err)
		}
		// The answer has been accepted. Change the PTY before the first key write
		// can run on this loop. The second question must receive no keystrokes.
		paintScreen(pane, next)
	})
	waitPromptCondition(t, func() bool {
		got, _ := s.store.Decision(d.DecisionID)
		return got.Delivery != nil && got.Delivery.Status == "pending"
	})
	if b, err := os.ReadFile(keys); err != nil || len(b) != 0 {
		t.Fatalf("sent into next prompt: %q %v", b, err)
	}
	paintScreen(pane, "Working")
	s.app.Do(func() { s.app.SetReported(1, "codex", "working"); s.flushMailForPane(1) })
	waitPromptCondition(t, func() bool {
		b, _ := os.ReadFile(keys)
		return string(b) == "さっきの質問『"+d.Title+"』への回答："+d.Options[0].Label+"\r"
	})
}

func TestCodexSameTextDifferentSession(t *testing.T) {
	s, _, _, _ := codexRolloutTerminal(t)
	d := screenRecord(t, s)
	s.app.Do(func() {
		original := s.screenPrompts.watches[1]
		other := &screenPromptWatch{prompt: original.prompt, signature: original.signature, codexAnchorSession: "another"}
		if s.reuseScreenPrompt(1, other) {
			t.Error("reused another session's pending question")
		}
		other.codex = &codexBinding{identity: `["another","call","q"]`, question: session.CodexQuestion{Timestamp: time.UnixMilli(d.CreatedUnixMS - 1), SessionID: "another", State: session.CodexPending}}
		if s.reconcileCodexScreenPrompt(1, other, false) {
			t.Error("bound another session's question")
		}
		if other.decisionID != "" {
			t.Errorf("unexpected decision %s", other.decisionID)
		}
	})
}
