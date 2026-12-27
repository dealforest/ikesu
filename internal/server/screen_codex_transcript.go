package server

import (
	"encoding/json"
	"fmt"
	"os"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/runtime"
	"github.com/kazuph/ikesu/internal/screenprompt"
	"github.com/kazuph/ikesu/internal/session"
)

var codexQuestionPosition = regexp.MustCompile(`Question\s+(\d+)/(\d+)`)
var codexCountdownSuffix = regexp.MustCompile(`\n\nauto-resolves in(?: [hms :.]+)?$`)

const lateCodexQuestionBody = "Codex は空の答えで先に進みました。答えると会話で届けます"

type codexBinding struct {
	path     string
	question session.CodexQuestion
	identity string
}

type lateCodexQuestion struct {
	pid          int
	w            *screenPromptWatch
	delivery     *api.DecisionDelivery
	checking     bool
	sent         bool
	offset       int64
	fileInfo     os.FileInfo
	recoveryText string
}

type codexStateResult struct {
	state     session.CodexAnswerState
	nextCall  bool
	questions []session.CodexQuestion
}

const codexSessionChanged session.CodexAnswerState = "session_changed"

func codexQuestionScan(binding codexBinding, prompt *screenprompt.Prompt, questions []session.CodexQuestion) codexStateResult {
	next, ok := chooseCodexQuestion(prompt, questions)
	return codexStateResult{state: boundCodexState(binding.question, questions), nextCall: ok && next.CallID != binding.question.CallID, questions: questions}
}

func (s *Server) withLateDelivery(d api.Decision) api.Decision {
	late := s.screenPrompts.late[d.DecisionID]
	if late == nil {
		late = s.screenPrompts.verifying[d.DecisionID]
	}
	if late != nil && late.delivery != nil {
		copy := *late.delivery
		d.Delivery = &copy
	}
	return d
}

// heldDeliveries copies the deliveries that withLateDelivery would give, by
// decision. One that has moved to the store is there as nil.
func (s *Server) heldDeliveries() map[string]*api.DecisionDelivery {
	held := map[string]*api.DecisionDelivery{}
	for id := range s.screenPrompts.mailed {
		held[id] = nil
	}
	for _, questions := range []map[string]*lateCodexQuestion{s.screenPrompts.verifying, s.screenPrompts.late} {
		for id := range questions {
			if d := s.withLateDelivery(api.Decision{DecisionID: id}); d.Delivery != nil {
				held[id] = d.Delivery
			}
		}
	}
	return held
}

func (s *Server) finishVerifyingDelivery(id string, old *lateCodexQuestion, reason string) {
	if s.screenPrompts.late == nil {
		s.screenPrompts.late = map[string]*lateCodexQuestion{}
	}
	s.screenPrompts.late[id] = old
	delete(s.screenPrompts.verifying, id)
	if reason != "" {
		s.setLateDelivery(id, "failed", reason)
	}
	s.pushDecisionProjection()
}

func codexAnswerMatches(d api.Decision, bound session.CodexQuestion, questions []session.CodexQuestion) bool {
	if d.Answer == nil {
		return false
	}
	var want []string
	if d.Answer.Text != nil {
		want = []string{*d.Answer.Text}
	} else if d.Answer.OptionID != nil {
		for _, option := range d.Options {
			if option.ID == *d.Answer.OptionID {
				want = []string{option.Label}
				break
			}
		}
	}
	if len(want) == 0 {
		return false
	}
	for _, q := range questions {
		if q.SessionID != bound.SessionID || q.CallID != bound.CallID || q.ID != bound.ID {
			continue
		}
		if d.Answer.Text != nil && len(q.Answers) == 2 && q.Answers[0] == "None of the above" && q.Answers[1] == "user_note: "+*d.Answer.Text {
			return true
		}
		if len(q.Answers) != len(want) {
			return false
		}
		for i := range want {
			if q.Answers[i] != want[i] {
				return false
			}
		}
		return true
	}
	return false
}

func lateCodexAnswerText(d api.Decision, answer api.DecisionAnswer) (string, error) {
	ids := answer.OptionIDs
	if len(ids) == 0 && answer.OptionID != nil {
		ids = []string{*answer.OptionID}
	}
	labels := make([]string, 0, len(ids))
	for _, id := range ids {
		found := false
		for _, option := range d.Options {
			if option.ID == id {
				labels = append(labels, option.Label)
				found = true
				break
			}
		}
		if !found {
			return "", fmt.Errorf("unknown answer option %q", id)
		}
	}
	value := strings.Join(labels, "、")
	if answer.Text != nil && *answer.Text != "" {
		if value == "" {
			value = *answer.Text
		} else {
			value += "（メモ：" + *answer.Text + "）"
		}
	}
	if value == "" {
		return "", fmt.Errorf("empty answer")
	}
	return "さっきの質問『" + d.Title + "』への回答：" + value, nil
}

