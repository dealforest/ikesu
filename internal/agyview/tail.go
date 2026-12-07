// Package agyview recognizes the observed terminal rows below an agy Ask footer.
package agyview

import (
	"regexp"
	"strconv"
	"strings"
)

// The status row starts with "esc to cancel"; the right side names the model and
// effort, sometimes after the mode ("auto · "), and may add parts such as "1 task(s) · /tasks".
// Narrow panes may leave only a single space or a " · " separator after "esc to cancel".
var status = regexp.MustCompile(`^esc to cancel(?:\s+\S.*)?$`)

// Quota rows under the status row. Observed forms (agy 1.5.x):
//   - one row "Gemini 5h 3% (2h39m) · wk 6% (6d16h) │ Claude/GPT 5h 0% (<1m) · wk 50% (1d22h)",
//     with or without " │ Argon wk 0% (...)" at the end;
//   - the same parts wrapped onto separate rows in a narrow pane, the last one possibly cut off;
//   - "quota: --" before the first figures arrive.
//
// Each part must follow the observed figures ("5h 3% (2h39m) · wk 6% (6d16h)", "wk 0% (6d)"),
// cut anywhere from the right but never before the first window: ordinary output such as
// "Gemini finished" is not a quota row.
var (
	quotaWindow  = regexp.MustCompile(`^[0-9]+h$`)
	quotaPercent = regexp.MustCompile(`^[0-9]+%$`)
	quotaParen   = regexp.MustCompile(`^\([^()]*\)$`)
	// The last token may be cut by the pane edge.
	quotaPercentCut = regexp.MustCompile(`^[0-9]+%?$`)
	quotaParenCut   = regexp.MustCompile(`^\([^()]*\)?$`)
)

type quotaToken struct {
	full, cut func(string) bool
}

func literal(word string) quotaToken {
	return quotaToken{func(s string) bool { return s == word }, func(s string) bool { return s != "" && strings.HasPrefix(word, s) }}
}

var (
	percentToken = quotaToken{quotaPercent.MatchString, quotaPercentCut.MatchString}
	parenToken   = quotaToken{quotaParen.MatchString, quotaParenCut.MatchString}
	// "Gemini 5h 3% (2h39m) · wk 6% (6d16h)"; the name and window must be whole.
	modelQuota = []quotaToken{{quotaWindow.MatchString, quotaWindow.MatchString}, percentToken, parenToken, literal("·"), literal("wk"), percentToken, parenToken}
	// "Argon wk 0% (6d)"
	argonQuota = []quotaToken{literal("wk"), percentToken, parenToken}
)

func quotaPart(part string) bool {
	fields := strings.Fields(part)
	if len(fields) < 2 {
		return false
	}
	var tokens []quotaToken
	switch fields[0] {
	case "Gemini", "Claude/GPT":
		tokens = modelQuota
	case "Argon":
		tokens = argonQuota
	default:
		return false
	}
	rest := fields[1:]
	if len(rest) > len(tokens) {
		return false
	}
	for i, field := range rest {
		if i == len(rest)-1 && !tokens[i].cut(field) || i < len(rest)-1 && !tokens[i].full(field) {
			return false
		}
	}
	return true
}

const maxQuotaRows = 3

func quotaRow(line string) bool {
	if line == "quota: --" {
		return true
	}
	parts := strings.Split(line, "│")
	for i, part := range parts {
		part = strings.TrimSpace(part)
		// After a whole part and a separator, the pane edge may cut the next part
		// anywhere: "│ Claude/GPT 5", "│ Cl", or right after "│".
		if i > 0 && i == len(parts)-1 && quotaPartCut(part) {
			continue
		}
		if !quotaPart(part) {
			return false
		}
	}
	return true
}

var quotaWindowCut = regexp.MustCompile(`^[0-9]+h?$`)

func quotaPartCut(part string) bool {
	if part == "" {
		return true
	}
	fields := strings.Fields(part)
	for _, name := range []string{"Gemini", "Claude/GPT", "Argon"} {
		if len(fields) == 1 && strings.HasPrefix(name, fields[0]) {
			return true
		}
		if len(fields) == 2 && fields[0] == name && (name == "Argon" && strings.HasPrefix("wk", fields[1]) || name != "Argon" && quotaWindowCut.MatchString(fields[1])) {
			return true
		}
	}
	return false
}

// Tail accepts only the observed cancel/status line and the optional quota rows.
func Tail(lines []string) bool {
	seenStatus, quotaRows := false, 0
	for _, line := range lines {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		if !seenStatus && status.MatchString(line) {
			seenStatus = true
			continue
		}
		if seenStatus && quotaRows < maxQuotaRows && quotaRow(line) {
			quotaRows++
			continue
		}
		return false
	}
	return seenStatus
}

var questionHeader = regexp.MustCompile(`^\s*Question ([1-9][0-9]*)/([1-9][0-9]*):`)

// OptionRow matches selectable agy choice rows (which carry a leading cursor or indentation),
// distinguishing them from column-0 numbered bullets inside a question body.
var OptionRow = regexp.MustCompile(`^(?:\s*([❯›>])\s*|\s+)(\d+)\.\s+(.*)$`)
var optionCheckbox = regexp.MustCompile(`^\[([ ✔✓xX])\]\s*(.*)$`)

func isRule(line string) bool {
	t := strings.TrimSpace(line)
	return strings.HasPrefix(t, "─") && strings.Trim(t, "─") == ""
}

