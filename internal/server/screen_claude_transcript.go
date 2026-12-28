package server

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/runtime"
	"github.com/kazuph/ikesu/internal/screenprompt"
	"github.com/kazuph/ikesu/internal/session"
)

func compactQuestion(s string) string {
	return strings.Map(func(r rune) rune {
		if unicode.IsSpace(r) {
			return -1
		}
		return r
	}, s)
}

func claudeQuestionPresentation(p api.DecisionCreateParams, q session.ClaudeQuestion) api.DecisionCreateParams {
	p.Title = q.Question
	if p.Body != nil && (p.QuestionLabel == nil || *p.Body != *p.QuestionLabel) {
		p.Body = nil
	}
	return p
}

func matchClaudeQuestion(p *screenprompt.Prompt, q session.ClaudeQuestion) bool {
	return matchClaudeQuestionShown(p, q, true)
}

// matchClaudeQuestionShown matches the screen against a transcript question.
// cut lets a "…" on screen stand for text Claude Code left out; without it
// the screen must be a plain part of the question.
func matchClaudeQuestionShown(p *screenprompt.Prompt, q session.ClaudeQuestion, cut bool) bool {
	contains := strings.Contains
	if cut {
		contains = containsShown
	}
	if p == nil || p.CodexQuestion || p.MCPServer != "" || p.Params.Kind != "agent_prompt" || p.Params.MultiSelect != q.Multi || len(p.Params.Options) != len(q.Options) || q.Question == "" {
		return false
	}
	if header := screenprompt.AskHeader(p.Params); header != "" && header != strings.TrimSpace(q.Header) {
		return false
	}
	if p.AskTabs {
		// The tab bar names every question, but which tab is current is only
		// a guess: match the question's own tab header instead of the guess.
		if names := strings.Split(p.Flow, "\x00"); q.Index < 0 || q.Index >= len(names) || !sameTabHeader(names[q.Index], q.Header) {
			return false
		}
	} else if p.Total > 0 && (p.Question != q.Index || p.Total <= q.Index) {
		return false
	}
	// A truncated question carries the notice at its head. When the screen showed only the tail,
	// the notice alone becomes the title and the visible tail moves to the body: match on that tail.
	strip := func(s string) string { return compactQuestion(strings.TrimPrefix(s, screenprompt.TruncatedNotice)) }
	whole := compactQuestion(q.Question)
	screenTitle := strip(p.Params.Title)
	body := ""
	if p.Params.Body != nil && (p.Params.QuestionLabel == nil || *p.Params.Body != *p.Params.QuestionLabel) {
		body = strip(*p.Params.Body)
	}
	if screenTitle == "" && (!p.Truncated && !strings.HasPrefix(p.Params.Title, screenprompt.TruncatedNotice) || body == "") {
		return false
	}
	if screenTitle != "" && !contains(whole, screenTitle) {
		return false
	}
	if body != "" && !contains(whole, body) {
		return false
	}
	for i, option := range p.Params.Options {
		label := compactQuestion(option.Label)
		if label == "" || compactQuestion(q.Options[i].Label) != label {
			return false
		}
		if option.Description != nil {
			description := compactQuestion(*option.Description)
			if description != "" && !contains(compactQuestion(q.Options[i].Description), description) {
				return false
			}
		}
	}
	return true
}

func sameTabHeader(shown, header string) bool {
	header = strings.TrimSpace(header)
	cut, short := strings.CutSuffix(shown, "…")
	return shown == header || short && cut != "" && strings.HasPrefix(header, cut)
}

// claudeScreenHeader is the header of the Claude question on screen: the
// "Ask · header" of a single question or the tab of a question of several.
func claudeScreenHeader(p *screenprompt.Prompt, params api.DecisionCreateParams) string {
	if header := screenprompt.AskHeader(params); header != "" {
		return header
	}
	if p == nil {
		return ""
	}
	return p.FlowHeader()
}

