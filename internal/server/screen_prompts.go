package server

import (
	"errors"
	"strings"
	"time"

	"github.com/charmbracelet/x/vt"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/runtime"
	"github.com/kazuph/ikesu/internal/screenprompt"
	"github.com/kazuph/ikesu/internal/session"
)

type screenPromptHub struct {
	disabledCleaned bool
	seen            map[int]map[string]bool
	rebuilds        map[int][]time.Time
	flows           map[int]*screenAnswerFlow
	watches         map[int]*screenPromptWatch
	answering       map[int]*screenPromptWatch // the question whose answer is being typed
	transcripts     map[int]*claudeTranscriptScan
	agyTranscripts  map[int]*agyTranscriptScan
	late            map[string]*lateCodexQuestion
	verifying       map[string]*lateCodexQuestion
	mailed          map[string]bool // decisions whose delivery has moved to the store
	claudeRestore   map[string]int
	// claudeRestoreCaches: transcript caches per restored decision id.
	claudeRestoreCaches map[string]*session.ClaudeQuestionCache
	claudeRestoring     bool
	claudeCapturing     map[string]bool
	timer               *time.Timer
	timerGen            uint64
}

// Waiting screens use the review's one-second bound; preview navigation keeps
// the established short poll while arrow keys are advancing the screen.
const screenPromptWaitPoll = time.Second
const claudeTranscriptWait = 60 * time.Second

type screenPromptWatch struct {
	codex               *codexBinding
	codexResult         <-chan codexBindingResult
	codexAnchorPath     string
	codexAnchorSession  string
	codexAnchorStart    time.Time
	codexAnchorGroup    int
	codexChecked        bool
	codexStateResult    <-chan codexStateResult
	transcriptDeadline  time.Time
	agyDeadline         time.Time
	permissionDeadline  time.Time
	signature           string
	transcriptID        string
	claudeSessionID     string
	claudeSessionStart  time.Time
	claudeSessionGroup  int
	agyIdentity         string
	displayParams       *api.DecisionCreateParams
	decisionID          string
	prompt              *screenprompt.Prompt
	mismatches          int
	redrawUntil         time.Time
	lastMatched         bool
	resolved            bool
	preview             *screenPreviewScan
	previews            map[string]*string
	delivery            <-chan error
	deliveryFinished    bool
	deliveryErr         error
	answerInputSequence uint64
	editingText         bool
}

func (s *Server) screenPromptAgent(pid int, sn runtime.Snapshot) string {
	if sn.ForegroundAgent == "agy" {
		return "agy"
	}
	return s.screenAgentKind(pid, sn.AgentID)
}

// screenAgentKind is the agent whose screen rules apply to pane pid. A
// reported name replaces the detected agent only when it is itself an agent
// kind with screen rules; a child's own label ("sol-demo2", "Astra") is not,
// and must not hide a Codex or Claude question on its screen.
func (s *Server) screenAgentKind(pid int, detected string) string {
	if reported, _, ok := s.app.Reported(pid); ok {
		switch reported {
		case "claude", "codex", "devin", "agy":
			return reported
		}
	}
	return detected
}

