package guard

import (
	"io"
	"regexp"
	"sort"
	"strings"
	"unicode/utf8"

	"mvdan.cc/sh/v3/expand"
	"mvdan.cc/sh/v3/syntax"
)

// Group 1 is the secret. Matching only affects display and persisted records.
// A KEY= value runs to the end of its shell word (KEY='x'y is all secret).
var secretPatterns = []*regexp.Regexp{
	regexp.MustCompile(`(?i)Authorization\s*:\s*Bearer\s+["']?([^\s"']+)`),
	regexp.MustCompile(`\b((?:sk-|xox[bp]-|ghp_|github_pat_|AKIA)[A-Za-z0-9_-]+)`),
	regexp.MustCompile(`(?i)\b(?:[A-Za-z_][A-Za-z0-9_]*_(?:TOKEN|KEY|SECRET)|PASSWORD|TOKEN|KEY|SECRET)=((?:"[^"]*"|'[^']*'|[^\s;"'])+)`),
	regexp.MustCompile(`[A-Za-z][A-Za-z0-9+.-]*://([^/\s@]+:[^/\s@]+)@`),
}

// RedactSecrets masks recognized secrets without parsing shell syntax.
// Masking can join what remains around a secret into a new match (a bearer
// token cut at a quote, followed by "@host"), so it repeats until the text no
// longer changes.
func RedactSecrets(text string) string {
	return redactUntilStable(text, redactPasses)
}

const redactPasses = 8

// unstableRedaction replaces a whole text that still changed after the last
// pass. Bounding the passes keeps the work bounded, and a fixed mask keeps
// RedactSecrets idempotent: no pattern matches it.
const unstableRedaction = "***"

func redactUntilStable(text string, passes int) string {
	for range passes {
		next := maskSpans(text, secretSpans(text))
		if next == text {
			return text
		}
		text = next
	}
	if maskSpans(text, secretSpans(text)) != text {
		return unstableRedaction
	}
	return text
}

// keyValuePattern is the index of the KEY= pattern in secretPatterns.
const keyValuePattern = 2

// openQuoteAt returns the quote character that is open at offset in text, or 0.
// It follows shell quoting only far enough to tell whether a KEY= starts
// inside a quoted string: a backslash escapes the next byte outside single
// quotes, and a quote of the other kind is literal inside a quoted string.
func openQuoteAt(text string, offset int) byte {
	var open byte
	for i := 0; i < offset; i++ {
		switch c := text[i]; {
		case c == '\\' && open != '\'':
			i++
		case open == 0 && (c == '"' || c == '\''):
			open = c
		case c == open:
			open = 0
		}
	}
	return open
}

type secretSpan struct{ start, end int }

func secretSpans(text string) []secretSpan {
	var spans []secretSpan
	for n, pattern := range secretPatterns {
		for _, m := range pattern.FindAllStringSubmatchIndex(text, -1) {
			if n == keyValuePattern {
				// KEY= inside a quoted string ends at that string's closing
				// quote; reading on would treat the next quoted argument as
				// part of the value and hide the commands in between.
				if quote := openQuoteAt(text, m[0]); quote != 0 {
					if cut := strings.IndexByte(text[m[2]:m[3]], quote); cut >= 0 {
						m[3] = m[2] + cut
					}
					if m[3] == m[2] {
						continue
					}
				}
			}
			value := strings.Trim(text[m[2]:m[3]], "\"'")
			if environmentReference.MatchString(value) || m[2] > 0 && text[m[2]-1] == '$' && environmentName.MatchString(value) {
				continue
			}
			spans = append(spans, secretSpan{m[2], m[3]})
		}
	}
	sort.Slice(spans, func(i, j int) bool { return spans[i].start < spans[j].start })
	var merged []secretSpan
	for _, span := range spans {
		if len(merged) > 0 && span.start <= merged[len(merged)-1].end {
			if span.end > merged[len(merged)-1].end {
				merged[len(merged)-1].end = span.end
			}
		} else {
			merged = append(merged, span)
		}
	}
	return merged
}
func maskSpans(text string, spans []secretSpan) string {
	var out strings.Builder
	at := 0
	for _, span := range spans {
		out.WriteString(text[at:span.start])
		out.WriteString("***")
		at = span.end
	}
	out.WriteString(text[at:])
	return out.String()
}

var environmentName = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)
var environmentReference = regexp.MustCompile(`^\$[A-Za-z_][A-Za-z0-9_]*$`)

// BRIEF-2 criterion 9: restore qualifying values before pattern redaction.
func (i Input) restoreEnvironment(text string) string {
	type binding struct{ name, value string }
	var bindings []binding
	for key, value := range i.Env {
		if utf8.RuneCountInString(value) < 8 {
			continue
		}
		upper := strings.ToUpper(key)
		for _, part := range []string{"TOKEN", "KEY", "SECRET", "PASSWORD", "PASS", "AUTH", "CREDENTIAL", "COOKIE", "SESSION"} {
			if strings.Contains(upper, part) {
				bindings = append(bindings, binding{key, value})
				break
			}
		}
	}
	// Prefer a longer value to its prefix; aliases use a stable name.
	sort.Slice(bindings, func(a, b int) bool {
		if len(bindings[a].value) != len(bindings[b].value) {
			return len(bindings[a].value) > len(bindings[b].value)
		}
		return bindings[a].name < bindings[b].name
	})
	var pairs []string
	for _, binding := range bindings {
		pairs = append(pairs, binding.value, "$"+binding.name)
	}
	return strings.NewReplacer(pairs...).Replace(text)
}