// claudeIdentityParts reads [session, tool call, index] of a transcript identity.
func claudeIdentityParts(identity string) (toolID string, index int, ok bool) {
	var parts []json.RawMessage
	if json.Unmarshal([]byte(identity), &parts) != nil || len(parts) != 3 {
		return "", 0, false
	}
	if json.Unmarshal(parts[1], &toolID) != nil || json.Unmarshal(parts[2], &index) != nil {
		return "", 0, false
	}
	return toolID, index, true
}

// claudeIdentityIndex reads the question index of a transcript identity
// [session, tool call, index].
func claudeIdentityIndex(identity string) (int, bool) {
	_, index, ok := claudeIdentityParts(identity)
	return index, ok
}

// claudeTranscriptFlow extracts the ordered tab flow and question count of a
// multi-question AskUserQuestion tool call from transcript questions. It returns
// ok=false unless the tool call has at least two unanswered questions indexed
// contiguously from 0..N-1.
func claudeTranscriptFlow(questions []session.ClaudeQuestion, toolID string) (flow string, total int, ok bool) {
	if toolID == "" {
		return "", 0, false
	}
	byIndex := map[int]string{}
	for _, q := range questions {
		if q.ToolID != toolID || q.Answered {
			continue
		}
		if q.Index < 0 {
			return "", 0, false
		}
		if _, dup := byIndex[q.Index]; dup {
			return "", 0, false
		}
		byIndex[q.Index] = strings.TrimSpace(q.Header)
	}
	total = len(byIndex)
	if total < 2 {
		return "", 0, false
	}
	headers := make([]string, total)
	allNamed := true
	for i := range total {
		h, exists := byIndex[i]
		if !exists {
			return "", 0, false
		}
		if h == "" {
			allNamed = false
		}
		headers[i] = h
	}
	if allNamed {
		flow = strings.Join(headers, "\x00")
	}
	return flow, total, true
}

// applyClaudeTranscriptFlow populates flow metadata (Flow, Total, Question,
// and QuestionLabel) on p from the latest readable transcript when a multi-
// question AskUserQuestion lost its tab bar (e.g. scrolled above the viewport)
// or when the transcript corrects the guessed tab index.
func (s *Server) applyClaudeTranscriptFlow(pid int, p *screenprompt.Prompt, identity string) {
	if p == nil || p.Final || identity == "" {
		return
	}
	toolID, index, ok := claudeIdentityParts(identity)
	if !ok {
		return
	}
	if scan := s.screenPrompts.transcripts[pid]; scan != nil && scan.read != nil && scan.read.readable {
		if flow, total, hasFlow := claudeTranscriptFlow(scan.read.questions, toolID); hasFlow && index >= 0 && index < total {
			if p.Total == 0 {
				p.Total = total
			}
			if p.Flow == "" && flow != "" {
				p.Flow = flow
			}
			p.Question = index
			if p.AskTabs {
				p.SetAskQuestion(index)
			}
			return
		}
	}
	if p.AskTabs {
		p.SetAskQuestion(index)
	}
}

// containsShown reports whether text shown on screen comes from whole.
// Claude Code 2.1.340 cuts a long question short with "…" (the rest is
// hidden), so each piece it shows must be in whole, in order.
func containsShown(whole, shown string) bool {
	// A screen showing only "…" says nothing about which question it is.
	if strings.Trim(shown, "…") == "" {
		return false
	}
	at := 0
	for _, piece := range strings.Split(shown, "…") {
		if piece == "" {
			continue
		}
		i := strings.Index(whole[at:], piece)
		if i < 0 {
			return false
		}
		at += i + len(piece)
	}
	return true
}

func matchesClaudeDisplay(previous, current *screenprompt.Prompt, display api.DecisionCreateParams) bool {
	q := session.ClaudeQuestion{Header: claudeScreenHeader(current, display), Question: display.Title, Multi: display.MultiSelect, Index: current.Question}
	for _, option := range display.Options {
		description := ""
		if option.Description != nil {
			description = *option.Description
		}
		q.Options = append(q.Options, session.ClaudeQuestionOption{Label: option.Label, Description: description})
	}
	return matchClaudeQuestion(previous, q)
}