func (s *Server) readScreenPrompt(pid int) *screenprompt.Prompt {
	p := s.sup.Get(pid)
	if p == nil || p.Snapshot().Dead {
		return nil
	}
	agent := s.screenPromptAgent(pid, p.Snapshot())
	textID := ""
	if w := s.screenPrompts.watches[pid]; w != nil && w.editingText {
		textID = w.prompt.TextID
	}
	visible, _ := p.ReadLines("visible", true)
	current := screenprompt.ParseWithTextID(agent, p.DetectionScreenLines(), textID)
	if w := s.screenPrompts.watches[pid]; w != nil && w.prompt != nil && w.prompt.CodexQuestion && current == nil {
		return nil
	}
	if !screenprompt.HasOptionRows(visible) {
		return nil
	}
	expandedLines := p.DetectionLines()
	expanded := screenprompt.ParseWithTextID(agent, expandedLines, textID)
	if agent == "claude" {
		width := 0
		p.WithEmu(func(e *vt.Emulator) { width = e.Width() })
		for _, prompt := range []*screenprompt.Prompt{current, expanded} {
			if prompt != nil && prompt.Params.Origin != nil && prompt.Params.Origin.Tool != "" {
				prompt.Params.Origin.ScreenColumns = width
			}
		}
	}
	if current != nil && current.MCPServer != "" {
		return current
	}
	if expanded != nil && expanded.MCPServer != "" {
		return nil
	}
	if agent == "claude" && current != nil && !current.AskTabs && expanded != nil && expanded.AskTabs && sameClaudeAsk(current, expanded) {
		// A tall question of several scrolled its tab bar above the visible
		// rows. Keep the visible question and take the flow from the rows above.
		current.Flow, current.Total, current.AskTabs = expanded.Flow, expanded.Total, true
		current.SetAskQuestion(expanded.Question)
	}
	footer := strings.ToLower(strings.Join(visible, " "))
	if expanded != nil && expanded.Params.Kind == "tool_permission" && (current != nil && current.Params.Kind == "tool_permission" || current == nil && strings.Contains(footer, "esc") && strings.Contains(footer, "cancel")) {
		return expanded
	}
	if expanded != nil && expanded.AgyQuestion && (strings.Contains(footer, "↑/↓ navigate") || expanded.TextOpen && strings.Contains(footer, "esc back")) {
		if current == nil || (current.Truncated && !expanded.Truncated) {
			return expanded
		}
	}
	return current
}

func (s *Server) hasScreenOptions(pid int) bool {
	if pane := s.sup.Get(pid); pane != nil {
		visible, _ := pane.ReadLines("visible", true)
		return screenprompt.HasOptionRows(visible)
	}
	return false
}

func (w *screenPromptWatch) freeTextAsk() bool {
	return w.prompt != nil && w.prompt.Params.Kind == "agent_prompt" && w.prompt.Params.AllowText &&
		screenprompt.AskHeader(w.prompt.Params) != ""
}

// Keep a partial Ask pending briefly while only choices are visible or
// rows are missing under the same header. Never change the signature used
// for delivery or extend the deadline on successive damaged reads.
func (w *screenPromptWatch) waitAskRedraw(p *screenprompt.Prompt, optionsOnly bool, now time.Time) bool {
	if w.resolved || w.decisionID == "" || w.transcriptID != "" || !w.freeTextAsk() {
		return false
	}
	partial := optionsOnly
	if p != nil {
		partial = p.Params.Kind == "agent_prompt" && p.Params.AllowText &&
			p.Signature() != w.signature && p.ChoiceSignature() == w.prompt.ChoiceSignature()
	}
	if !partial {
		w.redrawUntil = time.Time{}
		return false
	}
	if w.redrawUntil.IsZero() {
		w.redrawUntil = now.Add(5 * screenPromptWaitPoll)
	}
	return now.Before(w.redrawUntil)
}

func (s *Server) cancelScreenPrompt(w *screenPromptWatch) {
	if w.decisionID == "" || w.resolved {
		return
	}
	store, err := s.db()
	if err == nil {
		var d api.Decision
		d, err = store.CancelDecision(w.decisionID, time.Now())
		if err == nil {
			s.decisionChanged("decision_resolved", d)
			w.resolved = true
			return
		}
		var decisionErr *api.Error
		if errors.As(err, &decisionErr) && (decisionErr.Code == api.ErrDecisionResolved || decisionErr.Code == api.ErrDecisionNotFound) {
			w.resolved = true
			return
		}
	}
	s.app.SetConfigWarning("screen prompt cancellation: " + err.Error())
}

