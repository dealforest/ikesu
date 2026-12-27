package server

import (
	"fmt"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/dispatch"
	"github.com/kazuph/ikesu/internal/runtime"
	"github.com/kazuph/ikesu/internal/session"
)

// Only Codex question screens can become messages. Never translate a guard,
// tool permission, MCP approval or another machine's decision into text.
func codexScreenQuestion(d api.Decision) bool {
	o := d.Origin
	return d.Kind == "agent_prompt" && screenOrigin(d) && o.Agent == "codex" && o.Tool == "" && !o.OutsidePane &&
		(o.Machine == "" || o.Machine == "local") && d.QuestionLabel != nil && codexQuestionPosition.MatchString(*d.QuestionLabel)
}

func (s *Server) canReuseCodexQuestion(d api.Decision, w *screenPromptWatch) bool {
	id := d.DecisionID
	if s.screenPrompts.late[id] != nil || s.screenPrompts.verifying[id] != nil {
		return false
	}
	saved, err := s.store.CodexQuestionSession(id)
	if err != nil {
		return false
	}
	if saved == "" {
		return w.codexAnchorStart.IsZero() || w.codexAnchorStart.Before(time.UnixMilli(d.CreatedUnixMS))
	}
	if w.codex != nil {
		return w.codex.question.SessionID == saved
	}
	return w.codexAnchorSession == saved
}

func sameCodexAnswer(d api.Decision, p api.DecisionAnswerParams) bool {
	if d.Status != "answered" || d.Answer == nil || d.Delivery == nil || !codexScreenQuestion(d) {
		return false
	}
	a, err := dispatch.ValidateDecisionAnswer(d, p)
	if err != nil {
		return false
	}
	text, err := lateCodexAnswerText(d, a)
	return err == nil && strings.ReplaceAll(text, "\r\n", "\n") == d.Delivery.Text
}

func currentCodexSession(pane *runtime.Pane) string {
	if pane == nil || pane.Snapshot().Dead || foregroundAgent(pane) != "codex" {
		return ""
	}
	_, id, err := session.OpenCodexRollout(pane.ForegroundJob())
	if err != nil {
		return ""
	}
	return id
}

// Pre-upgrade, unbound notifications have no stored call or session. Accept
// them only from the same foreground Codex process that predates the question.
func (s *Server) codexAnswerTarget(pid int, d api.Decision) (string, error) {
	saved, err := s.store.CodexQuestionSession(d.DecisionID)
	if err != nil {
		return "", err
	}
	pane := s.sup.Get(pid)
	id := currentCodexSession(pane)
	stale := &api.Error{Code: api.ErrDecisionStale, Message: "元の Codex セッションを確認できません"}
	if id == "" || saved != "" && saved != id {
		return "", stale
	}
	if saved == "" {
		// An in-memory watch may predate persistence of session-only bindings.
		w := s.screenPrompts.watches[pid]
		if old := s.screenPrompts.verifying[d.DecisionID]; old != nil {
			w = old.w
		}
		if w != nil && w.decisionID == d.DecisionID && w.codexAnchorSession != "" && w.codexAnchorSession != id {
			return "", stale
		}
		start, ok := session.ProcessStart(pane.ForegroundJob())
		if !ok || !start.Before(time.UnixMilli(d.CreatedUnixMS)) {
			return "", stale
		}
	}
	return id, nil
}

func (s *Server) queueCodexAnswer(pid int, d api.Decision, p *api.DecisionAnswerParams) (api.Decision, error) {
	var answer api.DecisionAnswer
	if p != nil {
		var err error
		answer, err = dispatch.ValidateDecisionAnswer(d, *p)
		if err != nil {
			return d, err
		}
	} else if d.Answer != nil {
		answer = *d.Answer
	}
	if !d.MultiSelect && len(answer.OptionIDs) > 1 {
		return d, &api.Error{Code: "screen_prompt_unsupported", Message: "single-choice screen cannot submit multiple options"}
	}
	text, err := lateCodexAnswerText(d, answer)
	if err != nil {
		return d, err
	}
	text = strings.ReplaceAll(text, "\r\n", "\n")
	if !safeLateAnswer(text) {
		return d, &api.Error{Code: api.ErrInvalidRequest, Message: "回答に送信できない制御文字が含まれています"}
	}
	id, err := s.codexAnswerTarget(pid, d)
	if err != nil {
		return d, err
	}
	d, err = s.store.QueueCodexAnswer(d.DecisionID, p, time.Now(), id, s.app.State().PaneGeneration(pid), text)
	if err != nil {
		return d, err
	}
	if s.screenPrompts.mailed == nil {
		s.screenPrompts.mailed = map[string]bool{}
	}
	s.screenPrompts.mailed[d.DecisionID] = true
	delete(s.screenPrompts.verifying, d.DecisionID)
	delete(s.screenPrompts.late, d.DecisionID)
	if w := s.screenPrompts.watches[pid]; w != nil && w.decisionID == d.DecisionID {
		w.resolved = true
	}
	s.invalidateJobCache()
	if p != nil {
		s.decisionChanged("decision_resolved", d)
	}
	s.flushMailForPane(pid)
	return d, nil
}

func (s *Server) recoverCodexAnswer(pid int, w *screenPromptWatch) bool {
	d, err := s.store.Decision(w.decisionID)
	if err != nil || !codexScreenQuestion(d) || d.Delivery != nil {
		return false
	}
	if _, err = s.queueCodexAnswer(pid, d, nil); err != nil {
		s.app.SetConfigWarning(fmt.Sprintf("Codex answer %s: %v", w.decisionID, err))
		return false
	}
	return true
}
