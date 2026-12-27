package server

import (
	"fmt"
	"github.com/kazuph/ikesu/internal/screenprompt"
	"os"
	"strings"
	"time"
)

type screenAnswerFlow struct {
	name           string
	toolID         string
	sessionID      string
	sessionStart   time.Time
	total          int
	inputSequence  uint64
	answered       map[int]bool
	submitted      bool
	submittedAt    time.Time
	submitAttempts int
	delivering     bool
}

// sameFlowNames compares two NUL-separated tab lists, tolerating "…" truncation
// on narrow panes in either side while requiring every tab to match in order.
func sameFlowNames(a, b string) bool {
	if a == "" || b == "" {
		return false
	}
	as, bs := strings.Split(a, "\x00"), strings.Split(b, "\x00")
	if len(as) != len(bs) {
		return false
	}
	for i := range as {
		if as[i] == "" || bs[i] == "" {
			return false
		}
		if !sameTabHeader(as[i], bs[i]) && !sameTabHeader(bs[i], as[i]) {
			return false
		}
	}
	return true
}

func sameAnswerFlow(f *screenAnswerFlow, p *screenprompt.Prompt, toolID string) bool {
	if f == nil || p == nil || f.total <= 0 {
		return false
	}
	if p.Total > 0 && p.Total != f.total {
		return false
	}
	if toolID != "" && f.toolID != "" {
		return f.toolID == toolID
	}
	if p.Flow != "" && f.name != "" {
		return sameFlowNames(f.name, p.Flow)
	}
	return p.Flow == "" && f.name == "" && toolID == "" && f.toolID == ""
}

func (s *Server) beginScreenFlowAnswer(pid int, w *screenPromptWatch) {
	pane := s.sup.Get(pid)
	if pane == nil || w == nil || w.prompt == nil {
		return
	}
	p := w.prompt
	w.answerInputSequence = pane.ExternalInputSequence()
	toolID, _, _ := claudeIdentityParts(w.transcriptID)
	if (p.Flow == "" && toolID == "") || p.Question < 0 || p.Total <= 0 {
		return
	}
	if s.screenPrompts.flows == nil {
		s.screenPrompts.flows = map[int]*screenAnswerFlow{}
	}
	f := s.screenPrompts.flows[pid]
	sid, sStart, hasSession := observedClaudeSession(pane)
	if f == nil || f.submitted || !sameAnswerFlow(f, p, toolID) || (hasSession && f.sessionID != "" && (f.sessionID != sid || f.sessionStart.UnixMilli() != sStart.UnixMilli())) {
		f = &screenAnswerFlow{name: p.Flow, toolID: toolID, sessionID: sid, sessionStart: sStart, total: p.Total, inputSequence: pane.ExternalInputSequence(), answered: map[int]bool{}}
		s.screenPrompts.flows[pid] = f
	} else {
		if f.toolID == "" && toolID != "" {
			f.toolID = toolID
		}
		if f.name == "" && p.Flow != "" {
			f.name = p.Flow
		}
		if f.sessionID == "" && hasSession {
			f.sessionID, f.sessionStart = sid, sStart
		}
	}
	f.delivering = true
}
func (s *Server) screenAnswerInterrupted(pid int) bool {
	pane := s.sup.Get(pid)
	w := s.screenPrompts.watches[pid]
	if answering := s.screenPrompts.answering[pid]; answering != nil && w != answering {
		// The answer is for the question before this one, even if both look alike.
		return true
	}
	return pane == nil || w == nil || pane.ExternalInputSequence() != w.answerInputSequence
}
func (s *Server) finishScreenFlowAnswer(pid int, w *screenPromptWatch, p *screenprompt.Prompt, err error) {
	f := s.screenPrompts.flows[pid]
	toolID := ""
	if w != nil {
		toolID, _, _ = claudeIdentityParts(w.transcriptID)
	}
	if !sameAnswerFlow(f, p, toolID) {
		return
	}
	f.delivering = false
	pane := s.sup.Get(pid)
	interrupted := pane == nil || w == nil || pane.ExternalInputSequence() != w.answerInputSequence
	if err == nil && !interrupted {
		f.answered[p.Question] = true
		all := f.total > 0
		for i := 0; i < f.total; i++ {
			if !f.answered[i] {
				all = false
				break
			}
		}
		if all {
			if cur := s.readScreenPrompt(pid); cur != nil && cur.Final {
				s.submitScreenFlow(pid, cur)
			}
		}
		s.scheduleScreenPrompts()
	}
}