func (h *screenPromptHub) scan(s *Server) {
	s.scanRestoredClaudeQuestions()
	s.scanLateCodexDeliveries()
	s.scanVerifyingCodexQuestions()
	if h.watches == nil {
		h.watches = map[int]*screenPromptWatch{}
	}
	panes := map[int]bool{}
	s.eachPane(func(pid, _, _ int) { panes[pid] = true })
	for pid := range h.watches {
		panes[pid] = true
	}
	for pid := range panes {
		w := h.watches[pid]
		if w != nil && w.editingText && w.prompt != nil && (w.prompt.AgyQuestion || w.prompt.Params.Origin != nil && w.prompt.Params.Origin.Tool != "") {
			continue
		}
		if w == nil && s.app.PaneAgentStatusKey(pid) != "blocked" {
			continue
		}
		p := s.readScreenPrompt(pid)
		if s.screenUserActive(pid) {
			if p != nil {
				s.markPreviewSeen(pid, p)
			}
			if w != nil && w.preview != nil {
				s.cachePreviewScan(w)
			}
			continue
		}
		if p != nil && p.Final {
			s.submitScreenFlow(pid, p)
			// A review screen whose answers did not all go through ikesu (some
			// were given in the pane, or the server was replaced mid-flow)
			// becomes a decision instead of waiting unseen.
			if !p.AskTabs || s.screenFlowSubmitting(pid, p) {
				p = nil
			}
		} else if p == nil && w == nil {
			if f := h.flows[pid]; f != nil && !f.delivering && (f.submitted || flowAllAnswered(f)) {
				delete(h.flows, pid)
			}
		}
		transcriptScreen := p
		if transcriptScreen == nil && w != nil && w.transcriptID != "" {
			transcriptScreen = w.prompt
		}
		transcriptID, display, transcriptOK, transcriptPending, transcriptUnverified, transcriptResolved := s.pollClaudeTranscript(pid, transcriptScreen)
		if p != nil && !p.Final {
			// The transcript names the question on screen and its multi-question
			// flow even when a tall question scrolls the tab bar above the viewport.
			identity := transcriptID
			if !transcriptOK && w != nil && w.signature == p.Signature() {
				identity = w.transcriptID
			}
			s.applyClaudeTranscriptFlow(pid, p, identity)
		}
		agyID, agyDisplay, agyOK, agyPending := s.pollAgyTranscript(pid, p)
		if transcriptResolved {
			if w != nil {
				if w.transcriptID != "" && w.transcriptID == transcriptID {
					s.cancelScreenPrompt(w)
				}
				delete(h.watches, pid)
			}
			continue
		}
		if w != nil && w.prompt != nil && w.prompt.CodexQuestion && w.decisionID != "" && !w.resolved && p != nil && p.Signature() != w.signature {
			if h.verifying == nil {
				h.verifying = map[string]*lateCodexQuestion{}
			}
			h.verifying[w.decisionID] = &lateCodexQuestion{pid: pid, w: w}
			delete(h.watches, pid)
			s.pushDecisionProjection()
			w = nil
		}
		if w != nil && w.codex != nil && w.decisionID != "" && !w.resolved {
			state, ready, nextCall, questions := pollBoundCodexState(w, nil)
			if !ready && p == nil {
				continue
			}
			if ready && (p == nil || nextCall) {
				if state == session.CodexEmpty || state == session.CodexAnswered {
					s.retainOtherEmptyCodexQuestions(pid, w, questions)
				}
				switch state {
				case session.CodexEmpty:
					if s.retainLateCodexQuestion(pid, w) {
						delete(h.watches, pid)
						w = nil
					}
				case session.CodexAnswered:
					s.closeCodexAnsweredElsewhere(w)
					delete(h.watches, pid)
					w = nil
				case session.CodexPending:
				}
			}
		}
		if w != nil {
			if p == nil && !w.resolved && w.transcriptID != "" && (transcriptPending || transcriptOK && transcriptID == w.transcriptID) {
				w.lastMatched = false
				w.mismatches = 0
				continue
			}
			if !w.resolved && w.transcriptID != "" && transcriptUnverified {
				w.lastMatched = false
				w.mismatches = 0
				continue
			}
			if p == nil && w.prompt != nil && w.prompt.CodexQuestion && (!w.resolved || w.editingText) {
				if w.decisionID != "" && !w.codexChecked {
					s.waitCodexBinding(pid, w)
				}
				if pane := s.sup.Get(pid); pane != nil && !pane.Snapshot().Dead {
					wasMatched := w.lastMatched
					w.lastMatched = false
					if wasMatched && !w.resolved {
						s.pushDecisionProjection()
					}
					w.mismatches = 0
					continue
				}
			}
			if p != nil && !w.resolved && transcriptOK {
				if w.transcriptID == "" && w.decisionID != "" {
					identity, err := s.store.ScreenQuestionIdentity(w.decisionID)
					if err == nil && identity != "" {
						w.transcriptID = identity
					}
				}
				same := w.transcriptID == transcriptID
				if w.transcriptID == "" {
					same = matchesClaudeDisplay(w.prompt, p, display)
				}
				if same && w.transcriptID == "" && w.decisionID != "" {
					read := s.claudeTranscriptScan(pid).latest.read
					if !read.current(s.sup.Get(pid)) {
						continue // bind only what the transcript says now; the next scan has it
					}
					if !s.claudeDecisionMatchesIdentity(pid, w.decisionID, transcriptID, read) {
						if h.claudeRestore == nil {
							h.claudeRestore = map[string]int{}
						}
						h.claudeRestore[w.decisionID] = pid
						continue
					}
					w.transcriptID, w.displayParams = transcriptID, &display
					handled, found := s.reconcileClaudeScreenPrompt(pid, w)
					identity, err := s.store.ScreenQuestionIdentity(w.decisionID)
					if !handled || !found || err != nil || identity != transcriptID {
						w.decisionID = ""
						s.beginScreenPrompt(pid, w)
						same = w.decisionID != ""
					}
				}
				if same {
					w.signature = p.Signature()
					w.transcriptID = transcriptID
					w.displayParams = &display
				}
			}
			changedIdentity := transcriptOK && w.transcriptID != "" && transcriptID != w.transcriptID
			if transcriptPending && w.transcriptID != "" && p != nil && p.Signature() != w.signature {
				w.lastMatched = false
				continue
			}
			ask := w.freeTextAsk()
			if !transcriptOK && ask && w.waitAskRedraw(p, p == nil && s.hasScreenOptions(pid), time.Now()) {
				w.lastMatched = false
				continue
			}
			if !ask && p != nil && !w.resolved && w.decisionID != "" && w.transcriptID == "" && !transcriptOK && p.MCPServer == w.prompt.MCPServer && p.Signature() != w.signature && s.screenRebuildFlood(pid) && p.ChoiceSignature() == w.prompt.ChoiceSignature() {
				w.signature = p.Signature()
				w.prompt = p
				s.updateScreenPrompt(w)
			}

			if p == nil || changedIdentity || p.Signature() != w.signature {
				w.lastMatched = false
				w.mismatches++
				if w.preview != nil {
					s.cachePreviewScan(w)
				}
				if w.mismatches < 2 {
					continue
				} // SPEC 工程6: one damaged read cannot cancel.
				if p != nil && !w.resolved {
					s.noteScreenRebuild(pid)
				}
				if !changedIdentity {
					s.cancelScreenPrompt(w)
				} else if w.decisionID != "" {
					if h.claudeRestore == nil {
						h.claudeRestore = map[string]int{}
					}
					h.claudeRestore[w.decisionID] = pid
				}
				delete(h.watches, pid)
				w = nil
			} else {
				wasMatched := w.lastMatched
				w.lastMatched = true
				if !wasMatched && p.CodexQuestion && !w.resolved {
					s.pushDecisionProjection()
				}
				w.mismatches = 0
				w.prompt = p
				if agyOK {
					if w.decisionID != "" && w.agyIdentity == "" {
						if store, err := s.db(); err == nil {
							if err := store.BindScreenQuestion(w.decisionID, fmtPaneID(pid), agyID); err != nil {
								s.app.SetConfigWarning("screen question identity: " + err.Error())
							}
						}
					}
					w.agyIdentity = agyID
					w.displayParams = &agyDisplay
				}
				s.applyCapturedPreviews(w)
				if w.preview != nil {
					s.stepPreviewScan(pid, w, p)
					continue
				}
				if w.decisionID == "" {
					if s.waitCodexBinding(pid, w) {
						continue
					}
					if s.waitClaudeQuestion(pid, w, transcriptOK, transcriptPending, transcriptUnverified) {
						continue
					}
					if s.waitAgyQuestion(pid, w, agyOK, agyPending) {
						continue
					}
					s.beginScreenPrompt(pid, w)
					continue
				}
				if !w.resolved {
					if w.prompt.CodexQuestion && !w.codexChecked {
						s.waitCodexBinding(pid, w)
					}
					s.updateScreenPrompt(w)
					store, err := s.db()
					if err == nil {
						if d, err := store.Decision(w.decisionID); err == nil {
							w.resolved = d.Status != "pending"
						}
					}
				}
				continue
			}
		}
		if w == nil && p != nil && s.app.PaneAgentStatusKey(pid) == "blocked" {
			w = &screenPromptWatch{signature: p.Signature(), prompt: p, lastMatched: true}
			if p.Params.Origin != nil && p.Params.Origin.Tool != "" && p.Params.TimeoutMS != nil {
				// An overflowing timeout would become a deadline in the past;
				// treat it as no deadline instead.
				if d, ok := timeoutMS(p.Params.TimeoutMS, 0); ok {
					w.permissionDeadline = time.Now().Add(d)
				}
			}
			if s.isClaudeQuestion(pid, p) {
				w.transcriptDeadline = time.Now().Add(claudeTranscriptWait)
			}
			if p.AgyQuestion && s.hasAgySession(pid) {
				w.agyDeadline = time.Now().Add(agyTranscriptWait)
			}
			if transcriptOK {
				w.transcriptID, w.displayParams = transcriptID, &display
			}
			if agyOK {
				w.agyIdentity, w.displayParams = agyID, &agyDisplay
			}
			h.watches[pid] = w
			if s.waitCodexBinding(pid, w) {
				continue
			}
			if s.waitClaudeQuestion(pid, w, transcriptOK, transcriptPending, transcriptUnverified) {
				continue
			}
			if s.waitAgyQuestion(pid, w, agyOK, agyPending) {
				continue
			}
			s.beginScreenPrompt(pid, w)
		}
	}
}

