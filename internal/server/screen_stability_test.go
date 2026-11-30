package server

import (
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/screenprompt"
	"github.com/kazuph/ikesu/internal/teststate"
	"os"
	"strings"
	"testing"
	"time"
)

func TestScreenVolatileUpdateAndRebuildFlood(t *testing.T) {
	teststate.Lock(t)
	s, p, _ := screenTerminal(t, "claude-single", "claude")
	picture := screenDialog(t, "claude-single")
	paintScreen(p, strings.ReplaceAll(picture, "A compact plain text report", "A compact plain text report (12s) ⠋"))
	scanScreen(s)
	original := screenRecord(t, s)
	events := len(s.journal)
	paintScreen(p, strings.ReplaceAll(picture, "A compact plain text report", "A compact plain text report (13s) ⠙"))
	scanScreen(s)
	changed := screenRecord(t, s)
	if changed.DecisionID != original.DecisionID || changed.CreatedUnixMS != original.CreatedUnixMS || changed.Options[0].Description == nil || !strings.Contains(*changed.Options[0].Description, "13s") || len(s.journal) != events {
		t.Fatal(changed)
	}
	for i := 0; i < 4; i++ {
		previous := screenRecord(t, s)
		paintScreen(p, strings.ReplaceAll(picture, "Which output format", strings.Repeat("Different ", i+1)+"output format"))
		scanScreen(s)
		scanScreen(s)
		next := screenRecord(t, s)
		if i < 3 && next.DecisionID == previous.DecisionID {
			t.Fatal("normal transition suppressed")
		}
		if i == 3 && next.DecisionID != previous.DecisionID {
			t.Fatal("fourth reconstruction flooded")
		}
	}
}

func TestScreenFinalSubmitRequiresAllAnswersAndNoExternalInput(t *testing.T) {
	teststate.Lock(t)
	s, p, input := screenTerminal(t, "claude-final-confirm", "claude")
	scanScreen(s)
	if len(s.screenPrompts.watches) != 0 {
		t.Fatal("final became a decision")
	}
	final := screenprompt.Parse("claude", screenpromptLines(t, "claude-final-confirm"))
	s.app.Do(func() {
		s.screenPrompts.flows = map[int]*screenAnswerFlow{1: {name: final.Flow, total: 2, answered: map[int]bool{0: true}}}
		s.submitScreenFlow(1, final)
	})
	if keys, _ := os.ReadFile(input); len(keys) != 0 {
		t.Fatal("partial flow submitted", keys)
	}
	s.app.Do(func() {
		s.screenPrompts.flows[1].answered[1] = true
		s.submitScreenFlow(1, final)
		s.submitScreenFlow(1, final)
	})
	waitPromptCondition(t, func() bool { keys, _ := os.ReadFile(input); return string(keys) == "\r" })
	s.app.Do(func() {
		s.screenPrompts.flows[1].submitted = false
		p.RecordExternalInput()
		s.submitScreenFlow(1, final)
	})
	if keys, _ := os.ReadFile(input); string(keys) != "\r" {
		t.Fatal("interrupted flow submitted", keys)
	}
}
func screenpromptLines(t *testing.T, name string) []string {
	return strings.Split(screenDialog(t, name), "\n")
}

func TestScreenAnswerInterruptionDiscardsDelayedKeys(t *testing.T) {
	teststate.Lock(t)
	s, p, input := screenTerminal(t, "claude-single", "claude")
	scanScreen(s)
	d := screenRecord(t, s)
	text := "delayed"
	responses := make(chan api.Response, 1)
	go func() { responses <- answerScreen(s, d, "", &text) }()
	waitPromptCondition(t, func() bool { keys, _ := os.ReadFile(input); return string(keys) == "3" })
	p.RecordExternalInput()
	resp := <-responses
	if resp.Err == nil || resp.Err.Code != "screen_prompt_input_failed" {
		t.Fatal("interruption accepted", resp)
	}
	if keys, _ := os.ReadFile(input); string(keys) != "3" {
		t.Fatal(keys)
	}
	got, _ := s.store.Decision(d.DecisionID)
	if got.Status != "answered" {
		t.Fatal(got)
	}
}