func (i Input) redactedArgv() []string {
	if i.shellVariables != nil {
		return []string{redact(applyMasks(i.RawLine, i.writtenMasks(i.RawLine)))}
	}
	argv := append([]string{i.Command}, i.Args...)
	restored := make([]string, len(argv))
	for n, arg := range argv {
		restored[n] = i.restoreArgumentEnvironment(arg)
	}
	return redactArgv(i.writtenArgv(restored))
}

var secretArgument = regexp.MustCompile(`(?i)\b(?:[A-Za-z_][A-Za-z0-9_]*_(?:TOKEN|KEY|SECRET)|PASSWORD|TOKEN|KEY|SECRET)=`)

func redactArgument(arg string) string {
	if loc := secretArgument.FindStringIndex(arg); loc != nil {
		if environmentReference.MatchString(strings.Trim(arg[loc[1]:], "\"'")) {
			return arg
		}
		return arg[:loc[1]] + "***"
	}
	return arg
}

func redact(text string) string {
	// Decode shell words without running substitutions, so quotes around a whole
	// argument protect the same value as quotes immediately after '='.
	tree, _ := syntax.NewParser(syntax.Variant(syntax.LangBash)).Parse(strings.NewReader(text), "redaction")
	var spans []secretSpan
	if tree != nil {
		syntax.Walk(tree, func(node syntax.Node) bool {
			word, ok := node.(*syntax.Word)
			if !ok {
				return true
			}
			value, err := shellLiteral(&expand.Config{NoUnset: true}, word)
			if err == nil && redactArgument(value) != value {
				spans = append(spans, secretSpan{int(word.Pos().Offset()), int(word.End().Offset())})
				return false
			}
			return true
		})
	}
	if len(spans) > 0 {
		sort.Slice(spans, func(a, b int) bool { return spans[a].start < spans[b].start })
		text = maskSpans(text, spans)
	}
	return maskSpans(text, secretSpans(text))
}

type environmentWord struct {
	start, end        int
	literal, restored string
}

// Decode display copies only; command/process substitutions have no executor.
func (i Input) environmentWords(text string) []environmentWord {
	tree, _ := syntax.NewParser(syntax.Variant(syntax.LangBash)).Parse(strings.NewReader(text), "environment display")
	var words []environmentWord
	if tree != nil {
		syntax.Walk(tree, func(node syntax.Node) bool {
			word, ok := node.(*syntax.Word)
			if !ok {
				return true
			}
			literal, err := shellLiteral(&expand.Config{NoUnset: true}, word)
			if err != nil {
				return true
			}
			field, ok := singleDisplayField(&expand.Config{NoUnset: true}, word)
			if !ok {
				return true
			}
			restored := i.restoreEnvironment(field)
			if restored == field {
				return true
			}
			words = append(words, environmentWord{int(word.Pos().Offset()), int(word.End().Offset()), literal, restored})
			return false
		})
	}
	return words
}

func (i Input) restoreShellEnvironment(text string) string {
	words := i.environmentWords(text)
	sort.Slice(words, func(a, b int) bool { return words[a].start > words[b].start })
	for _, word := range words {
		text = text[:word.start] + word.restored + text[word.end:]
	}
	return text
}

func (i Input) restoreArgumentEnvironment(text string) string {
	// The policy parser's Literal result can retain unquoted backslashes.
	// Match that representation to the decoded word without changing policy argv.
	words := i.environmentWords(i.RawLine)
	sort.Slice(words, func(a, b int) bool { return len(words[a].literal) > len(words[b].literal) })
	var pairs []string
	for _, word := range words {
		if word.literal != "" {
			pairs = append(pairs, word.literal, word.restored)
		}
	}
	text = strings.NewReplacer(pairs...).Replace(text)
	return i.restoreEnvironment(text)
}

// Argv boundaries are authoritative when shell quoting is no longer available.
func (i Input) redact(text string) string {
	var lines []string
	for _, raw := range []string{i.RawLine, i.TriggerCommand, i.Env["IKESU_GUARD_PARENT_COMMAND"]} {
		if raw == "" {
			continue
		}
		restored := i.restoreShellEnvironment(raw)
		text = strings.ReplaceAll(text, raw, restored)
		lines = append(lines, i.restoreArgumentEnvironment(restored))
	}
	text = i.restoreShellEnvironment(text)
	text = i.restoreArgumentEnvironment(text)
	text = i.hideWritten(text, lines)
	argv := append([]string{i.Command}, i.Args...)
	restored := make([]string, len(argv))
	for n, arg := range argv {
		restored[n] = i.restoreArgumentEnvironment(arg)
	}
	for n, written := range i.writtenArgv(restored) {
		original, safe := argv[n], redactArgument(written)
		if safe == original {
			continue
		}
		quoted, err := syntax.Quote(original, syntax.LangBash)
		if err == nil {
			text = strings.ReplaceAll(text, quoted, safe)
		}
		text = strings.ReplaceAll(text, original, safe)
	}
	return redact(text)
}

func redactArgv(argv []string) []string {
	safe := make([]string, len(argv))
	for n, arg := range argv {
		safe[n] = redactArgument(arg)
	}
	argv = safe
	spans := secretSpans(strings.Join(argv, " "))
	out := make([]string, len(argv))
	offset := 0
	for n, arg := range argv {
		var local []secretSpan
		for _, span := range spans {
			start, end := max(span.start-offset, 0), min(span.end-offset, len(arg))
			if start < end {
				local = append(local, secretSpan{start, end})
			}
		}
		out[n] = maskSpans(arg, local)
		offset += len(arg) + 1
	}
	return out
}

type redactedWriter struct {
	io.Writer
	input Input
}

func (w redactedWriter) Write(data []byte) (int, error) {
	_, err := io.WriteString(w.Writer, w.input.redact(w.input.hideSecretVariables(string(data))))
	if err != nil {
		return 0, err
	}
	return len(data), nil
}