func (s *Server) beginScreenPrompt(pid int, w *screenPromptWatch) {
	if s.reuseScreenPrompt(pid, w) {
		return
	}
	if w.prompt.HasPreview && !s.previewSeen(pid, w.prompt) {
		s.markPreviewSeen(pid, w.prompt)
		s.startPreviewScan(pid, w)
		return
	}
	s.createScreenPrompt(pid, w)
}

func (s *Server) reuseScreenPrompt(pid int, w *screenPromptWatch) bool {
	store, err := s.db()
	if err != nil {
		return false
	}
	if w.prompt != nil && w.prompt.Params.Kind == "agent_prompt" && !w.prompt.CodexQuestion && w.prompt.MCPServer == "" && (w.prompt.Params.Origin == nil || w.prompt.Params.Origin.Tool == "") {
		if handled, found := s.reconcileClaudeScreenPrompt(pid, w); handled {
			return found
		}
	}
	if w.codex != nil {
		d, found, err := store.ScreenQuestionDecision(fmtPaneID(pid), w.codex.identity)
		if err != nil {
			s.app.SetConfigWarning("screen question lookup: " + err.Error())
			return false
		}
		if found {
			w.decisionID = d.DecisionID
		}
		return s.reconcileCodexScreenPrompt(pid, w, found)
	}
	if w.transcriptID != "" {
		d, found, err := store.ScreenQuestionDecision(fmtPaneID(pid), w.transcriptID)
		if err != nil {
			s.app.SetConfigWarning("screen question lookup: " + err.Error())
			return false
		}
		if found {
			w.decisionID = d.DecisionID
			s.updateScreenPrompt(w)
			return true
		}
		return false
	}
	if w.agyIdentity != "" {
		d, found, err := store.ScreenQuestionDecision(fmtPaneID(pid), w.agyIdentity)
		if err != nil {
			s.app.SetConfigWarning("screen question lookup: " + err.Error())
			return false
		}
		if found {
			w.decisionID = d.DecisionID
			s.updateScreenPrompt(w)
			return true
		}
	}
	pending, err := store.Decisions("pending")
	if err != nil {
		return false
	}
	if w.prompt.AgyQuestion && w.prompt.Params.AllowText {
		legacy := *w.prompt
		legacy.Params.AllowText = false
		legacySignature := legacy.Signature()
		for _, d := range pending {
			if d.Kind == "agent_prompt" && d.Origin != nil && d.Origin.Agent == "agy" && d.Origin.Machine == "local" && d.Origin.Reason == "screen_prompt" && d.Origin.PaneID == fmtPaneID(pid) && screenprompt.FromDecision(d) == legacySignature {
				// An open dialog has a fixed form. Close the options-only
				// dialog so a new notification opens one with text input.
				s.cancelScreenPrompt(&screenPromptWatch{decisionID: d.DecisionID})
			}
		}
	}
	for _, d := range pending {
		if d.Origin != nil && d.Origin.Reason == "screen_prompt" && d.Origin.PaneID == fmtPaneID(pid) && screenprompt.FromDecision(d) == w.signature {
			if w.prompt.CodexQuestion && !s.canReuseCodexQuestion(d, w) {
				continue
			}
			w.decisionID = d.DecisionID
			if w.agyIdentity != "" {
				if err := store.BindScreenQuestion(d.DecisionID, fmtPaneID(pid), w.agyIdentity); err != nil {
					s.app.SetConfigWarning("screen question identity: " + err.Error())
				}
				s.updateScreenPrompt(w)
			}
			return true
		}
	}
	return false
}