// onlyTailVisible reports a truncated question whose title is only the notice: just the end of
// the question (in the body) was on screen.
func onlyTailVisible(p *screenprompt.Prompt) bool {
	return p != nil && compactQuestion(strings.TrimPrefix(p.Params.Title, screenprompt.TruncatedNotice)) == "" &&
		(p.Truncated || strings.HasPrefix(p.Params.Title, screenprompt.TruncatedNotice))
}

func chooseClaudeQuestion(p *screenprompt.Prompt, questions []session.ClaudeQuestion) (*session.ClaudeQuestion, bool, bool) {
	var match *session.ClaudeQuestion
	pendingCount := 0
	resolvedMatch := false
	for i := range questions {
		if !questions[i].Answered {
			pendingCount++
		}
		if !matchClaudeQuestion(p, questions[i]) {
			continue
		}
		if questions[i].Answered {
			// Only a shared tail and the options matched: an earlier question may end the same way.
			// That is not proof the question on screen was answered, so it stays a decision.
			// Nor is a match that needed a "…" to stand for left-out text: an earlier question
			// may begin the same way.
			if !onlyTailVisible(p) && matchClaudeQuestionShown(p, questions[i], false) {
				resolvedMatch = true
			}
			continue
		}
		if match != nil {
			return nil, true, false
		}
		match = &questions[i]
	}
	if match == nil {
		return nil, pendingCount > 0, resolvedMatch
	}
	return match, false, false
}

// claudeTranscriptRead is what one reading of a pane's Claude transcript found,
// with the process and the file it came from. A transcript can be gigabytes, so
// it is read off the app loop; the loop checks that nothing changed since.
type claudeTranscriptRead struct {
	pane      *runtime.Pane // nil when the process changed while reading
	sessionID string        // "" when the process or its session could not be told
	start     time.Time
	group     int
	version   session.ClaudeTranscriptVersion
	readable  bool // the questions are set
	questions []session.ClaudeQuestion
	noPending bool
}

// readClaudeTranscript must not run on the app loop.
func readClaudeTranscript(pane *runtime.Pane, agent string, cache *session.ClaudeQuestionCache) (read claudeTranscriptRead) {
	read.pane = pane
	snapshot := pane.Snapshot()
	if agent != "claude" || foregroundAgent(pane) != "claude" {
		return read
	}
	job := pane.ForegroundJob()
	start, ok := session.ProcessStart(job)
	if !ok {
		return read
	}
	env := pane.SessionEnvironment()
	id, ok := session.ObserveProcessSession("claude", snapshot.Cwd, start, job, env)
	if !ok {
		return read
	}
	home, root := "", ""
	for _, item := range env {
		key, value, found := strings.Cut(item, "=")
		if found && key == "HOME" {
			home = value
		}
		if found && key == "CLAUDE_CONFIG_DIR" {
			root = value
		}
	}
	if root == "" {
		if home == "" {
			home, _ = os.UserHomeDir()
		}
		root = filepath.Join(home, ".claude")
	}
	// Looked up before reading: a transcript that appears or is completed while
	// this read fails is not the one that failed.
	read.version = session.FindClaudeTranscript(root, id)
	read.sessionID, read.start, read.group = id, start, job.ProcessGroupID
	questions, ok := cache.ReadAll(root, id)
	if !ok {
		return read
	}
	currentJob := pane.ForegroundJob()
	currentStart, live := session.ProcessStart(currentJob)
	if !live || !currentStart.Equal(start) || currentJob.ProcessGroupID != job.ProcessGroupID || pane.Snapshot().Cwd != snapshot.Cwd {
		read.pane = nil
		return read
	}
	currentID, live := session.ObserveProcessSession("claude", snapshot.Cwd, currentStart, currentJob, pane.SessionEnvironment())
	if !live || currentID != id {
		read.pane = nil
		return read
	}
	read.readable, read.version = true, cache.Version()
	read.questions, read.noPending = questions, cache.LastReadHadNoPending()
	return read
}

// current reports whether the read still holds: the same process runs in the
// pane and the transcript did not change. That goes for a read that failed as
// well: what could not be read, or did not exist, is still so. It never reads
// the transcript.
func (read *claudeTranscriptRead) current(pane *runtime.Pane) bool {
	if read == nil || read.pane != pane {
		return false
	}
	id, start, ok := observedClaudeSession(pane)
	if read.sessionID == "" {
		return !ok
	}
	return ok && id == read.sessionID && start.Equal(read.start) && pane.ForegroundJob().ProcessGroupID == read.group && read.version.Current()
}

