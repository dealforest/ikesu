package server

import (
	"fmt"
	"os"
	"strings"
	"time"
	"unicode"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/dispatch"
	"github.com/kazuph/ikesu/internal/screenprompt"
)

func screenOrigin(d api.Decision) bool { return d.Origin != nil && d.Origin.Reason == "screen_prompt" }

func agyPromptMatches(orig *screenprompt.Prompt, signature string, current *screenprompt.Prompt, editing bool) bool {
	if current == nil {
		return false
	}
	if current.Signature() == signature {
		return true
	}
	return editing && orig != nil && orig.MatchesClippedAgyEdit(current)
}

// A positive pane ID with no watch selects durable mail instead of screen input.
// Decide from one snapshot so the original cannot be cancelled between reads.
func (s *Server) validateScreenAnswer(d api.Decision, p api.DecisionAnswerParams) (*screenPromptWatch, int, error) {
	if !screenOrigin(d) || d.Status != "pending" {
		return nil, 0, nil
	}
	pid, _, _, ok := s.findPane(d.Origin.PaneID)
	w := s.screenPrompts.watches[pid]
	current := s.readScreenPrompt(pid)
	if ok && s.cfg.ScreenPrompts() && codexScreenQuestion(d) {
		if s.screenPrompts.late[d.DecisionID] != nil || s.screenPrompts.verifying[d.DecisionID] != nil || w == nil || w.decisionID != d.DecisionID || current == nil || !current.CodexQuestion || current.Signature() != w.signature {
			return nil, pid, nil
		}
		if w.codexAnchorSession != "" && currentCodexSession(s.sup.Get(pid)) != w.codexAnchorSession {
			return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "元の Codex セッションが変わりました"}
		}
	}
	if typing := s.screenPrompts.answering[pid]; ok && typing != nil {
		// One answer at a time: the keys of two could not be told apart.
		return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "前の回答をこのペインへ送っています。少し待ってからもう一度送ってください"}
	}
	if s.screenPrompts.verifying[d.DecisionID] != nil {
		return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "waiting for recorded Codex question result"}
	}
	if ok && s.screenUserActive(pid) {
		return nil, 0, &api.Error{Code: "pane_user_active", Message: "pane received external input within the last three seconds"}
	}
	if ok && w != nil && w.prompt != nil && w.prompt.AgyQuestion && current == nil {
		return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "cannot verify the current agy question"}
	}
	if ok && w != nil && w.prompt != nil && w.prompt.CodexQuestion && current == nil {
		return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "cannot verify the current Codex question and notes state"}
	}
	if ok && w != nil && w.prompt != nil && w.prompt.MCPServer != "" && current == nil {
		return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "cannot verify current MCP confirmation"}
	}
	if ok && w != nil && w.decisionID == d.DecisionID && w.transcriptID != "" {
		if current == nil {
			return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "cannot verify the recorded question against the current screen"}
		}
		id, _, matched, _, _, unread := s.claudeTranscriptPrompt(pid, current)
		if unread {
			return nil, 0, &api.Error{Code: errClaudeTranscriptUnread, Message: "cannot verify the recorded question against the current screen"}
		}
		if !matched || id != w.transcriptID {
			return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "cannot verify the recorded question against the current screen"}
		}
		w.signature = current.Signature()
		s.applyClaudeTranscriptFlow(pid, current, id)
	}
	if ok && w != nil && w.decisionID == d.DecisionID && w.transcriptID == "" && current != nil {
		if w.claudeSessionID != "" {
			pane := s.sup.Get(pid)
			if pane == nil {
				return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "cannot verify recorded question context"}
			}
			sessionID, currentStart, valid := observedClaudeSession(pane)
			if !valid || sessionID != w.claudeSessionID || currentStart.UnixMilli() != w.claudeSessionStart.UnixMilli() {
				return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "recorded question context changed"}
			}
		}
		if s.store.Opened() {
			paneID, expected, start, found, err := s.store.ClaudeScreenContext(d.DecisionID)
			if err != nil {
				return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "cannot verify recorded question context"}
			}
			if found {
				pane := s.sup.Get(pid)
				if pane == nil {
					return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "cannot verify recorded question context"}
				}
				sessionID, currentStart, valid := observedClaudeSession(pane)
				if !valid || paneID != fmtPaneID(pid) || sessionID != expected || currentStart.UnixMilli() != start.UnixMilli() {
					return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "recorded question context changed"}
				}
			}
		}
		id, params, matched, unverified, resolved, unread := s.claudeTranscriptPrompt(pid, current)
		if unread {
			return nil, 0, &api.Error{Code: errClaudeTranscriptUnread, Message: "cannot verify the recorded question against the current screen"}
		}
		if unverified || resolved {
			return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "cannot verify the recorded question against the current screen"}
		}
		if matched {
			if !s.claudeDecisionMatchesIdentity(pid, d.DecisionID, id, s.claudeTranscriptScan(pid).read) {
				return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "recorded question does not match this decision"}
			}
			store, err := s.db()
			if err == nil {
				err = store.BindScreenQuestion(d.DecisionID, fmtPaneID(pid), id)
			}
			if err != nil {
				return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "cannot bind recorded question to this decision"}
			}
			w.transcriptID, w.displayParams = id, &params
			s.applyClaudeTranscriptFlow(pid, current, id)
		}
	}
	damaged := current == nil && s.hasScreenOptions(pid)
	if ok && w != nil && w.decisionID == d.DecisionID && w.waitAskRedraw(current, damaged, time.Now()) {
		return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "質問を再確認しています。少し待ってからもう一度送ってください"}
	}
	if !ok || w == nil || w.decisionID != d.DecisionID || !s.cfg.ScreenPrompts() || current != nil && current.Signature() != w.signature || current == nil && (!w.lastMatched || !damaged || w.freeTextAsk()) || s.sup.Get(pid) == nil || s.sup.Get(pid).Snapshot().Dead {
		if w == nil {
			w = &screenPromptWatch{decisionID: d.DecisionID}
		}
		if w.decisionID == d.DecisionID {
			s.cancelScreenPrompt(w)
		}
		return nil, 0, &api.Error{Code: api.ErrDecisionStale, Message: "screen prompt no longer matches this decision"}
	}
	if current != nil {
		w.prompt = current
	}
	if d.ExpiresUnixMS != nil && w.prompt.Params.Origin != nil && w.prompt.Params.Origin.Tool != "" {
		w.permissionDeadline = time.UnixMilli(*d.ExpiresUnixMS)
	}
	// A question of several (Flow) has the same write-in: number keys would type into it.
	if (w.freeTextAsk() || w.prompt.Flow != "") && w.prompt.TextOpen {
		return nil, 0, &api.Error{Code: "screen_prompt_unsupported", Message: "Claude Codeで入力中の回答を送信するか、Escで入力を閉じてください"}
	}
	if (w.prompt.CodexQuestion || w.prompt.AgyQuestion) && w.prompt.TextOpen && p.Text == nil {
		return nil, 0, &api.Error{Code: "screen_prompt_unsupported", Message: "close Codex notes before choosing a numbered option"}
	}
	answer, err := dispatch.ValidateDecisionAnswer(d, p)
	if err != nil {
		return nil, 0, err
	}
	if d.MultiSelect && (w.prompt.Progress < 0 || w.prompt.Cursor < 0) {
		return nil, 0, &api.Error{Code: "screen_prompt_unsupported", Message: "multi-select prompt has no supported cursor or Next/Submit row"}
	}
	if w.prompt.Final && w.prompt.Cursor < 0 {
		return nil, 0, &api.Error{Code: "screen_prompt_unsupported", Message: "final confirmation prompt has no supported cursor row"}
	}
	if d.MultiSelect && w.prompt.TextID != "" && w.prompt.Checked[w.prompt.TextID] && p.Text == nil {
		// The checked free input would be submitted with the answer. Refuse
		// before the answer is recorded so the decision stays pending.
		return nil, 0, &api.Error{Code: "screen_prompt_unsupported", Message: "free input is already selected on screen"}
	}
	if !d.MultiSelect && len(answer.OptionIDs) > 1 {
		return nil, 0, &api.Error{Code: "screen_prompt_unsupported", Message: "single-choice screen cannot submit multiple options"}
	}
	if w.prompt.AgyQuestion && p.Text != nil && (strings.TrimSpace(*p.Text) == "" || strings.IndexFunc(*p.Text, func(r rune) bool { return unicode.IsControl(r) && r != '\n' }) >= 0 || answer.OptionID != nil) {
		return nil, 0, &api.Error{Code: "screen_prompt_unsupported", Message: "agy write-in requires safe nonempty text without an option"}
	}
	if w.prompt.AgyQuestion && w.prompt.TextOpen {
		return nil, 0, &api.Error{Code: "screen_prompt_unsupported", Message: "agy editor is already open"}
	}
	if p.Text != nil && w.prompt.TextID == "" && !(w.prompt.Params.Origin != nil && w.prompt.Params.Origin.Tool != "") {
		return nil, 0, &api.Error{Code: "screen_prompt_unsupported", Message: "free input row is unavailable"}
	}
	if p.Text != nil && w.prompt.Params.Origin != nil && w.prompt.Params.Origin.Tool != "" {
		rejected := false
		for _, option := range d.Options {
			if answer.OptionID != nil && option.ID == *answer.OptionID && option.Role == "reject" {
				rejected = true
			}
		}
		if !rejected || *p.Text == "" || strings.IndexFunc(*p.Text, func(r rune) bool { return unicode.IsControl(r) && r != '\n' }) >= 0 {
			return nil, 0, &api.Error{Code: "screen_prompt_unsupported", Message: "feedback requires No and safe text"}
		}
	}
	return w, pid, nil
}

