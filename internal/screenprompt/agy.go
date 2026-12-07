package screenprompt

import (
	"regexp"
	"strconv"
	"strings"

	"github.com/kazuph/ikesu/internal/agyview"
	"github.com/kazuph/ikesu/internal/api"
)

var agyFinalFooter = regexp.MustCompile(`(?:^|·)\s*enter (?:Submit All|Submit)\s*(?:·|$)`)
var agyHeader = regexp.MustCompile(`^Question ([1-9][0-9]*)/([1-9][0-9]*):\s*(.*)$`)

// Parse only the observed Question form, including its navigation footer.
// Review screens are intentionally not actionable.
func parseAgy(screen []string) *Prompt {
	footerIdx, footerTrim, editor := findActiveAgyFooter(screen)
	if footerIdx < 0 {
		return nil
	}

	var editorLines []string
	optionsEnd := footerIdx
	if editor {
		yourAnswerIdx := -1
		for i := footerIdx - 1; i >= 0; i-- {
			if strings.TrimSpace(screen[i]) != "Your answer:" {
				continue
			}
			if _, ok := agyview.HasWriteInOptionBlock(screen[:i]); ok {
				yourAnswerIdx = i
				break
			}
		}
		if yourAnswerIdx < 0 {
			return nil
		}
		editorLines = screen[yourAnswerIdx+1 : footerIdx]
		optionsEnd = yourAnswerIdx
	}

	optStart, ok := agyview.HasWriteInOptionBlock(screen[:optionsEnd])
	if !ok {
		return nil
	}
	lastOptIdx := optionsEnd - 1
	for lastOptIdx >= optStart && strings.TrimSpace(screen[lastOptIdx]) == "" {
		lastOptIdx--
	}

	headerRegion := screen[:optStart]
	headerIdx := -1
	var headerMatch []string
	for i := len(headerRegion) - 1; i >= 0; i-- {
		if m := agyHeader.FindStringSubmatch(strings.TrimSpace(headerRegion[i])); m != nil {
			headerIdx = i
			headerMatch = m
			break
		}
	}

	var index, total int
	var questionLabel *string
	var title string
	truncated := false
	columns := screenColumns(screen)

	if headerIdx >= 0 {
		if !validAgyRuleAboveHeader(headerRegion[:headerIdx]) {
			return nil
		}
		for _, line := range headerRegion[headerIdx+1:] {
			if isAgyBoundary(strings.TrimSpace(line)) {
				return nil
			}
		}
		index, _ = strconv.Atoi(headerMatch[1])
		total, _ = strconv.Atoi(headerMatch[2])
		if index > total {
			return nil
		}
		if editor {
			if footerTrim != "enter Submit · esc Back" && !(index == total && footerTrim == "enter Submit All · esc Back") {
				return nil
			}
		} else if !agyFooter(footerTrim, index == total) && !(total == 1 && agySingleFooter(footerTrim)) {
			return nil
		}
		lbl := "Question " + headerMatch[1] + "/" + headerMatch[2]
		questionLabel = &lbl

		bodyLines := trimTrailingBlanks(headerRegion[headerIdx+1:])
		var titleLines []string
		if firstLine := strings.TrimSpace(headerMatch[3]); firstLine != "" {
			titleLines = append(titleLines, firstLine)
		}
		titleLines = append(titleLines, bodyLines...)
		title = joinAgyTitle(titleLines, columns)
		if title == "" {
			return nil
		}
	} else {
		if hasBrokenAgyHeader(headerRegion) {
			return nil
		}
		if editor {
			if footerTrim != "enter Submit · esc Back" && footerTrim != "enter Submit All · esc Back" {
				return nil
			}
			index, total = 1, 1
		} else if agySingleFooter(footerTrim) || agyFooter(footerTrim, true) {
			index, total = 1, 1
		} else if agyFooter(footerTrim, false) {
			index, total = 1, 2
		} else {
			return nil
		}
		truncated = true
		visibleBody := joinAgyTitle(extractClippedAgyBody(headerRegion), columns)
		if visibleBody == "" {
			return nil
		}
		title = TruncatedNotice + "\n\n" + visibleBody
	}

	p := &Prompt{
		AgyQuestion:     true,
		Truncated:       truncated,
		TextOpen:        editor,
		editorSubmitAll: editor && footerTrim == "enter Submit All · esc Back",
		Cursor:          -1,
		Progress:        -1,
		Keys:            map[string]string{},
		Checked:         map[string]bool{},
		Question:        index,
		Total:           total,
	}
	if editor {
		var text strings.Builder
		for _, line := range editorLines {
			text.WriteString(strings.TrimSpace(line))
			text.WriteByte('\n')
		}
		p.TextValue = text.String()
	}

	p.Params.Kind = "agent_prompt"
	p.Params.QuestionLabel = questionLabel
	p.Params.Title = title
	p.Params.AllowText = true

	selected := 0
	writeIn := false
	prevOptionLine := ""
	for _, line := range screen[optStart : lastOptIdx+1] {
		row := agyview.OptionRow.FindStringSubmatch(line)
		if row == nil {
			if len(p.Params.Options) > 0 && !writeIn {
				last := &p.Params.Options[len(p.Params.Options)-1]
				last.Label += wrappedSeparator(prevOptionLine, line, columns) + strings.TrimSpace(line)
				prevOptionLine = line
				continue
			}
			return nil
		}
		prevOptionLine = line
		id, value := row[2], strings.TrimSpace(row[3])
		if id != strconv.Itoa(len(p.Items)+1) || value == "" {
			return nil
		}
		p.Items = append(p.Items, id)
		if row[1] != "" {
			selected++
			p.Cursor = len(p.Items) - 1
		}
		if value == "Write-in..." {
			if writeIn {
				return nil
			}
			writeIn = true
			p.TextID = id
			continue
		}
		if writeIn || checkbox.MatchString(value) {
			return nil
		}
		p.Params.Options = append(p.Params.Options, api.DecisionOption{ID: id, Label: value, Role: "other"})
	}
	if !writeIn || selected != 1 || len(p.Params.Options) == 0 {
		return nil
	}
	if editor && p.Cursor != len(p.Items)-1 {
		return nil
	}
	presentQuestion(p)
	return p
}