// errClaudeTranscriptUnread asks the caller to leave the app loop, read the
// transcript (refreshClaudeTranscript) and try again.
const errClaudeTranscriptUnread = "claude_transcript_unread"

// claudeTranscriptTries bounds how often one step reads a transcript that
// keeps changing before it gives up.
const claudeTranscriptTries = 5

// claudeTranscriptPrompt finds the question p shows in the pane's transcript.
// It runs on the app loop and uses only a read that is still current; unread
// reports that there is none.
func (s *Server) claudeTranscriptPrompt(pid int, p *screenprompt.Prompt) (id string, params api.DecisionCreateParams, ok, unverified, resolved, unread bool) {
	pane := s.sup.Get(pid)
	if pane == nil || p == nil || p.Params.Kind != "agent_prompt" || p.MCPServer != "" || p.CodexQuestion || p.Final || pane.Snapshot().Dead {
		return "", api.DecisionCreateParams{}, false, false, false, false
	}
	if s.screenAgentKind(pid, pane.Snapshot().AgentID) != "claude" || foregroundAgent(pane) != "claude" {
		return "", api.DecisionCreateParams{}, false, false, false, false
	}
	read := s.claudeTranscriptScan(pid).read
	if !read.current(pane) {
		return "", api.DecisionCreateParams{}, false, false, false, true
	}
	id, params, ok, unverified, resolved, _ = read.match(p)
	return id, params, ok, unverified, resolved, false
}

func (s *Server) claudeTranscriptScan(pid int) *claudeTranscriptScan {
	if s.screenPrompts.transcripts == nil {
		s.screenPrompts.transcripts = map[int]*claudeTranscriptScan{}
	}
	scan := s.screenPrompts.transcripts[pid]
	if scan == nil {
		scan = &claudeTranscriptScan{}
		s.screenPrompts.transcripts[pid] = scan
	}
	return scan
}

// refreshClaudeTranscript reads the pane's transcript on the caller's
// goroutine and leaves the result for the app loop.
func (s *Server) refreshClaudeTranscript(pid int) {
	var pane *runtime.Pane
	var agent string
	var scan *claudeTranscriptScan
	s.app.Do(func() {
		if pane = s.sup.Get(pid); pane != nil {
			agent = s.screenAgentKind(pid, pane.Snapshot().AgentID)
			scan = s.claudeTranscriptScan(pid)
		}
	})
	if pane == nil {
		return
	}
	read := scan.readNow(pane, agent)
	s.app.Do(func() { scan.read = &read })
}

// match reports the transcript's question shown by p. absent: the transcript
// was read and holds no unanswered question at all. Claude Code 2.1.319 writes
// the question to the transcript only after it is answered (measured
// 2026-11-09), so waiting for it there only delays the decision.
func (read *claudeTranscriptRead) match(p *screenprompt.Prompt) (string, api.DecisionCreateParams, bool, bool, bool, bool) {
	if !read.readable {
		return "", api.DecisionCreateParams{}, false, false, false, false
	}
	questions := read.questions
	match, unverified, resolvedMatch := chooseClaudeQuestion(p, questions)
	if match == nil {
		if resolvedMatch {
			var resolved *session.ClaudeQuestion
			for i := range questions {
				if !questions[i].Answered || !matchClaudeQuestionShown(p, questions[i], false) {
					continue
				}
				if resolved != nil {
					return "", api.DecisionCreateParams{}, false, true, false, false
				}
				resolved = &questions[i]
			}
			if resolved != nil {
				identity, _ := json.Marshal([]any{read.sessionID, resolved.ToolID, resolved.Index})
				return string(identity), api.DecisionCreateParams{}, false, false, true, false
			}
		}
		// No question matched: absent when the transcript has none unanswered.
		return "", api.DecisionCreateParams{}, false, unverified, resolvedMatch, !unverified && !resolvedMatch && read.noPending
	}
	identity, _ := json.Marshal([]any{read.sessionID, match.ToolID, match.Index})
	return string(identity), claudeTranscriptParamsForFlow(p, *match, questions), true, false, false, false
}

