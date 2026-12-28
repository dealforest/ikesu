package server

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/runtime"
	"github.com/kazuph/ikesu/internal/screenprompt"
	"github.com/kazuph/ikesu/internal/session"
	"github.com/kazuph/ikesu/internal/tui"
)

// agy writes the ask_question tool call to transcript_full.jsonl before its TUI
// finishes painting the prompt, so a short async wait avoids flashing a clipped
// TruncatedNotice before the full text arrives.
const agyTranscriptWait = 500 * time.Millisecond

type agyTranscriptResult struct {
	started   time.Time
	signature string
	id        string
	params    api.DecisionCreateParams
	ok        bool
}

type agyTranscriptScan struct {
	result chan agyTranscriptResult
	latest agyTranscriptResult
	cache  session.AgyQuestionCache
}

func agyVisibleQuestionText(p *screenprompt.Prompt) string {
	if p == nil {
		return ""
	}
	text := p.Params.Title
	if p.Params.Body != nil && strings.HasPrefix(*p.Params.Body, p.Params.Title) {
		text = *p.Params.Body
	}
	return strings.TrimSpace(strings.TrimPrefix(text, screenprompt.TruncatedNotice))
}

func agyOptionLabelMatches(screenLabel, transcriptLabel string) bool {
	s := compactQuestion(screenLabel)
	t := compactQuestion(transcriptLabel)
	if s == "" || t == "" {
		return false
	}
	if s == t {
		return true
	}
	for _, ell := range []string{"…", "..."} {
		if strings.HasSuffix(s, ell) {
			prefix := strings.TrimSuffix(s, ell)
			if prefix != "" && strings.HasPrefix(t, prefix) {
				return true
			}
		}
	}
	return false
}

func matchAgyQuestion(p *screenprompt.Prompt, q session.AgyQuestion) bool {
	if p == nil || !p.AgyQuestion || q.Question == "" || p.Params.MultiSelect != q.Multi || len(p.Params.Options) != len(q.Options) {
		return false
	}
	if !p.Truncated && p.Total > 0 {
		if q.Total != p.Total || q.Index != p.Question {
			return false
		}
	} else if p.Truncated && !p.TextOpen {
		if p.Total == 1 && q.Index != q.Total {
			return false
		}
		if p.Total > 1 && q.Index >= q.Total {
			return false
		}
	}
	visible := compactQuestion(agyVisibleQuestionText(p))
	if visible == "" || !strings.Contains(compactQuestion(q.Question), visible) {
		return false
	}
	for i, opt := range p.Params.Options {
		if !agyOptionLabelMatches(opt.Label, q.Options[i]) {
			return false
		}
	}
	return true
}

func chooseAgyQuestion(p *screenprompt.Prompt, questions []session.AgyQuestion) *session.AgyQuestion {
	var match *session.AgyQuestion
	for i := range questions {
		if !matchAgyQuestion(p, questions[i]) {
			continue
		}
		if match != nil {
			// Ambiguous match across multiple questions in the same ask_question call.
			return nil
		}
		match = &questions[i]
	}
	return match
}

func agyQuestionPresentation(p api.DecisionCreateParams, q session.AgyQuestion) api.DecisionCreateParams {
	p.Title = q.Question
	p.Body = nil
	if q.Total > 0 {
		lbl := fmt.Sprintf("Question %d/%d", q.Index, q.Total)
		p.QuestionLabel = &lbl
	}
	p.Options = append([]api.DecisionOption(nil), p.Options...)
	for i := range p.Options {
		if i < len(q.Options) {
			p.Options[i].Label = q.Options[i]
		}
	}
	return screenprompt.PresentParams(p)
}