func (s *Server) startScreenAnswer(pid int, w *screenPromptWatch, answer api.DecisionAnswer) {
	result := make(chan error, 1)
	w.delivery = result
	if s.screenPrompts.answering == nil {
		s.screenPrompts.answering = map[int]*screenPromptWatch{}
	}
	s.screenPrompts.answering[pid] = w
	w.resolved = true
	if w.prompt.CodexQuestion && w.codex != nil && w.codex.identity != "" && s.store.Opened() {
		identity, err := s.store.ScreenQuestionIdentity(w.decisionID)
		if err == nil && identity == w.codex.identity {
			d, err := s.store.Decision(w.decisionID)
			if err == nil {
				if text, err := lateCodexAnswerText(d, answer); err == nil {
					if s.screenPrompts.verifying == nil {
						s.screenPrompts.verifying = map[string]*lateCodexQuestion{}
					}
					s.screenPrompts.verifying[w.decisionID] = &lateCodexQuestion{pid: pid, w: w, recoveryText: text, delivery: &api.DecisionDelivery{Status: "pending", Text: text}}
				}
			}
		}
	}
	recovering := s.screenPrompts.verifying[w.decisionID] != nil && s.screenPrompts.verifying[w.decisionID].delivery != nil
	s.beginScreenFlowAnswer(pid, w)
	prompt := w.prompt
	signature := w.signature
	recorded := w.transcriptID != ""
	w.editingText = (prompt.Params.MultiSelect || prompt.CodexQuestion || prompt.AgyQuestion || prompt.Params.Origin != nil && prompt.Params.Origin.Tool != "") && answer.Text != nil
	go func() {
		err := s.deliverScreenAnswer(pid, signature, prompt, answer, recorded)
		s.app.Do(func() {
			w.editingText = false
			w.deliveryFinished = true
			s.screenAnswerTyped(pid, w)
			w.deliveryErr = err
			if err != nil && prompt.CodexQuestion && s.cfg.ScreenPrompts() {
				current := s.readScreenPrompt(pid)
				if (current == nil || !current.CodexQuestion || current.Signature() != signature) && s.recoverCodexAnswer(pid, w) {
					err = nil
				}
			}
			s.finishScreenFlowAnswer(pid, w, prompt, err)
		})
		if err != nil && !recovering {
			message := fmt.Sprintf("screen prompt input failed: decision=%s pane=%s: %v", w.decisionID, fmtPaneID(pid), err)
			fmt.Fprintln(os.Stderr, "ikesu: "+message)
			s.app.Do(func() {
				s.app.SetConfigWarning(message)
				s.app.ShowToast("画面への回答送信に失敗", fmt.Sprintf("ペイン %s: %v", fmtPaneID(pid), err), "info", pid)
			})
		}
		result <- err
	}()
}