// claudeTranscriptParams presents the screen question with the transcript's
// full text. A question of several takes its "質問 i/N" label from the
// transcript's index, not from the tab bar's guess.
func claudeTranscriptParams(p *screenprompt.Prompt, match session.ClaudeQuestion) api.DecisionCreateParams {
	return claudeTranscriptParamsForFlow(p, match, nil)
}

func claudeTranscriptParamsForFlow(p *screenprompt.Prompt, match session.ClaudeQuestion, questions []session.ClaudeQuestion) api.DecisionCreateParams {
	shown := *p
	if shown.Flow == "" {
		if flow, total, ok := claudeTranscriptFlow(questions, match.ToolID); ok && flow != "" {
			shown.Flow, shown.Total, shown.AskTabs = flow, total, true
		}
	}
	shown.SetAskQuestion(match.Index)
	params := claudeQuestionPresentation(shown.Params, match)
	params.Options = append([]api.DecisionOption(nil), p.Params.Options...)
	for i := range params.Options {
		params.Options[i].Label = match.Options[i].Label
		description := match.Options[i].Description
		params.Options[i].Description = &description
	}
	return params
}

type claudeTranscriptResult struct {
	started    time.Time
	signature  string
	id         string
	params     api.DecisionCreateParams
	ok         bool
	unverified bool
	resolved   bool
	absent     bool
	read       *claudeTranscriptRead
}

// claudeTranscriptScan belongs to the app loop, except the cache: a background
// scan and an answer may both read, one after the other, and the second reads
// only what was added.
type claudeTranscriptScan struct {
	result chan claudeTranscriptResult
	latest claudeTranscriptResult
	read   *claudeTranscriptRead // the last one; current decides about its use

	reading sync.Mutex
	cache   session.ClaudeQuestionCache
}

func (scan *claudeTranscriptScan) readNow(pane *runtime.Pane, agent string) claudeTranscriptRead {
	scan.reading.Lock()
	defer scan.reading.Unlock()
	return readClaudeTranscript(pane, agent, &scan.cache)
}

// Transcript discovery and reading can be slow on large histories, so the app
// loop only consumes completed scans and never waits for filesystem I/O.
func (s *Server) pollClaudeTranscript(pid int, p *screenprompt.Prompt) (string, api.DecisionCreateParams, bool, bool, bool, bool) {
	// The review screen of several questions (Final) is not in the transcript.
	if p == nil || p.Params.Kind != "agent_prompt" || p.MCPServer != "" || p.CodexQuestion || p.Final {
		return "", api.DecisionCreateParams{}, false, false, false, false
	}
	pane := s.sup.Get(pid)
	if pane == nil || pane.Snapshot().Dead {
		return "", api.DecisionCreateParams{}, false, false, false, false
	}
	agent := s.screenAgentKind(pid, pane.Snapshot().AgentID)
	// The background read below identifies the process again with fresh scans.
	if agent != "claude" || observedForegroundAgent(pane) != "claude" {
		return "", api.DecisionCreateParams{}, false, false, false, false
	}
	scan := s.claudeTranscriptScan(pid)
	if scan.result != nil {
		select {
		case scan.latest = <-scan.result:
			scan.result = nil
			scan.read = scan.latest.read
		default:
		}
	}
	signature := p.Signature()
	if scan.result == nil {
		scan.result = make(chan claudeTranscriptResult, 1)
		result := scan.result
		copy := *p
		copy.Params.Options = append([]api.DecisionOption(nil), p.Params.Options...)
		started := time.Now()
		go func() {
			read := scan.readNow(pane, agent)
			id, params, ok, unverified, resolved, absent := read.match(&copy)
			result <- claudeTranscriptResult{read: &read, started: started, signature: signature, id: id, params: params, ok: ok, unverified: unverified, resolved: resolved, absent: absent}
		}()
	}
	if scan.latest.signature == signature {
		return scan.latest.id, scan.latest.params, scan.latest.ok, false, scan.latest.unverified, scan.latest.resolved
	}
	return "", api.DecisionCreateParams{}, false, true, false, false
}

