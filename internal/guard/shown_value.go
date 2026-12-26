package guard

import (
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"mvdan.cc/sh/v3/syntax"
)

const (
	shownValueRunes   = 1024     // 対象のパスを読めるよう、長めに出す
	shownValueBytes   = 64 << 10 // これより長い値は出さない
	secretValueLength = 4        // 名前が秘密の変数の値と同じ値を隠す長さ
	secretPartLength  = 8        // 名前が秘密の変数の値を一部に含む値を隠す長さ
)

// pathValue は、値がパスの形か。区切りがあり、最初の名前が実在するか . か .. のものに限る。
func (i Input) pathValue(value string) bool {
	if value == "." || value == ".." {
		return true
	}
	if len(value) > shownValueBytes || !strings.Contains(value, "/") || strings.Contains(value, "://") || strings.Contains(value, " -") {
		return false
	}
	return i.knownPath(value)
}

func (i Input) knownPath(value string) bool {
	first, _, _ := strings.Cut(strings.TrimPrefix(value, "/"), "/")
	base := "/" + first
	if !strings.HasPrefix(value, "/") {
		if i.CwdUncertain || !filepath.IsAbs(i.Cwd) {
			return first == "." || first == ".."
		}
		base = filepath.Join(i.Cwd, first)
	}
	info, err := os.Stat(base)
	return err == nil && info.IsDir()
}

// secretVariableName は、名前から秘密の値を入れる変数と見なすか。迷う名前は隠す側に倒す。
func secretVariableName(name string) bool {
	upper := strings.ReplaceAll(strings.ToUpper(name), "AUTHOR_", "_") // GIT_AUTHOR_NAME など
	if upper == "PWD" || upper == "OLDPWD" {
		return false
	}
	for _, part := range []string{"TOKEN", "KEY", "SECRET", "PASS", "PWD", "AUTH", "CRED", "COOKIE", "SESSION", "PRIVATE", "SIGNATURE", "SIGNING", "BEARER", "JWT", "WEBHOOK", "CERT", "DATABASE_URL", "DB_URL", "CONNECTION", "MNEMONIC"} {
		if strings.Contains(upper, part) {
			return true
		}
	}
	for _, word := range strings.Split(upper, "_") {
		if has([]string{"PIN", "OTP", "TOTP", "MFA", "PAT", "PW", "DSN", "SALT", "SEED", "SID", "NONCE"}, word) {
			return true
		}
	}
	return false
}

var knownTokens = regexp.MustCompile(`(?:gh[pousr]_|glpat-|npm_|xapp-|xox[a-z]-|[srp]k_(?:live|test)_|AIza|ASIA|SG\.|hf_|eyJ)[A-Za-z0-9_-]{4,}`)

// secretVariableValue は、値から秘密と見なすか。
func (i Input) secretVariableValue(value string, secrets []string) bool {
	if len(value) > shownValueBytes || RedactSecrets(value) != value || i.redact(value) != value || knownTokens.MatchString(value) {
		return true
	}
	return slices.ContainsFunc(secrets, func(secret string) bool {
		return value == secret || len(secret) >= secretPartLength && strings.Contains(value, secret)
	})
}

// secretValues は、guard が知っている変数のうち、名前が秘密のものの値。別の名前へ写した値も隠す
// ために使う。パス（鍵ファイルの場所など）は、その下のパスを全部隠してしまうので入れない。
func (i Input) secretValues() []string {
	var out []string
	add := func(name, value string) {
		if len(value) >= secretValueLength && secretVariableName(name) && !(strings.HasPrefix(value, "/") && i.knownPath(value)) {
			out = append(out, value)
		}
	}
	for s := i.variableScope; s != nil; s = s.parent {
		s.analyze()
		for name, value := range s.input.Env {
			add(name, value)
		}
		for name, value := range s.input.shellVariables {
			add(name, value)
		}
		for name, values := range s.input.shellArrays {
			for _, value := range values {
				add(name, value)
			}
		}
		for name, a := range s.assigned {
			add(name, a.value)
		}
	}
	return out
}

// displayValue は、値を1行の読める文字にする。制御文字・双方向文字・見えない文字・続いた空白は
// \ で書き、長い値は途中を省く。cut は省いた文字数。
func displayValue(value string) (text string, escaped bool, cut int) {
	const limit = shownValueRunes
	head, tail := value, ""
	if n := utf8.RuneCountInString(value); n > limit {
		runes := []rune(value)
		cut = n - limit
		keep := limit * 2 / 3
		head, tail = string(runes[:keep]), string(runes[n-(limit-keep):])
	}
	head, first := escapeValue(head)
	if cut > 0 {
		var last bool
		tail, last = escapeValue(tail)
		return head + " … " + tail, first || last, cut
	}
	return head, first, 0
}