func resolveAgyHomeAndSession(pane *runtime.Pane, rec tui.AgentRecord, hasRec bool) (string, string) {
	if pane == nil {
		return "", ""
	}
	env := pane.SessionEnvironment()
	home := ""
	for _, item := range env {
		if strings.HasPrefix(item, "HOME=") {
			home = strings.TrimPrefix(item, "HOME=")
		}
	}
	if home == "" {
		home, _ = os.UserHomeDir()
	}
	if hasRec && rec.Agent == "agy" && rec.Kind == "id" && rec.Value != "" {
		return home, rec.Value
	}
	job := pane.LiveForegroundJob()
	if job.Incomplete {
		return home, ""
	}
	if id, state := session.ObserveAgyPresence(job, env); state == session.AgyPresenceUnique && id != "" {
		return home, id
	}
	for _, proc := range job.Processes {
		if value, _, ok := session.ObserveNativeResume(proc); ok && value != "" {
			return home, value
		}
	}
	return home, ""
}

func readAgyTranscript(home, sessionID string, p *screenprompt.Prompt, cache *session.AgyQuestionCache) (string, api.DecisionCreateParams, bool) {
	if home == "" || sessionID == "" || p == nil || !p.AgyQuestion {
		return "", api.DecisionCreateParams{}, false
	}
	if cache == nil {
		cache = new(session.AgyQuestionCache)
	}
	questions, pending, ok := cache.ReadLatest(home, sessionID)
	if !ok || !pending || len(questions) == 0 {
		return "", api.DecisionCreateParams{}, false
	}
	match := chooseAgyQuestion(p, questions)
	if match == nil {
		return "", api.DecisionCreateParams{}, false
	}
	params := agyQuestionPresentation(p.Params, *match)
	identity, _ := json.Marshal([]any{"agy", sessionID, match.StepIndex, match.Index})
	return string(identity), params, true
}

func (s *Server) hasAgySession(pid int) bool {
	pane := s.sup.Get(pid)
	if pane == nil || pane.Snapshot().Dead {
		return false
	}
	rec, hasRec := s.app.SessionRecord(pid)
	return hasRec && rec.Agent == "agy" && rec.Kind == "id" && rec.Value != ""
}

func (s *Server) pollAgyTranscript(pid int, p *screenprompt.Prompt) (string, api.DecisionCreateParams, bool, bool) {
	if p == nil || !p.AgyQuestion {
		return "", api.DecisionCreateParams{}, false, false
	}
	pane := s.sup.Get(pid)
	if pane == nil || pane.Snapshot().Dead {
		return "", api.DecisionCreateParams{}, false, false
	}
	rec, hasRec := s.app.SessionRecord(pid)
	if s.screenPrompts.agyTranscripts == nil {
		s.screenPrompts.agyTranscripts = map[int]*agyTranscriptScan{}
	}
	scan := s.screenPrompts.agyTranscripts[pid]
	if scan == nil {
		scan = &agyTranscriptScan{}
		s.screenPrompts.agyTranscripts[pid] = scan
	}
	if scan.result != nil {
		select {
		case scan.latest = <-scan.result:
			scan.result = nil
		default:
		}
	}
	signature := p.Signature()
	if scan.latest.signature == signature && scan.latest.ok {
		return scan.latest.id, scan.latest.params, true, false
	}
	if scan.result == nil {
		scan.result = make(chan agyTranscriptResult, 1)
		result := scan.result
		copyPrompt := *p
		copyPrompt.Params.Options = append([]api.DecisionOption(nil), p.Params.Options...)
		started := time.Now()
		go func() {
			home, sessionID := resolveAgyHomeAndSession(pane, rec, hasRec)
			id, params, ok := readAgyTranscript(home, sessionID, &copyPrompt, &scan.cache)
			result <- agyTranscriptResult{started: started, signature: signature, id: id, params: params, ok: ok}
		}()
	}
	if scan.latest.signature == signature {
		return scan.latest.id, scan.latest.params, scan.latest.ok, false
	}
	return "", api.DecisionCreateParams{}, false, true
}

func (s *Server) waitAgyQuestion(pid int, w *screenPromptWatch, matched, pending bool) bool {
	if w == nil || w.agyDeadline.IsZero() || matched {
		return false
	}
	if !pending {
		return false
	}
	return time.Now().Before(w.agyDeadline)
}