func (s *Server) retainLateCodexQuestion(pid int, w *screenPromptWatch) bool {
	store, err := s.db()
	if err != nil {
		s.app.SetConfigWarning("late question: " + err.Error())
		return false
	}
	p := screenDisplayParams(w)
	body := lateCodexQuestionBody
	if p.Body != nil && *p.Body != "" && *p.Body != body && !strings.HasPrefix(*p.Body, "auto-resolves in ") {
		original := strings.TrimSuffix(*p.Body, "\n\n"+body)
		body = original + "\n\n" + body
	}
	p.Body = &body
	d, changed, err := store.UpdatePendingScreenDecision(w.decisionID, p)
	if err != nil {
		s.app.SetConfigWarning("late question: " + err.Error())
		return false
	}
	if d.Status != "pending" {
		w.resolved = true
		return true
	}
	if s.screenPrompts.late == nil {
		s.screenPrompts.late = map[string]*lateCodexQuestion{}
	}
	s.screenPrompts.late[w.decisionID] = &lateCodexQuestion{pid: pid, w: w}
	if changed {
		s.invalidatePendingDecisions()
	}
	s.syncDecisionAttention()
	s.pushDecisionProjection()
	return true
}

func (s *Server) closeCodexAnsweredElsewhere(w *screenPromptWatch) {
	store, err := s.db()
	if err == nil {
		params := screenDisplayParams(w)
		body := "ほかで回答済み"
		params.Body = &body
		var changed bool
		_, changed, err = store.UpdatePendingScreenDecision(w.decisionID, params)
		if changed {
			s.invalidatePendingDecisions()
		}
	}
	if err != nil {
		s.app.SetConfigWarning("screen question: " + err.Error())
		return
	}
	s.cancelScreenPrompt(w)
}

// A single call can contain several questions, including ones the terminal
// never displayed before the empty result. Retain each independently.
func (s *Server) retainOtherEmptyCodexQuestions(pid int, w *screenPromptWatch, questions []session.CodexQuestion) {
	store, err := s.db()
	if err != nil {
		s.app.SetConfigWarning("late question: " + err.Error())
		return
	}
	original, err := store.Decision(w.decisionID)
	if err != nil || original.Origin == nil {
		return
	}
	for _, q := range questions {
		if q.SessionID != w.codex.question.SessionID || q.CallID != w.codex.question.CallID || q.ID == w.codex.question.ID || q.State != session.CodexEmpty {
			continue
		}
		raw, err := json.Marshal([]string{q.SessionID, q.CallID, q.ID})
		if err != nil {
			continue
		}
		identity := string(raw)
		_, found, err := store.ScreenQuestionDecisionAny(fmtPaneID(pid), identity)
		if err != nil {
			s.app.SetConfigWarning("late question: " + err.Error())
			continue
		}
		if found {
			continue
		}
		body := lateCodexQuestionBody
		label := fmt.Sprintf("Question %d/%d", q.Index+1, q.Total)
		params := api.DecisionCreateParams{Kind: "agent_prompt", Title: q.Question, Body: &body, QuestionLabel: &label, AllowText: true, Origin: original.Origin}
		for i, option := range q.Options {
			description := option.Description
			params.Options = append(params.Options, api.DecisionOption{ID: strconv.Itoa(i + 1), Label: option.Label, Role: "other", Description: &description})
		}
		d, err := store.CreateScreenDecision(params, time.Now(), fmtPaneID(pid), identity)
		if err != nil {
			s.app.SetConfigWarning("late question: " + err.Error())
			continue
		}
		binding := *w.codex
		binding.question, binding.identity = q, identity
		if s.screenPrompts.late == nil {
			s.screenPrompts.late = map[string]*lateCodexQuestion{}
		}
		s.screenPrompts.late[d.DecisionID] = &lateCodexQuestion{pid: pid, w: &screenPromptWatch{decisionID: d.DecisionID, codex: &binding}}
		s.decisionChanged("decision_created", d)
	}
}

func boundCodexState(bound session.CodexQuestion, questions []session.CodexQuestion) session.CodexAnswerState {
	var state session.CodexAnswerState
	for _, q := range questions {
		if q.SessionID != bound.SessionID || q.CallID != bound.CallID || q.ID != bound.ID {
			continue
		}
		if state != "" {
			return ""
		}
		state = q.State
	}
	return state
}