func escapeValue(value string) (string, bool) {
	hidden := false
	for n, r := range value {
		if hiddenRune(value, n, r) {
			hidden = true
			break
		}
	}
	if !hidden {
		return value, false
	}
	var b strings.Builder
	for n, r := range value {
		switch {
		case r == '\\':
			b.WriteString(`\\`)
		case r == utf8.RuneError && !strings.HasPrefix(value[n:], "\uFFFD"):
			b.WriteString(hexEscape(`\x`, rune(value[n]), 2))
		case !hiddenRune(value, n, r):
			b.WriteRune(r)
		case r == '\n':
			b.WriteString(`\n`)
		case r == '\r':
			b.WriteString(`\r`)
		case r == '\t':
			b.WriteString(`\t`)
		case r < 0x80:
			b.WriteString(hexEscape(`\x`, r, 2))
		case r > 0xFFFF:
			b.WriteString(hexEscape(`\U`, r, 8))
		default:
			b.WriteString(hexEscape(`\u`, r, 4))
		}
	}
	return b.String(), true
}

func hexEscape(prefix string, r rune, width int) string {
	const digits = "0123456789abcdef"
	out := make([]byte, width)
	for n := width - 1; n >= 0; n-- {
		out[n] = digits[r&0xF]
		r >>= 4
	}
	return prefix + string(out)
}

// hiddenRune は、画面で見えない・並びを変える・行を偽れる文字か。空白は、値の端と、続いた時だけ。
func hiddenRune(value string, n int, r rune) bool {
	if r == ' ' {
		return n == 0 || n == len(value)-1 || value[n-1] == ' ' || value[n+1] == ' '
	}
	if r == utf8.RuneError && !strings.HasPrefix(value[n:], "\uFFFD") {
		return true
	}
	// 文字の種類は「文字」でも、何も描かれないもの。
	switch r {
	case 0x115F, 0x1160, 0x2800, 0x3164, 0xFFA0:
		return true
	}
	// 右から左へ書く文字は、まわりの文字の並びを変える。
	if r >= 0x590 && r <= 0x8FF || r >= 0xFB1D && r <= 0xFDFF || r >= 0xFE70 && r <= 0xFEFF || r >= 0x10800 && r <= 0x10FFF || r >= 0x1E800 && r <= 0x1EFFF {
		return true
	}
	return !unicode.IsPrint(r) || unicode.Is(unicode.Variation_Selector, r)
}

// hideSecretVariables は、判定のために展開した文から、行が読む変数の秘密の値を隠す。画面・記録・
// エージェントへの出力に使う（コマンドそのものは展開せず、変数の名前のまま出る）。
func (i Input) hideSecretVariables(text string) string {
	for _, secret := range i.secretTexts() {
		if len(secret) >= secretValueLength {
			text = strings.ReplaceAll(text, secret, "***")
		}
	}
	return text
}

// hideSecretLines は、短い秘密の値も残さないよう、値を含む行をまるごと差し替える（消える数の説明に使う）。
func (i Input) hideSecretLines(text string) string {
	secrets := i.secretTexts()
	if len(secrets) == 0 || text == "" {
		return text
	}
	lines := strings.Split(text, "\n")
	for n, line := range lines {
		for _, secret := range secrets {
			if strings.Contains(line, secret) {
				lines[n] = "- 秘密の値の可能性がある名前を含むため、この行は表示しません"
				break
			}
		}
	}
	return strings.Join(lines, "\n")
}

// secretTexts は、行（と外側の行）が読む変数のうち、秘密と見なす値。画面での書き方の違いも並べる。
func (i Input) secretTexts() []string {
	scope := i.variableScope
	if scope == nil {
		return nil
	}
	if scope.secretsDone {
		return scope.secrets
	}
	scope.secretsDone = true
	var known []string
	seen := map[string]bool{}
	for s := scope; s != nil; s = s.parent {
		if !strings.Contains(s.line, "$") {
			continue
		}
		if known == nil {
			known = i.secretValues()
		}
		tree, err := syntax.NewParser(syntax.Variant(syntax.LangBash)).Parse(strings.NewReader(s.line), "secret variables")
		if err != nil {
			continue
		}
		for _, use := range i.variableUses(tree, s, 0) {
			name := use.param.Param.Value
			for _, value := range s.values(name) {
				if value == "" || !secretVariableName(name) && !i.secretVariableValue(value, known) {
					continue
				}
				quoted := strconv.Quote(value)
				for _, form := range []string{value, strings.TrimRight(value, "/"), filepath.Clean(value), quoted[1 : len(quoted)-1]} {
					if form != "" && form != "/" && form != "." && !seen[form] {
						seen[form] = true
						scope.secrets = append(scope.secrets, form)
					}
				}
			}
		}
	}
	// 長いものから隠し、一部だけが残らないようにする。
	slices.SortFunc(scope.secrets, func(a, b string) int { return len(b) - len(a) })
	return scope.secrets
}

// values は、行と外側の行が知っている name の値を全部返す（配列は要素ごと）。
func (s *variableScope) values(name string) []string {
	var out []string
	for ; s != nil; s = s.parent {
		for _, from := range []map[string]string{s.input.shellVariables, s.input.Env} {
			if value, ok := from[name]; ok {
				out = append(out, value)
			}
		}
		for _, value := range s.input.shellArrays[name] {
			out = append(out, value)
		}
		if a, ok := s.assigned[name]; ok {
			out = append(out, a.value)
		}
	}
	return out
}