func TestScreenPaneAPIInputRecordsAtAdmission(t *testing.T) {
	teststate.Lock(t)
	s, p, _ := screenTerminal(t, "claude-single", "claude")
	scanScreen(s)
	d := screenRecord(t, s)
	requests := []api.Request{
		{Method: api.MethodPaneSendText, Params: api.MarshalParams(api.PaneSendTextParams{PaneID: "p1", Text: "x"})},
		{Method: api.MethodPaneSendKeys, Params: api.MarshalParams(api.PaneSendKeysParams{PaneID: "p1", Keys: []string{"Right"}})},
		{Method: api.MethodPaneSendInput, Params: api.MarshalParams(api.PaneSendInputParams{PaneID: "p1", Text: "y"})},
		{Method: api.MethodAgentSend, Params: api.MarshalParams(api.AgentSendParams{Target: "p1", Text: "z"})},
	}
	for _, req := range requests {
		previous := p.ExternalInputSequence()
		resp := s.dispatch(&req)
		if resp.Err != nil {
			t.Fatal(resp.Err)
		}
		if !p.UserActive() || p.ExternalInputSequence() <= previous {
			t.Fatal("input was not recorded at admission", req.Method)
		}
		if resp := answerScreen(s, d, "1", nil); resp.Err == nil || resp.Err.Code != "pane_user_active" {
			t.Fatal(req.Method, resp)
		}
	}
}

func TestScreenPermissionTallerThanPaneRetainsHeaderAndCommand(t *testing.T) {
	teststate.Lock(t)
	s, p, _ := screenTerminal(t, "claude-permission", "claude")
	s.sup.Resize(1, 160, 12)
	s.app.Do(func() {
		prompt := s.readScreenPrompt(1)
		if prompt == nil || !strings.Contains(prompt.Params.Title, "Bash command") || (prompt.Params.Body == nil || !strings.Contains(*prompt.Params.Body, "/tmp/gs-j0m1z8np/work/permission-observation.txt")) {
			t.Error("tall permission lost context", prompt, p.DetectionLines())
		}
	})
}

func TestScreenFinalWriteFailureIsNotSubmitted(t *testing.T) {
	teststate.Lock(t)
	s, p, _ := screenTerminal(t, "claude-final-confirm", "claude")
	final := screenprompt.Parse("claude", screenpromptLines(t, "claude-final-confirm"))
	s.app.Do(func() {
		p.PollProcess()
		pid := p.Snapshot().FgPID
		if pid <= 0 {
			t.Error("missing real child PID")
			return
		}
		process, err := os.FindProcess(pid)
		if err != nil {
			t.Error(err)
			return
		}
		if err = process.Kill(); err != nil {
			t.Error(err)
			return
		}
		waitPromptCondition(t, func() bool { return p.Snapshot().Dead })
		// The app loop is held here, so the closed real slave remains addressable
		// until this callback returns. Its PTY write must fail without marking Submit.
		f := &screenAnswerFlow{name: final.Flow, total: 2, answered: map[int]bool{0: true, 1: true}}
		s.screenPrompts.flows = map[int]*screenAnswerFlow{1: f}
		s.submitScreenFlow(1, final)
		if f.submitted {
			t.Error("failed real PTY write marked submitted")
		}
	})
}

func TestScreenFlowFinishesAndSubmitsWhenWatchReplaced(t *testing.T) {
	teststate.Lock(t)
	s, p, input := screenTerminal(t, "claude-second-tab", "claude")
	secondTab := screenDialog(t, "claude-second-tab")
	firstTab := strings.Replace(secondTab, "☒ Sections  ☐ Language", "☐ Sections  ☐ Language", 1)
	firstTab = strings.Replace(firstTab, "Which language should the report use?", "Which format should the report use?", 1)
	paintScreen(p, firstTab)
	scanScreen(s)
	d1 := screenRecord(t, s)
	if r := answerScreen(s, d1, "1", nil); r.Err != nil {
		t.Fatalf("answer Q1: %+v", r.Err)
	}
	waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == "1" })

	paintScreen(p, secondTab)
	scanScreen(s)
	scanScreen(s)
	d2 := screenRecord(t, s)
	if r := answerScreen(s, d2, "1", nil); r.Err != nil {
		t.Fatalf("answer Q2: %+v", r.Err)
	}
	waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == "11" })

	// Transition immediately to Review your answers and clear watches before
	// finishScreenFlowAnswer settles, simulating fast UI redraw / watch replacement.
	paintScreen(p, screenDialog(t, "claude-final-confirm"))
	scanScreen(s)
	scanScreen(s)
	waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == "11\r" })
}

func TestScreenFinalSubmitRetriesOnceAfterSettle(t *testing.T) {
	teststate.Lock(t)
	s, _, input := screenTerminal(t, "claude-final-confirm", "claude")
	final := screenprompt.Parse("claude", screenpromptLines(t, "claude-final-confirm"))
	s.app.Do(func() {
		s.screenPrompts.flows = map[int]*screenAnswerFlow{1: {name: final.Flow, total: 2, answered: map[int]bool{0: true, 1: true}}}
		s.submitScreenFlow(1, final)
		s.submitScreenFlow(1, final)
	})
	waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == "\r" })
	s.app.Do(func() {
		s.screenPrompts.flows[1].submittedAt = time.Now().Add(-3 * time.Second)
		s.submitScreenFlow(1, final)
		s.submitScreenFlow(1, final)
	})
	waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == "\r\r" })
}