func isPromptBoundary(trim string) bool {
	return isRule(trim) || strings.Contains(trim, "↑/↓ Navigate") || strings.HasPrefix(trim, "esc to cancel") || trim == "Question" || questionHeader.MatchString(trim)
}

func hasBrokenQuestionHeader(lines []string) bool {
	for i, line := range lines {
		if strings.TrimSpace(line) != "Question" || i+1 >= len(lines) || !isRule(lines[i+1]) {
			continue
		}
		j := i + 2
		for j < len(lines) && strings.TrimSpace(lines[j]) == "" {
			j++
		}
		if j < len(lines) && !questionHeader.MatchString(strings.TrimSpace(lines[j])) {
			return true
		}
	}
	return false
}

// HasWriteInOptionBlock checks whether lines end (ignoring trailing blanks) with a valid
// consecutive agy 1..N option block ending in "N. Write-in...", returning the start row index.
func HasWriteInOptionBlock(lines []string) (int, bool) {
	lastIdx := len(lines) - 1
	for lastIdx >= 0 && strings.TrimSpace(lines[lastIdx]) == "" {
		lastIdx--
	}
	if lastIdx < 1 {
		return 0, false
	}
	lastMatch := OptionRow.FindStringSubmatch(lines[lastIdx])
	if lastMatch == nil || strings.TrimSpace(lastMatch[3]) != "Write-in..." {
		return 0, false
	}
	total, err := strconv.Atoi(lastMatch[2])
	if err != nil || total < 2 {
		return 0, false
	}
	expected := total - 1
	optStart := -1
	for i := lastIdx - 1; i >= 0; i-- {
		line := lines[i]
		trim := strings.TrimSpace(line)
		if trim == "" || isPromptBoundary(trim) {
			return 0, false
		}
		if m := OptionRow.FindStringSubmatch(line); m != nil {
			n, err := strconv.Atoi(m[2])
			if err != nil || n != expected {
				return 0, false
			}
			expected--
			if expected == 0 {
				optStart = i
				break
			}
		}
	}
	if optStart < 0 {
		return 0, false
	}
	selected := 0
	seenWriteIn := false
	for _, line := range lines[optStart : lastIdx+1] {
		m := OptionRow.FindStringSubmatch(line)
		if m == nil {
			continue
		}
		if m[1] != "" {
			selected++
		}
		val := strings.TrimSpace(m[3])
		if val == "" || optionCheckbox.MatchString(val) {
			return 0, false
		}
		if val == "Write-in..." {
			if seenWriteIn {
				return 0, false
			}
			seenWriteIn = true
		} else if seenWriteIn {
			return 0, false
		}
	}
	if selected != 1 || !seenWriteIn {
		return 0, false
	}
	return optStart, true
}

// ShortFooter is the footer of a lone question on a choice: "enter Select" with
// no Next and no Submit. It is valid only under "Question 1/1:"; in a longer set
// the last one shows Submit. A Write-in row ("enter Write-in") is the last
// question's own footer for any set size and is not a short footer.
func ShortFooter(line string) bool {
	return strings.Contains(line, "↑/↓ Navigate") && !strings.Contains(line, "→ Next") && !strings.Contains(line, "Submit") &&
		!strings.Contains(line, "Toggle") && strings.Contains(line, "enter Select") && strings.Contains(line, "esc Skip")
}

func HasCurrentFooter(lines []string) bool {
	for i := len(lines) - 1; i >= 0; i-- {
		if strings.Contains(lines[i], "↑/↓ Navigate") && strings.Contains(lines[i], "enter ") {
			if !Tail(lines[i+1:]) {
				return false
			}
			above := lines[:i]
			if idx, oneOfOne, found := findQuestionHeaderAbove(above); found {
				if hasRuleWithWrongHeadingAbove(above[:idx]) {
					return false
				}
				if ShortFooter(lines[i]) && !oneOfOne {
					return false
				}
				return true
			}
			if hasBrokenQuestionHeader(above) {
				return false
			}
			_, ok := HasWriteInOptionBlock(above)
			return ok
		}
	}
	return false
}

func findQuestionHeaderAbove(lines []string) (idx int, oneOfOne bool, found bool) {
	for i := len(lines) - 1; i >= 0; i-- {
		if m := questionHeader.FindStringSubmatch(lines[i]); m != nil {
			return i, m[1] == "1" && m[2] == "1", true
		}
	}
	return -1, false, false
}

func hasRuleWithWrongHeadingAbove(aboveHeader []string) bool {
	j := len(aboveHeader) - 1
	for j >= 0 && strings.TrimSpace(aboveHeader[j]) == "" {
		j--
	}
	if j >= 0 && isRule(aboveHeader[j]) {
		k := j - 1
		for k >= 0 && strings.TrimSpace(aboveHeader[k]) == "" {
			k--
		}
		if k >= 0 && strings.TrimSpace(aboveHeader[k]) != "Question" {
			return true
		}
	}
	return false
}

// HasCancelTail reports whether the rows below the last horizontal rule
// consist solely of the observed "esc to cancel" status row and optional
// quota rows.
func HasCancelTail(lines []string) bool {
	for i := len(lines) - 1; i >= 0; i-- {
		t := strings.TrimSpace(lines[i])
		if t == "" {
			continue
		}
		if strings.HasPrefix(t, "───") && strings.Trim(t, "─") == "" {
			return Tail(lines[i+1:])
		}
	}
	return false
}