// Only a foreground Claude question is delayed; other prompt types retain their timing.
func (s *Server) isClaudeQuestion(pid int, p *screenprompt.Prompt) bool {
	pane := s.sup.Get(pid)
	if pane == nil || p == nil || p.Params.Kind != "agent_prompt" || p.MCPServer != "" || p.CodexQuestion || p.Final {
		return false
	}
	agent := s.screenAgentKind(pid, pane.Snapshot().AgentID)
	return agent == "claude" && observedForegroundAgent(pane) == "claude"
}

func (s *Server) waitClaudeQuestion(pid int, w *screenPromptWatch, matched, pending, unverified bool) bool {
	if pending || unverified {
		return true
	}
	if w.transcriptDeadline.IsZero() {
		return false
	}
	if matched {
		return false
	}
	// The transcript was read for this screen and has no unanswered question,
	// so the screen is the only source: show it now instead of waiting.
	if scan := s.screenPrompts.transcripts[pid]; scan != nil && w.prompt != nil && scan.latest.absent && scan.latest.signature == w.prompt.Signature() {
		w.transcriptDeadline = scan.latest.started
	}
	if time.Now().Before(w.transcriptDeadline) {
		return true
	}
	if scan := s.screenPrompts.transcripts[pid]; scan != nil && scan.latest.started.Before(w.transcriptDeadline) {
		return true
	}
	if w.displayParams == nil {
		if pane := s.sup.Get(pid); pane != nil {
			lines, _ := pane.ReadLines("recent_unwrapped", true)
			firstOption := -1
			for i := len(lines) - 1; i >= 0; i-- {
				line := strings.TrimSpace(strings.TrimLeft(strings.TrimSpace(lines[i]), "❯›> "))
				if strings.HasPrefix(line, "1. ") || strings.HasPrefix(line, "1) ") {
					firstOption = i
					break
				}
			}
			for i := firstOption - 1; i >= 0; i-- {
				line := strings.TrimSpace(lines[i])
				if strings.Contains(strings.ToLower(line), "esc to cancel") {
					break
				}
				rule := strings.HasPrefix(line, "─") && strings.Trim(line, "─") == ""
				if !rule && !strings.HasPrefix(line, "Ask · ") && !strings.HasPrefix(line, "☐ ") && !(strings.Contains(line, "☐ ") && strings.Contains(line, "Submit")) {
					continue
				}
				expanded := screenprompt.Parse("claude", lines[i:])
				if expanded != nil {
					params := expanded.Params
					full := params.Title
					if params.Body != nil && strings.HasPrefix(*params.Body, params.Title) {
						full = *params.Body
					}
					q := session.ClaudeQuestion{Header: claudeScreenHeader(expanded, params), Question: full, Multi: params.MultiSelect, Index: expanded.Question}
					for _, option := range params.Options {
						description := ""
						if option.Description != nil {
							description = *option.Description
						}
						q.Options = append(q.Options, session.ClaudeQuestionOption{Label: option.Label, Description: description})
					}
					if !matchClaudeQuestion(w.prompt, q) {
						break
					}
					w.displayParams = &params
				}
				break
			}
		}
	}
	return false
}

// sameClaudeAsk reports that the visible question (its head may be cut off)
// is the question parsed from the rows above: the same choices, and the
// visible text is part of the fuller one.
func sameClaudeAsk(visible, fuller *screenprompt.Prompt) bool {
	if visible.ChoiceSignature() != fuller.ChoiceSignature() {
		return false
	}
	text := func(p *screenprompt.Prompt) string {
		value := p.Params.Title
		if p.Params.Body != nil && (p.Params.QuestionLabel == nil || *p.Params.Body != *p.Params.QuestionLabel) {
			value += *p.Params.Body
		}
		return compactQuestion(strings.ReplaceAll(value, screenprompt.TruncatedNotice, ""))
	}
	shown := text(visible)
	return shown != "" && strings.Contains(text(fuller), shown)
}