func findActiveAgyFooter(screen []string) (idx int, trim string, editor bool) {
	for i := len(screen) - 1; i >= 0; i-- {
		t := strings.TrimSpace(screen[i])
		isEditor := t == "enter Submit · esc Back" || t == "enter Submit All · esc Back"
		isChoice := strings.Contains(t, "↑/↓ Navigate") && strings.Contains(t, "enter ") && !strings.Contains(t, "Toggle")
		if !isEditor && !isChoice {
			continue
		}
		if agyview.Tail(screen[i+1:]) {
			return i, t, isEditor
		}
		return -1, "", false
	}
	return -1, "", false
}

func validAgyRuleAboveHeader(aboveHeader []string) bool {
	j := len(aboveHeader) - 1
	for j >= 0 && strings.TrimSpace(aboveHeader[j]) == "" {
		j--
	}
	if j < 0 || !solidRule(aboveHeader[j]) {
		// Header sat at the very top of the viewport with its top rule already scrolled off.
		return j < 0
	}
	k := j - 1
	for k >= 0 && strings.TrimSpace(aboveHeader[k]) == "" {
		k--
	}
	return k < 0 || strings.TrimSpace(aboveHeader[k]) == "Question"
}

func hasBrokenAgyHeader(lines []string) bool {
	for i, line := range lines {
		if strings.TrimSpace(line) != "Question" || i+1 >= len(lines) || !solidRule(lines[i+1]) {
			continue
		}
		j := i + 2
		for j < len(lines) && strings.TrimSpace(lines[j]) == "" {
			j++
		}
		if j < len(lines) && !agyHeader.MatchString(strings.TrimSpace(lines[j])) {
			return true
		}
	}
	return false
}

func trimTrailingBlanks(lines []string) []string {
	end := len(lines)
	for end > 0 && strings.TrimSpace(lines[end-1]) == "" {
		end--
	}
	return lines[:end]
}

func isClippedBodyStop(trim string) bool {
	if isAgyBoundary(trim) ||
		strings.HasPrefix(trim, "⚠ ") ||
		strings.HasPrefix(trim, "⎿ ") ||
		strings.HasPrefix(trim, "╭─") ||
		strings.HasPrefix(trim, "╰─") ||
		strings.Contains(trim, "Antigravity CLI ") ||
		strings.HasPrefix(trim, "○ Thought for ") ||
		strings.HasPrefix(trim, "○ Running ") {
		return true
	}
	for _, prefix := range []string{"● Ran ", "● Explored ", "● Read ", "● Edited ", "● Used ", "● Created ", "● Updated ", "● Searched "} {
		if strings.HasPrefix(trim, prefix) {
			return true
		}
	}
	return false
}