func pollBoundCodexState(w *screenPromptWatch, pane *runtime.Pane) (session.CodexAnswerState, bool, bool, []session.CodexQuestion) {
	if w.codex == nil {
		return "", true, false, nil
	}
	if w.codexStateResult == nil {
		result := make(chan codexStateResult, 1)
		w.codexStateResult = result
		binding := *w.codex
		prompt := *w.prompt
		anchorGroup, anchorStart := w.codexAnchorGroup, w.codexAnchorStart
		prompt.Params.Options = append(prompt.Params.Options[:0:0], w.prompt.Params.Options...)
		go func() {
			questions, err := session.ReadCodexQuestions(binding.path, binding.question.SessionID)
			scan := codexStateResult{}
			if err == nil {
				scan = codexQuestionScan(binding, &prompt, questions)
			}
			if scan.state == session.CodexEmpty || scan.state == session.CodexAnswered {
				result <- scan
				return
			}
			if pane != nil {
				job := pane.ForegroundJob()
				started, ok := session.ProcessStart(job)
				if anchorGroup != 0 && (job.ProcessGroupID != 0 && job.ProcessGroupID != anchorGroup || ok && !started.Equal(anchorStart)) {
					result <- codexStateResult{state: codexSessionChanged}
					return
				}
				agent := foregroundAgent(pane)
				if agent != "" && agent != "codex" {
					result <- codexStateResult{state: codexSessionChanged}
					return
				}
				if agent == "codex" {
					path, id, err := session.OpenCodexRollout(pane.ForegroundJob())
					if err == nil && (path != binding.path || id != binding.question.SessionID) {
						result <- codexStateResult{state: codexSessionChanged}
						return
					}
				}
			}
			result <- scan
		}()
		return "", false, false, nil
	}
	select {
	case result := <-w.codexStateResult:
		w.codexStateResult = nil
		return result.state, true, result.nextCall, result.questions
	default:
		return "", false, false, nil
	}
}

func (s *Server) scanVerifyingCodexQuestions() {
	for id, old := range s.screenPrompts.verifying {
		if old.recoveryText != "" && !old.w.deliveryFinished {
			continue
		}
		pane := s.sup.Get(old.pid)
		if (pane == nil || pane.Snapshot().Dead) && old.delivery == nil {
			s.cancelScreenPrompt(old.w)
			delete(s.screenPrompts.verifying, id)
			continue
		}
		if old.w.codex == nil {
			if old.w.codexAnchorPath != "" {
				s.waitCodexBinding(old.pid, old.w)
			}
			continue
		}
		var current *runtime.Pane
		if old.delivery != nil {
			current = pane
		}
		state, ready, _, questions := pollBoundCodexState(old.w, current)
		if !ready {
			continue
		}
		if old.delivery != nil && (pane == nil || pane.Snapshot().Dead) && state != session.CodexEmpty && state != session.CodexAnswered {
			s.finishVerifyingDelivery(id, old, "ペインが閉じました")
			continue
		}
		if state == session.CodexEmpty || state == session.CodexAnswered {
			s.retainOtherEmptyCodexQuestions(old.pid, old.w, questions)
		}
		switch state {
		case codexSessionChanged:
			s.finishVerifyingDelivery(id, old, "元の Codex セッションが変わりました")
		case session.CodexEmpty:
			if old.recoveryText != "" {
				s.finishVerifyingDelivery(id, old, "")
				continue
			}
			if s.retainLateCodexQuestion(old.pid, old.w) {
				delete(s.screenPrompts.verifying, id)
			}
		case session.CodexAnswered:
			if old.delivery != nil {
				d, err := s.store.Decision(id)
				if err == nil && old.w.deliveryErr == nil && codexAnswerMatches(d, old.w.codex.question, questions) {
					s.finishVerifyingDelivery(id, old, "")
					s.setLateDelivery(id, "delivered", "")
				} else {
					s.finishVerifyingDelivery(id, old, "Codex には別の回答が記録されたか、送信を確認できませんでした")
				}
				continue
			}
			if old.recoveryText == "" {
				s.closeCodexAnsweredElsewhere(old.w)
			}
			delete(s.screenPrompts.verifying, id)
		case session.CodexPending:
		}
	}
}

type codexBindingResult struct {
	binding         *codexBinding
	path, sessionID string
	start           time.Time
	group           int
}