func (s *Server) reconcileCodexScreenPrompt(pid int, w *screenPromptWatch, found bool) bool {
	q := w.codex.question
	if q.State != session.CodexPending || q.Timestamp.IsZero() {
		return found
	}
	pending, err := s.store.Decisions("pending")
	if err != nil {
		s.app.SetConfigWarning("screen question lookup: " + err.Error())
		return true
	}
	for _, d := range pending {
		if d.DecisionID == w.decisionID || d.Kind != "agent_prompt" || d.Origin == nil || d.Origin.PaneID != fmtPaneID(pid) || d.Origin.Reason != "screen_prompt" || d.Origin.Agent != "codex" || (d.Origin.Machine != "" && d.Origin.Machine != "local") || d.CreatedUnixMS <= q.Timestamp.UnixMilli() || (d.Body != nil && strings.Contains(*d.Body, lateCodexQuestionBody)) || screenprompt.FromDecision(d) != w.signature {
			continue
		}
		if !s.canReuseCodexQuestion(d, w) {
			continue
		}
		identity, err := s.store.ScreenQuestionIdentity(d.DecisionID)
		if err != nil {
			s.app.SetConfigWarning("screen question lookup: " + err.Error())
			return true
		}
		if identity != "" {
			continue
		}
		if !found {
			if err := s.store.BindScreenQuestion(d.DecisionID, fmtPaneID(pid), w.codex.identity); err != nil {
				s.app.SetConfigWarning("screen question identity: " + err.Error())
				return true
			}
			w.decisionID, found = d.DecisionID, true
		} else {
			s.cancelScreenPrompt(&screenPromptWatch{decisionID: d.DecisionID})
		}
	}
	return found
}