func extractClippedAgyBody(lines []string) []string {
	trimmed := trimTrailingBlanks(lines)
	start := 0
	for i := len(trimmed) - 1; i >= 0; i-- {
		t := strings.TrimSpace(trimmed[i])
		if !isClippedBodyStop(t) {
			continue
		}
		start = i + 1
		if strings.HasPrefix(t, "○ Thought for ") && !strings.HasSuffix(t, ")") {
			for j := start; j < len(trimmed); j++ {
				jt := strings.TrimSpace(trimmed[j])
				if jt == "" {
					break
				}
				if strings.HasSuffix(jt, ")") {
					start = j + 1
					break
				}
			}
		}
		break
	}
	for start < len(trimmed) && strings.TrimSpace(trimmed[start]) == "" {
		start++
	}
	return trimmed[start:]
}

func agyComparableBody(p *Prompt) string {
	text := p.Params.Title
	if text != "" && p.Params.Body != nil && questionHeading(*p.Params.Body) == text && len([]rune(*p.Params.Body)) > questionBodyThreshold {
		text = *p.Params.Body
	}
	text = strings.TrimSpace(strings.TrimPrefix(text, TruncatedNotice))
	return stableText(text)
}

// MatchesClippedAgyEdit verifies that a newly opened/expanded Write-in editor view
// whose top scrolled further off-screen still belongs to the same agy prompt
// (matching options verbatim and requiring the visible body to be a suffix of orig).
func (p *Prompt) MatchesClippedAgyEdit(current *Prompt) bool {
	if p == nil || current == nil || !p.AgyQuestion || !current.AgyQuestion || !current.TextOpen || !current.Truncated {
		return false
	}
	if current.editorSubmitAll && p.Total > 1 && p.Question < p.Total {
		return false
	}
	if p.Params.AllowText != current.Params.AllowText ||
		p.Params.MultiSelect != current.Params.MultiSelect ||
		p.TextID != current.TextID ||
		len(p.Params.Options) != len(current.Params.Options) {
		return false
	}
	for i, o := range p.Params.Options {
		co := current.Params.Options[i]
		if o.ID != co.ID || stableText(o.Label) != stableText(co.Label) {
			return false
		}
	}
	origBody := agyComparableBody(p)
	currBody := agyComparableBody(current)
	if currBody == "" {
		return false
	}
	return origBody != "" && strings.HasSuffix(origBody, currBody)
}

func joinAgyTitle(lines []string, columns int) string {
	var paragraphs []string
	var current []string
	for _, line := range lines {
		if line == "" {
			if len(current) > 0 {
				paragraphs = append(paragraphs, joinWrapped(current, columns))
				current = nil
			}
			continue
		}
		current = append(current, line)
	}
	if len(current) > 0 {
		paragraphs = append(paragraphs, joinWrapped(current, columns))
	}
	return strings.Join(paragraphs, "\n\n")
}

func isAgyBoundary(trim string) bool {
	return solidRule(trim) || strings.Contains(trim, "↑/↓ Navigate") || strings.HasPrefix(trim, "esc to cancel") || trim == "Question" || agyHeader.MatchString(trim)
}

// A lone question (1/1, observed in agy 1.5.17 on 2026-11-26) has no Next and no
// Submit: "↑/↓ Navigate · enter Select · esc Skip", and enter answers it. The
// caller checks 1/1; detection uses the same footer rule (agyview.ShortFooter).
func agySingleFooter(line string) bool { return agyview.ShortFooter(line) }

// The final question submits its answer directly; no separate submit key is sent.
func agyFooter(line string, final bool) bool {
	if !strings.Contains(line, "↑/↓ Navigate") || strings.Contains(line, "Toggle") {
		return false
	}
	if final {
		return agyFinalFooter.MatchString(line) || strings.Contains(line, "enter Write-in")
	}
	return strings.Contains(line, "→ Next") && (strings.Contains(line, "enter Select") || strings.Contains(line, "enter Write-in")) && strings.Contains(line, "esc Skip")
}