// Each write is a separate PTY event; delay reuses the established agent prompt submit interval.
func (s *Server) screenInput(pid int, signature, data string, verify bool, notesOpen *bool) error {
	return s.screenInputChecked(pid, signature, data, verify, notesOpen, nil)
}

func (s *Server) screenInputChecked(pid int, signature, data string, verify bool, notesOpen *bool, cursor *int) error {
	return s.screenInputCheckedPaste(pid, signature, data, verify, notesOpen, cursor, false, nil, nil)
}

// check, when set, inspects the same screen read that the cursor is checked
// against, in the app-loop turn that writes data.
func (s *Server) screenInputCheckedPaste(pid int, signature, data string, verify bool, notesOpen *bool, cursor *int, paste bool, expectedText *string, check func(*screenprompt.Prompt) error) error {
	for try := 1; ; try++ {
		unread, err := s.screenInputOnce(pid, signature, data, verify, notesOpen, cursor, paste, expectedText, check)
		if !unread || try == claudeTranscriptTries {
			return err
		}
		s.refreshClaudeTranscript(pid)
	}
}

// screenInputOnce writes nothing when it reports unread: the transcript has to
// be read again, off the app loop, before the question can be verified.
func (s *Server) screenInputOnce(pid int, signature, data string, verify bool, notesOpen *bool, cursor *int, paste bool, expectedText *string, check func(*screenprompt.Prompt) error) (unread bool, err error) {
	err = fmt.Errorf("server stopped before input delivery")
	s.app.Do(func() {
		pane := s.sup.Get(pid)
		if pane == nil || pane.Snapshot().Dead || !s.cfg.ScreenPrompts() {
			err = fmt.Errorf("pane closed or screen prompts disabled")
			return
		}
		if s.screenUserActive(pid) || s.screenAnswerInterrupted(pid) {
			err = fmt.Errorf("pane_user_active: external input interrupted delivery")
			return
		}
		if w := s.screenPrompts.watches[pid]; w != nil && !w.permissionDeadline.IsZero() && !time.Now().Before(w.permissionDeadline) {
			err = fmt.Errorf("permission expired during input delivery")
			return
		}
		if verify {
			p := s.readScreenPrompt(pid)
			editingAgy := notesOpen != nil && *notesOpen
			var origPrompt *screenprompt.Prompt
			if w := s.screenPrompts.watches[pid]; w != nil {
				origPrompt = w.prompt
			}
			if w := s.screenPrompts.watches[pid]; w != nil && w.codexAnchorSession != "" && currentCodexSession(pane) != w.codexAnchorSession {
				err = fmt.Errorf("Codex session changed during input delivery")
				return
			}
			if !agyPromptMatches(origPrompt, signature, p, editingAgy) {
				err = fmt.Errorf("question changed during input delivery")
				return
			}
			if w := s.screenPrompts.watches[pid]; w != nil && w.transcriptID != "" {
				var id string
				var ok bool
				id, _, ok, _, _, unread = s.claudeTranscriptPrompt(pid, p)
				if !ok || id != w.transcriptID {
					err = fmt.Errorf("recorded question changed during input delivery")
					return
				}
			}
			if cursor != nil && p.Cursor != *cursor {
				err = fmt.Errorf("selected option changed before input delivery")
				return
			}
			if check != nil {
				if err = check(p); err != nil {
					return
				}
			}
			if p.CodexQuestion || p.AgyQuestion {
				expected := notesOpen != nil && *notesOpen
				if p.TextOpen != expected {
					err = fmt.Errorf("text editor state changed during input delivery")
					return
				}
			}
			if expectedText != nil && (!p.AgyQuestion || !p.TextOpen || !agyTextMatches(p.TextValue, *expectedText)) {
				err = fmt.Errorf("agy editor contents changed during input delivery")
				return
			}
		}
		if paste {
			if pane.BracketedPasteMode() {
				data = "\x1b[200~" + data + "\x1b[201~"
			} else if strings.Contains(data, "\n") {
				err = fmt.Errorf("cannot paste multiline agy answer safely")
				return
			}
		}
		watch := s.screenPrompts.watches[pid]
		sequence := watch.answerInputSequence
		_, err = pane.WriteScreenPrompt([]byte(data), &sequence, watch.permissionDeadline)
	})
	return unread, err
}