// Reuse an unbound legacy record or the transcript-bound record, then close
// other records proven to describe the same visible Claude question.
func (s *Server) reconcileClaudeScreenPrompt(pid int, w *screenPromptWatch) (bool, bool) {
	pane := s.sup.Get(pid)
	if pane == nil {
		return false, false
	}
	agent := s.screenPromptAgent(pid, pane.Snapshot())
	if agent != "claude" {
		return false, false
	}
	if w.transcriptID == "" {
		return true, false
	}
	if d, found, err := s.store.ScreenQuestionDecision(fmtPaneID(pid), w.transcriptID); err != nil {
		s.app.SetConfigWarning("screen question lookup: " + err.Error())
		return true, true
	} else if found {
		w.decisionID = d.DecisionID
		if w.displayParams != nil {
			s.updateScreenPrompt(w)
		}
		return true, true
	}
	if w.decisionID != "" {
		identity, err := s.store.ScreenQuestionIdentity(w.decisionID)
		if err != nil {
			s.app.SetConfigWarning("screen question lookup: " + err.Error())
			return true, true
		}
		if identity == "" {
			if err := s.store.BindScreenQuestion(w.decisionID, fmtPaneID(pid), w.transcriptID); err != nil {
				s.app.SetConfigWarning("screen question identity: " + err.Error())
				return true, true
			}
			if w.displayParams != nil {
				s.updateScreenPrompt(w)
			}
			return true, true
		}
	}
	return true, false
}