// screenFlowSubmitting reports that ikesu is delivering an answer of this flow
// or has just pressed its Submit, so its review screen is not for the user.
func (s *Server) screenFlowSubmitting(pid int, p *screenprompt.Prompt) bool {
	f := s.screenPrompts.flows[pid]
	if !flowMatchesFinal(f, p) {
		return false
	}
	if f.delivering {
		return true
	}
	if !f.submitted {
		return false
	}
	if _, ready := finalSubmitOption(p); !ready {
		return false
	}
	return f.submitAttempts < 2 || time.Since(f.submittedAt) < 2*time.Second
}

func flowMatchesFinal(f *screenAnswerFlow, p *screenprompt.Prompt) bool {
	if f == nil || p == nil || f.total == 0 {
		return false
	}
	if p.Total > 0 && p.Total != f.total {
		return false
	}
	return sameFlowNames(f.name, p.Flow)
}

// finalSubmitOption reports the option ID of Submit on p when the cursor is
// confirmed to be on that row. Auto-submit only presses Enter on a confirmed
// Submit cursor row and never falls back to a number key.
func finalSubmitOption(p *screenprompt.Prompt) (string, bool) {
	if p == nil || p.Cursor < 0 || p.Cursor >= len(p.Items) {
		return "", false
	}
	focused := p.Items[p.Cursor]
	for _, o := range p.Params.Options {
		if o.ID == focused && strings.HasPrefix(strings.ToLower(o.Label), "submit") {
			return o.ID, true
		}
	}
	return "", false
}

func (s *Server) submitScreenFlow(pid int, p *screenprompt.Prompt) {
	f := s.screenPrompts.flows[pid]
	pane := s.sup.Get(pid)
	if f == nil || f.delivering || f.total == 0 || pane == nil || s.screenUserActive(pid) || pane.ExternalInputSequence() != f.inputSequence {
		return
	}
	if f.submitted && (f.submitAttempts >= 2 || f.submittedAt.IsZero() || time.Since(f.submittedAt) < 2*time.Second) {
		return
	}
	if !flowMatchesFinal(f, p) {
		return
	}
	if f.sessionID != "" {
		sid, sStart, ok := observedClaudeSession(pane)
		if !ok || sid != f.sessionID || sStart.UnixMilli() != f.sessionStart.UnixMilli() {
			return
		}
	}
	if f.toolID != "" {
		if scan := s.screenPrompts.transcripts[pid]; scan != nil && scan.read != nil && scan.read.current(pane) && scan.read.readable {
			if _, _, pending := claudeTranscriptFlow(scan.read.questions, f.toolID); !pending {
				return
			}
		}
	}
	for i := 0; i < f.total; i++ {
		if !f.answered[i] {
			return
		}
	}
	if _, ready := finalSubmitOption(p); !ready {
		return
	}
	n, err := pane.WriteScreenPrompt([]byte("\r"), &f.inputSequence, time.Time{})
	if err != nil || n != 1 {
		message := fmt.Sprintf("screen prompt Submit failed: written=%d: %v", n, err)
		fmt.Fprintln(os.Stderr, "ikesu: "+message)
		s.app.SetConfigWarning(message)
		return
	}
	f.submitted = true
	f.submittedAt = time.Now()
	f.submitAttempts++
}