// screenAnswerTyped notes that the answer to w sends no more keys, so that the
// pane's next question can be answered.
func (s *Server) screenAnswerTyped(pid int, w *screenPromptWatch) {
	if s.screenPrompts.answering[pid] == w {
		delete(s.screenPrompts.answering, pid)
	}
}

// unreadClaudeTranscript reports the pane whose transcript must be read before
// the decision can be answered, or 0. The client is told only that the question
// could not be verified. It runs on the app loop.
func (s *Server) unreadClaudeTranscript(req *api.Request, resp api.Response) int {
	var p api.DecisionAnswerParams
	if resp.Err == nil || resp.Err.Code != errClaudeTranscriptUnread {
		return 0
	}
	resp.Err.Code = api.ErrDecisionStale
	if req.DecodeParams(&p) != nil {
		return 0
	}
	for pid, w := range s.screenPrompts.watches {
		if w.decisionID == p.DecisionID {
			return pid
		}
	}
	return 0
}

// answerAfterReading repeats an answer that needs the pane's transcript, which
// it reads off the app loop. answer runs the whole request again on the loop,
// so an answer, a new question or a closed pane in between is noticed there.
// answer returns the pane that still has to be read, or 0.
func (s *Server) answerAfterReading(pid int, answer func() (unread int)) {
	for try := 1; pid != 0 && try < claudeTranscriptTries; try++ {
		s.refreshClaudeTranscript(pid)
		pid = answer()
	}
}