func (s *Server) createScreenPrompt(pid int, w *screenPromptWatch) {
	s.initDecisionHub()
	store, err := s.db()
	if err != nil {
		s.app.SetConfigWarning(err.Error())
		return
	}
	if s.reuseScreenPrompt(pid, w) {
		return
	}
	p := screenDisplayParams(w)
	if !w.permissionDeadline.IsZero() {
		remaining := time.Until(w.permissionDeadline)
		ms := uint64(max(0, remaining.Milliseconds()))
		p.TimeoutMS = &ms
	} else if p.Origin != nil && p.Origin.Tool != "" {
		p.TimeoutMS = nil
	}
	pane := s.sup.Get(pid)
	if pane == nil {
		return
	}
	sn := pane.Snapshot()
	agent := s.screenPromptAgent(pid, sn)
	if p.Origin == nil {
		p.Origin = &api.DecisionOrigin{}
	}
	p.Origin.PaneID, p.Origin.Agent, p.Origin.Cwd, p.Origin.Machine, p.Origin.Reason = fmtPaneID(pid), w.prompt.OriginAgent(agent), sn.Cwd, "local", "screen_prompt"
	s.completeDecisionOrigin(p.Origin)
	var d api.Decision
	if w.codex != nil {
		d, err = store.CreateScreenDecision(p, time.Now(), fmtPaneID(pid), w.codex.identity)
	} else if w.prompt.CodexQuestion && w.codexAnchorSession != "" {
		d, err = store.CreateUnboundCodexQuestion(p, time.Now(), w.codexAnchorSession)
	} else if w.transcriptID != "" {
		d, err = store.CreateScreenDecision(p, time.Now(), fmtPaneID(pid), w.transcriptID)
	} else if w.agyIdentity != "" {
		d, err = store.CreateScreenDecision(p, time.Now(), fmtPaneID(pid), w.agyIdentity)
	} else {
		d, err = store.CreateDecision(p, time.Now())
	}
	if err != nil {
		s.app.SetConfigWarning("screen prompt creation: " + err.Error())
		return
	}
	w.decisionID = d.DecisionID
	s.decisionChanged("decision_created", d)
	if d.Kind == "agent_prompt" && d.Origin != nil && d.Origin.Agent == "claude" && d.Origin.Reason == "screen_prompt" && d.Origin.Tool == "" && w.transcriptID == "" && w.prompt.MCPServer == "" {
		w.claudeSessionID, w.claudeSessionStart, w.claudeSessionGroup = s.claudePaneIdentityOnLoop(pid)
		s.captureClaudeQuestionContext(pid, d.DecisionID)
	}
}