// The verified record includes the selected label and its description after
// the question. It is evidence of completion only for an existing decision.
func verifiedCodexAnswer(p *screenprompt.Prompt, q session.CodexQuestion, created int64) bool {
	if !q.Verified || q.State != session.CodexAnswered || len(q.Answers) != 1 || created <= 0 || q.Timestamp.UnixMilli() < created || p.Params.QuestionLabel == nil {
		return false
	}
	pos := codexQuestionPosition.FindStringSubmatch(*p.Params.QuestionLabel)
	if len(pos) != 3 || pos[1] != strconv.Itoa(q.Index+1) || pos[2] != strconv.Itoa(q.Total) {
		return false
	}
	for _, o := range p.Params.Options {
		if compactQuestion(o.Label) != compactQuestion(q.Answers[0]) {
			continue
		}
		suffix := o.Label
		if o.Description != nil && *o.Description != "" {
			suffix += ": " + *o.Description
		}
		question, selected, ok := strings.Cut(strings.TrimSpace(q.Question), "\n"+q.Answers[0])
		if ok && compactQuestion(q.Answers[0]+selected) == compactQuestion(suffix) && matchesCodexQuestionText(p.Params, question) {
			return true
		}
	}
	return false
}

func uniqueVerifiedCodexAnswer(d api.Decision, q session.CodexQuestion, pending []api.Decision, visible *screenprompt.Prompt) bool {
	if visible != nil && visible.CodexQuestion && verifiedCodexAnswer(visible, q, d.CreatedUnixMS) {
		return false
	}
	for _, other := range pending {
		if other.DecisionID == d.DecisionID || !codexScreenQuestion(other) || other.Origin.PaneID != d.Origin.PaneID {
			continue
		}
		if _, ok := restoredCodexMatch(other, []session.CodexQuestion{q}, ""); ok {
			return false
		}
	}
	return true
}

func readCodexBinding(pane *runtime.Pane, prompt *screenprompt.Prompt, cutoff int64) codexBindingResult {
	if pane == nil || pane.Snapshot().Dead || foregroundAgent(pane) != "codex" {
		return codexBindingResult{}
	}
	job := pane.ForegroundJob()
	start, ok := session.ProcessStart(job)
	if !ok {
		return codexBindingResult{}
	}
	path, id, err := session.OpenCodexRollout(job)
	if err != nil {
		return codexBindingResult{}
	}
	questions, readErr := session.ReadCodexQuestions(path, id)
	current := pane.ForegroundJob()
	currentStart, ok := session.ProcessStart(current)
	if !ok || current.ProcessGroupID != job.ProcessGroupID || !currentStart.Equal(start) || foregroundAgent(pane) != "codex" {
		return codexBindingResult{}
	}
	currentPath, currentID, err := session.OpenCodexRollout(current)
	if err != nil || currentPath != path || currentID != id {
		return codexBindingResult{}
	}
	result := codexBindingResult{path: path, sessionID: id, start: start, group: job.ProcessGroupID}
	if readErr != nil {
		return result
	}
	var q session.CodexQuestion
	if cutoff == 0 {
		var ok bool
		q, ok = chooseCodexQuestion(prompt, questions)
		if !ok {
			return result
		}
	} else {
		count := 0
		for _, candidate := range questions {
			if candidate.Verified {
				if verifiedCodexAnswer(prompt, candidate, cutoff) {
					q = candidate
					count++
				}
				continue
			}
			if candidate.Timestamp.IsZero() || candidate.Timestamp.UnixMilli() > cutoff {
				continue
			}
			match := candidate
			match.State = session.CodexPending
			if _, ok := chooseCodexQuestion(prompt, []session.CodexQuestion{match}); ok {
				q = candidate
				count++
			}
		}
		if count != 1 {
			return result
		}
	}
	identity, _ := json.Marshal([]string{id, q.CallID, q.ID})
	result.binding = &codexBinding{path: path, question: q, identity: string(identity)}
	return result
}