func (s *Server) screenInputDelay() error {
	timer := time.NewTimer(agentPromptSubmitDelay)
	defer timer.Stop()
	select {
	case <-timer.C:
		return nil
	case <-s.decisions.stopped:
		return fmt.Errorf("server stopped during input delivery")
	}
}

// multiSelectSettle bounds how long a slow terminal may take to show the
// toggled check marks before the answer is refused.
const multiSelectSettle = 3 * time.Second

// waitMultiSelectState waits until the screen shows exactly the desired
// check marks. A slow terminal can still be drawing the last toggle after the
// fixed input delay, so the state is watched instead of read once. A changed
// question fails at once; marks that never match fail after multiSelectSettle.
func (s *Server) waitMultiSelectState(pid int, signature string, desired map[string]bool) (*screenprompt.Prompt, error) {
	deadline := time.Now().Add(multiSelectSettle)
	for {
		var current *screenprompt.Prompt
		s.app.Do(func() { current = s.readScreenPrompt(pid) })
		if current == nil || current.Signature() != signature {
			return nil, fmt.Errorf("question changed after multi-select input")
		}
		matched := true
		for _, o := range current.Params.Options {
			if current.Checked[o.ID] != desired[o.ID] {
				matched = false
				break
			}
		}
		if matched {
			return current, nil
		}
		if !time.Now().Before(deadline) {
			return nil, fmt.Errorf("multi-select check state did not match the answer")
		}
		timer := time.NewTimer(eventWaitPoll)
		select {
		case <-timer.C:
		case <-s.decisions.stopped:
			timer.Stop()
			return nil, fmt.Errorf("server stopped during input delivery")
		}
	}
}

func (s *Server) deliverScreenAnswer(pid int, signature string, prompt *screenprompt.Prompt, answer api.DecisionAnswer, recorded bool) error {
	if prompt.Params.Origin != nil && prompt.Params.Origin.Tool != "" && answer.Text != nil {
		return s.deliverClaudePermissionText(pid, signature, prompt, answer)
	}
	if prompt.MCPServer != "" {
		return s.deliverMCPAnswer(pid, signature, prompt, answer)
	}
	if prompt.AgyQuestion {
		if answer.Text != nil {
			return s.deliverAgyWriteIn(pid, signature, prompt, *answer.Text)
		}
		if answer.OptionID == nil {
			return fmt.Errorf("missing agy option")
		}
		if err := s.navigateScreenRow(pid, signature, *answer.OptionID); err != nil {
			return err
		}
		var current *screenprompt.Prompt
		s.app.Do(func() { current = s.readScreenPrompt(pid) })
		if current == nil || current.Cursor < 0 || current.Cursor >= len(current.Items) || current.Items[current.Cursor] != *answer.OptionID {
			return fmt.Errorf("agy selected row changed")
		}
		return s.screenInputChecked(pid, signature, "\r", true, nil, &current.Cursor)
	}
	if prompt.CodexQuestion {
		return s.deliverCodexQuestionAnswer(pid, signature, prompt, answer)
	}
	if !prompt.Params.MultiSelect {
		if answer.Text == nil {
			if answer.OptionID == nil {
				return fmt.Errorf("missing option")
			}
			if prompt.Final {
				if prompt.Cursor < 0 {
					return fmt.Errorf("final confirmation prompt has no supported cursor row")
				}
				if err := s.navigateScreenRow(pid, signature, *answer.OptionID); err != nil {
					return err
				}
				return s.inputOnRow(pid, signature, *answer.OptionID, "\r", nil)
			}
			verify := recorded || prompt.Params.Origin != nil && prompt.Params.Origin.Tool != ""
			if err := s.screenInput(pid, signature, prompt.Keys[*answer.OptionID], verify, nil); err != nil {
				return err
			}
			if prompt.HasPreview {
				return s.confirmPreviewAnswer(pid, signature, *answer.OptionID)
			}
			return nil
		}
		for index, data := range []string{prompt.TextID, *answer.Text, "\r"} {
			if err := s.screenInput(pid, signature, data, recorded && index == 0, nil); err != nil {
				return err
			}
			if index < 2 {
				if err := s.screenInputDelay(); err != nil {
					return err
				}
			}
		}
		return nil
	}
	ids := answer.OptionIDs
	if len(ids) == 0 && answer.OptionID != nil {
		ids = []string{*answer.OptionID}
	}
	desired := map[string]bool{}
	for _, id := range ids {
		desired[id] = true
	}
	if prompt.TextID != "" && prompt.Checked[prompt.TextID] && answer.Text == nil {
		// A free input already checked on screen would be submitted too.
		return fmt.Errorf("free input is already selected on screen")
	}
	for _, o := range prompt.Params.Options {
		if prompt.Checked[o.ID] == desired[o.ID] {
			continue
		}
		if prompt.SpaceToggle {
			// The footer names Space as the toggle: move to the row and press it.
			if err := s.navigateScreenRow(pid, signature, o.ID); err != nil {
				return err
			}
			if err := s.inputOnRow(pid, signature, o.ID, " ", nil); err != nil {
				return err
			}
		} else if err := s.screenInput(pid, signature, o.ID, true, nil); err != nil {
			return err
		}
		if err := s.screenInputDelay(); err != nil {
			return err
		}
	}
	if answer.Text != nil {
		if err := s.navigateScreenRow(pid, signature, prompt.TextID); err != nil {
			return err
		}
		for _, data := range []string{*answer.Text, "\r"} {
			if err := s.screenInput(pid, signature, data, false, nil); err != nil {
				return err
			}
			if err := s.screenInputDelay(); err != nil {
				return err
			}
		}
	}
	current, err := s.waitMultiSelectState(pid, signature, desired)
	if err != nil {
		return err
	}
	if answer.Text != nil && !current.Checked[prompt.TextID] {
		// Committing edited text leaves the row unchecked. Enter on its
		// focused row selects it; number keys are ignored while editing.
		if err := s.navigateScreenRow(pid, signature, prompt.TextID); err != nil {
			return err
		}
		if err := s.screenInput(pid, signature, "\r", true, nil); err != nil {
			return err
		}
		if err := s.screenInputDelay(); err != nil {
			return err
		}
		s.app.Do(func() { current = s.readScreenPrompt(pid) })
		if current == nil || current.Signature() != signature || !current.Checked[prompt.TextID] {
			return fmt.Errorf("free input was not selected")
		}
	}
	if err := s.navigateScreenRow(pid, signature, "progress"); err != nil {
		return err
	}
	// Press Enter only on the screen where the cursor is on Next/Submit and
	// every check matches the answer, read in the same turn as the write.
	wantText := answer.Text != nil
	return s.inputOnRow(pid, signature, "progress", "\r", func(p *screenprompt.Prompt) error {
		for _, o := range p.Params.Options {
			if p.Checked[o.ID] != desired[o.ID] {
				return fmt.Errorf("multi-select check state changed before submitting")
			}
		}
		if p.TextID != "" && p.Checked[p.TextID] != wantText {
			return fmt.Errorf("free input selection changed before submitting")
		}
		return nil
	})
}