func (s *Server) waitCodexBinding(pid int, w *screenPromptWatch) bool {
	if w.prompt == nil || !w.prompt.CodexQuestion || w.codexChecked {
		return false
	}
	if w.codexResult == nil {
		pane := s.sup.Get(pid)
		// readCodexBinding identifies the process again with fresh scans.
		if pane == nil || observedForegroundAgent(pane) != "codex" {
			return false
		}
		prompt := *w.prompt
		prompt.Params.Options = append(prompt.Params.Options[:0:0], w.prompt.Params.Options...)
		var cutoff int64
		if w.decisionID != "" {
			store, err := s.db()
			if err != nil {
				return false
			}
			d, err := store.Decision(w.decisionID)
			if err != nil || d.Status != "pending" {
				return false
			}
			cutoff = d.CreatedUnixMS
		}
		result := make(chan codexBindingResult, 1)
		w.codexResult = result
		go func() { result <- readCodexBinding(pane, &prompt, cutoff) }()
		return w.decisionID == ""
	}
	select {
	case result := <-w.codexResult:
		w.codexResult = nil
		if w.codexAnchorPath == "" && result.path != "" && w.decisionID == "" {
			w.codexAnchorPath, w.codexAnchorSession, w.codexAnchorStart, w.codexAnchorGroup = result.path, result.sessionID, result.start, result.group
		}
		if result.binding == nil {
			return false
		}
		if w.decisionID != "" {
			if w.codexAnchorPath == "" || result.path != w.codexAnchorPath || result.sessionID != w.codexAnchorSession || result.group != w.codexAnchorGroup || !result.start.Equal(w.codexAnchorStart) {
				return false
			}
			store, err := s.db()
			if err != nil {
				return false
			}
			d, err := store.Decision(w.decisionID)
			if err != nil || d.Status != "pending" || result.binding.question.Timestamp.IsZero() || !result.binding.question.Verified && result.binding.question.Timestamp.UnixMilli() > d.CreatedUnixMS {
				return false
			}
			if result.binding.question.Verified {
				pending, err := store.Decisions("pending")
				if err != nil || !uniqueVerifiedCodexAnswer(d, result.binding.question, pending, s.readScreenPrompt(pid)) {
					return false
				}
				s.closeCodexAnsweredElsewhere(w)
				if w.resolved {
					delete(s.screenPrompts.verifying, d.DecisionID)
				}
				return false
			}
			if err := store.BindScreenQuestion(d.DecisionID, fmtPaneID(pid), result.binding.identity); err != nil {
				existing, found, lookupErr := store.ScreenQuestionDecision(fmtPaneID(pid), result.binding.identity)
				if lookupErr != nil || !found {
					return false
				}
				old := &screenPromptWatch{decisionID: d.DecisionID}
				s.cancelScreenPrompt(old)
				if !old.resolved {
					return false
				}
				w.decisionID = existing.DecisionID
			}
		}
		w.codex, w.codexChecked = result.binding, true
		if w.decisionID != "" {
			s.reconcileCodexScreenPrompt(pid, w, true)
		}
		return false
	default:
		return w.decisionID == ""
	}
}

// Match only the unique unanswered call whose visible position and content agree.
func chooseCodexQuestion(p *screenprompt.Prompt, questions []session.CodexQuestion) (session.CodexQuestion, bool) {
	var found session.CodexQuestion
	if p == nil || !p.CodexQuestion || p.Params.QuestionLabel == nil {
		return found, false
	}
	position := codexQuestionPosition.FindStringSubmatch(*p.Params.QuestionLabel)
	if len(position) != 3 {
		return found, false
	}
	index, err1 := strconv.Atoi(position[1])
	total, err2 := strconv.Atoi(position[2])
	if err1 != nil || err2 != nil {
		return found, false
	}
	matched := false
	for _, q := range questions {
		if q.State != session.CodexPending || q.Index+1 != index || q.Total != total || !matchesCodexQuestionText(p.Params, q.Question) || len(p.Params.Options) != len(q.Options) {
			continue
		}
		same := true
		for i, option := range p.Params.Options {
			if compactQuestion(option.Label) != compactQuestion(q.Options[i].Label) || option.Description != nil && compactQuestion(*option.Description) != compactQuestion(q.Options[i].Description) {
				same = false
				break
			}
		}
		if !same {
			continue
		}
		if matched {
			return session.CodexQuestion{}, false
		}
		found, matched = q, true
	}
	return found, matched
}

func matchesCodexQuestionText(p api.DecisionCreateParams, question string) bool {
	if p.Body == nil {
		return compactQuestion(p.Title) == compactQuestion(question)
	}
	body := strings.TrimSpace(*p.Body)
	body = strings.TrimSpace(strings.TrimSuffix(body, "\n\n"+lateCodexQuestionBody))
	body = strings.TrimSpace(codexCountdownSuffix.ReplaceAllString(body, ""))
	if strings.HasPrefix(body, p.Title+"\n\n") || body == p.Title {
		return compactQuestion(body) == compactQuestion(question)
	}
	return compactQuestion(p.Title) == compactQuestion(question)
}