// inputOnRow sends data only while the cursor is on row; the cursor is checked
// in the same app-loop turn as the write.
func (s *Server) inputOnRow(pid int, signature, row, data string, check func(*screenprompt.Prompt) error) error {
	var current *screenprompt.Prompt
	s.app.Do(func() { current = s.readScreenPrompt(pid) })
	if current == nil || current.Signature() != signature {
		return fmt.Errorf("question changed during input delivery")
	}
	target := -1
	for i, id := range current.Items {
		if id == row {
			target = i
		}
	}
	if target < 0 {
		return fmt.Errorf("multi-select row is unavailable")
	}
	return s.screenInputCheckedPaste(pid, signature, data, true, nil, &target, false, nil, check)
}

// Number keys toggle multi-select checks without moving its cursor. Free
// input accepts text only on its focused row, like navigation to Next/Submit.
func (s *Server) navigateScreenRow(pid int, signature, row string) error {
	for {
		var current *screenprompt.Prompt
		s.app.Do(func() { current = s.readScreenPrompt(pid) })
		if current == nil || current.Signature() != signature || (!current.CodexQuestion && !current.AgyQuestion && !current.Final && current.Progress < 0 && (current.Params.Origin == nil || current.Params.Origin.Tool == "")) || current.Cursor < 0 {
			return fmt.Errorf("cannot locate multi-select row")
		}
		target := -1
		for i, id := range current.Items {
			if id == row {
				target = i
			}
		}
		if target < 0 {
			return fmt.Errorf("multi-select row is unavailable")
		}
		if current.Cursor == target {
			return nil
		}
		arrow := "\x1b[B"
		next := current.Cursor + 1
		if target < current.Cursor {
			arrow = "\x1b[A"
			next = current.Cursor - 1
		}
		if err := s.screenInputChecked(pid, signature, arrow, true, nil, &current.Cursor); err != nil {
			return err
		}
		sentAt := time.Now()
		deadline := sentAt.Add(multiSelectSettle)
		nextInput := sentAt.Add(agentPromptSubmitDelay)
		for {
			select {
			case <-s.decisions.stopped:
				return fmt.Errorf("server stopped during input delivery")
			default:
			}
			var after *screenprompt.Prompt
			s.app.Do(func() { after = s.readScreenPrompt(pid) })
			if after == nil || after.Signature() != signature {
				return fmt.Errorf("progress navigation did not advance")
			}
			now := time.Now()
			if after.Cursor == next && !now.Before(nextInput) {
				break
			}
			if !now.Before(deadline) {
				return fmt.Errorf("progress navigation did not advance")
			}
			timer := time.NewTimer(eventWaitPoll)
			select {
			case <-timer.C:
			case <-s.decisions.stopped:
				timer.Stop()
				return fmt.Errorf("server stopped during input delivery")
			}
		}
	}
}
