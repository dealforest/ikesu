package guard

import (
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"

	"mvdan.cc/sh/v3/expand"
	"mvdan.cc/sh/v3/syntax"
)

// コマンドへじかに書いた秘密の伏せ字。秘密の渡し方は並べきれないため、代入の値とヘッダーの値は、
// 見せてよいと分かるものだけを残す。表示と記録だけに使い、判定と承認の照合には使わない。

// writtenMask は、行の中の1か所（代入の全体か1語）と、その伏せ字。
type writtenMask struct {
	start, end int
	text, safe string
}

const writtenDepth = 4 // bash -c の中の bash -c … をたどる深さ

var (
	writtenAssignment = regexp.MustCompile(`^(\$?["'])?([A-Za-z_][A-Za-z0-9_]*(?:\[[^\]=]*\])?\+?=)`)
	writtenHeader     = regexp.MustCompile("^(\\$?[\"'])?([A-Za-z0-9!#$%&'*+.^_`|~-]+)[ \\t]*:[ \\t]*")
	headerScheme      = regexp.MustCompile(`(?i)^(?:basic|bearer|digest|token)[ \t]+`)
	shellCodeOption   = regexp.MustCompile(`^-[A-Za-z]*c[A-Za-z]*$`)
	openingQuote      = regexp.MustCompile(`^\$?["']`)
	headerCluster     = regexp.MustCompile(`^-[A-Za-z]*H`)
	// 構文を分解できない行（書きかけ・zsh だけの書き方・切り詰めた行）に使う。
	unparsedAssignment = regexp.MustCompile("(^|[\\s;&|({`])([A-Za-z_][A-Za-z0-9_]*\\+?=)((?:\\$?\"(?:\\\\.|[^\"\\\\])*(?:\"|$)|\\$?'[^']*(?:'|$)|\\\\.|[^\\s;&|()<>\"'\\\\])+)")
	unparsedHeader     = regexp.MustCompile(`(\s(?:-[A-Za-z]*H|--(?:proxy-)?header)[=\s]*)("(?:\\.|[^"\\])*(?:"|$)|'[^']*(?:'|$))`)
)

// 値を見せてよいヘッダー。送る中身の種類や操作を表し、認証には使わない。
var plainHeaders = map[string]bool{
	"accept": true, "accept-charset": true, "accept-encoding": true, "accept-language": true, "cache-control": true,
	"connection": true, "content-encoding": true, "content-language": true, "content-length": true, "content-type": true,
	"expect": true, "host": true, "if-modified-since": true, "if-none-match": true, "origin": true, "pragma": true,
	"range": true, "transfer-encoding": true, "user-agent": true, "x-github-api-version": true, "x-http-method-override": true,
}

// 名前=値 を引数で受け取り、環境や変数に入れるもの。値は、次の語を値に取る短いオプション。
var assigningCommands = map[string]string{
	"env": "uCSP", "sudo": "ugpCDhRrTtU", "doas": "uC", "export": "", "declare": "", "typeset": "", "readonly": "", "local": "",
}

// この行が動かす値か。隠すと、何が動くかを見落とす。
func codeVariable(name string) bool {
	for _, suffix := range []string{"_COMMAND", "EDITOR", "PAGER", "VISUAL", "LESSOPEN", "LESSCLOSE"} {
		if strings.HasSuffix(name, suffix) {
			return true
		}
	}
	return false
}

type writtenFinder struct {
	input Input
	line  string
	code  map[string]bool
	masks []writtenMask
}

// writtenMasks は、行へじかに書いた値のうち、見せてよいと分からない代入とヘッダー。
func (i Input) writtenMasks(line string) []writtenMask {
	if !strings.Contains(line, "=") && !strings.Contains(line, ":") {
		return nil
	}
	return i.writtenMasksAt(line, map[string]bool{}, writtenDepth)
}

func (i Input) writtenMasksAt(line string, code map[string]bool, depth int) []writtenMask {
	f := &writtenFinder{input: i, line: line, code: code}
	tree, err := parseWritten(line)
	if err != nil {
		f.unparsed()
		return f.masks
	}
	f.codeNames(tree, line, depth)
	syntax.Walk(tree, func(node syntax.Node) bool {
		switch n := node.(type) {
		case *syntax.Assign:
			f.assign(n)
		case *syntax.CallExpr:
			f.call(n, depth)
		}
		return true
	})
	return f.masks
}

func (f *writtenFinder) source(node syntax.Node) (int, int, string) {
	start, end := int(node.Pos().Offset()), int(node.End().Offset())
	return start, end, f.line[start:end]
}

func (f *writtenFinder) add(start, end int, safe string) {
	if text := f.line[start:end]; text != safe {
		f.masks = append(f.masks, writtenMask{start, end, text, safe})
	}
}

// codeNames は、コマンドの位置か、コードとして動かす文字列の先頭に使う変数の名前を集める。
func (f *writtenFinder) codeNames(tree syntax.Node, line string, depth int) {
	mark := func(node syntax.Node) {
		syntax.Walk(node, func(node syntax.Node) bool {
			if p, ok := node.(*syntax.ParamExp); ok && p.Param != nil {
				f.code[p.Param.Value] = true
			}
			return true
		})
	}
	syntax.Walk(tree, func(node syntax.Node) bool {
		switch n := node.(type) {
		case *syntax.CallExpr:
			if word := commandWord(n); word != nil {
				mark(word)
			}
			for _, word := range codeArgs(n) {
				start, end := int(word.Pos().Offset()), int(word.End().Offset())
				inner, quoted := quotedSource(line[start:end], word)
				if !quoted {
					mark(word)
				} else if depth > 0 {
					if nested, err := parseWritten(inner); err == nil {
						f.codeNames(nested, inner, depth-1)
					}
				}
			}
		case *syntax.BinaryCmd: // echo "$X" | sh
			if (n.Op == syntax.Pipe || n.Op == syntax.PipeAll) && readsCode(n.Y) {
				mark(n.X)
			}
		case *syntax.Stmt: // sh <<< "$X"
			if readsCode(n) {
				for _, r := range n.Redirs {
					if r.Op == syntax.WordHdoc {
						mark(r.Word)
					}
				}
			}
		}
		return true
	})
}

func parseWritten(line string) (*syntax.File, error) {
	return syntax.NewParser(syntax.Variant(syntax.LangBash)).Parse(strings.NewReader(line), "written values")
}

// commandWord は、env・sudo などの前置きを除いた、コマンドの名前の語。
func commandWord(call *syntax.CallExpr) *syntax.Word {
	for _, word := range call.Args {
		literal, known := literalWord(word)
		if !known {
			if len(word.Parts) > 0 {
				if lit, ok := word.Parts[0].(*syntax.Lit); ok && writtenAssignment.MatchString(lit.Value) {
					continue // env NAME="$X"
				}
			}
			return word
		}
		if !labelPrefixes[filepath.Base(literal)] && !strings.HasPrefix(literal, "-") && !strings.Contains(literal, "=") {
			return word
		}
	}
	return nil
}

// codeArgs は、コマンドとして動かす文字列を渡した引数。
func codeArgs(call *syntax.CallExpr) []*syntax.Word {
	for n, word := range call.Args {
		literal, _ := literalWord(word)
		rest := call.Args[n+1:]
		switch name := filepath.Base(literal); {
		case name == "eval" || name == "trap" || name == "ssh":
			return rest
		case shellNames[name]:
			for k, option := range rest {
				if text, _ := literalWord(option); shellCodeOption.MatchString(text) && k+1 < len(rest) {
					return rest[k+1 : k+2]
				}
			}
		}
	}
	return nil
}

// readsCode は、標準入力から読んだ文字列を動かすシェルか。
func readsCode(stmt *syntax.Stmt) bool {
	call, ok := stmt.Cmd.(*syntax.CallExpr)
	if !ok || len(codeArgs(call)) > 0 {
		return false
	}
	word := commandWord(call)
	if word == nil {
		return false
	}
	name, _ := literalWord(word)
	return shellNames[filepath.Base(name)]
}

// quotedSource は、引用符1組だけの語の中身。
func quotedSource(source string, word *syntax.Word) (string, bool) {
	if len(word.Parts) != 1 || len(source) < 2 || source[0] != '\'' && source[0] != '"' {
		return "", false
	}
	return source[1 : len(source)-1], true
}

func (f *writtenFinder) assign(a *syntax.Assign) {
	if a.Naked && a.Value != nil { // export "PIN=1" のように、名前ごと引用符に入れた形
		f.assignmentWord(a.Value)
		return
	}
	if a.Name == nil || f.shownName(a.Name.Value) {
		return
	}
	if a.Value != nil {
		if start, end, source := f.source(a.Value); !f.input.shownWritten(source) {
			f.addAssigned(int(a.Pos().Offset()), start, end)
		}
	}
	if a.Array != nil {
		for _, elem := range a.Array.Elems {
			if elem.Value == nil {
				continue
			}
			if start, end, source := f.source(elem.Value); !f.input.shownWritten(source) {
				f.add(start, end, "***")
			}
		}
	}
}

func (f *writtenFinder) addAssigned(from, start, end int) {
	f.add(from, end, f.line[from:start]+"***")
}

func (f *writtenFinder) shownName(name string) bool {
	return name == requestReasonEnvName(f.input) || f.code[name] || codeVariable(name)
}

// assignmentWord は、引数として書いた 名前=値 の1語。
func (f *writtenFinder) assignmentWord(word *syntax.Word) {
	start, end, source := f.source(word)
	m := writtenAssignment.FindStringSubmatch(source)
	if m == nil {
		return
	}
	name, _, _ := strings.Cut(strings.TrimRight(m[2], "+="), "[")
	if !f.shownName(name) {
		f.maskRest(start, end, m[1], len(m[0]))
	}
}

// maskRest は、語の at 文字目から後ろを、語を開いた引用符を残して伏せる。
func (f *writtenFinder) maskRest(start, end int, quote string, at int) {
	source := f.line[start:end]
	tail := ""
	if quote != "" {
		tail = quote[len(quote)-1:]
	}
	value := source[at:]
	// 引用符が途中で閉じる語は、残り全部を値とみなす。
	if inner := strings.TrimSuffix(value, tail); !strings.Contains(inner, tail) || tail == "" {
		if f.input.shownWritten(quote + inner + tail) {
			return
		}
	}
	f.add(start, end, source[:at]+"***"+tail)
}

func (f *writtenFinder) call(call *syntax.CallExpr, depth int) {
	assigns, skip, options := false, false, ""
	for n := 0; n < len(call.Args); n++ {
		word := call.Args[n]
		_, _, source := f.source(word)
		literal, known := literalWord(word)
		if short, ok := assigningCommands[filepath.Base(literal)]; known && ok {
			assigns, skip, options = true, false, short
			continue
		}
		switch {
		case skip:
			skip = false
		case assigns && writtenAssignment.MatchString(source):
			f.assignmentWord(word)
			continue
		case assigns && strings.HasPrefix(literal, "-"):
			skip = len(literal) == 2 && strings.Contains(options, literal[1:])
		default:
			assigns = false
		}
		if f.header(call.Args, n) {
			n++
		}
	}
	if depth == 0 {
		return
	}
	for _, word := range codeArgs(call) {
		start, end, source := f.source(word)
		if inner, ok := quotedSource(source, word); ok {
			safe := applyMasks(inner, f.input.writtenMasksAt(inner, f.code, depth-1))
			f.add(start, end, source[:1]+safe+source[len(source)-1:])
		}
	}
}

// header は、n 番目の語がヘッダーの指定なら伏せる。次の語が値だったときだけ true。
func (f *writtenFinder) header(args []*syntax.Word, n int) bool {
	start, end, source := f.source(args[n])
	if literal, _ := literalWord(args[n]); literal == "--header" || literal == "--proxy-header" || literal != "" && headerCluster.FindString(literal) == literal {
		if n+1 == len(args) {
			return false
		}
		start, end, _ = f.source(args[n+1])
		return f.headerValue(start, end, 0, "", args[n+1])
	}
	quote := openingQuote.FindString(source)
	body := source[len(quote):]
	for _, option := range []string{"--header=", "--proxy-header=", headerCluster.FindString(body)} {
		if option != "" && strings.HasPrefix(body, option) {
			f.headerValue(start, end, len(quote)+len(option), quote, nil)
			break
		}
	}
	return false
}

// headerValue は、語の from 文字目から始まる 名前: 値 の、値を伏せる。ヘッダーの形でなければ false。
func (f *writtenFinder) headerValue(start, end, from int, quote string, word *syntax.Word) bool {
	source := f.line[start+from : end]
	m := writtenHeader.FindStringSubmatch(source)
	if m == nil {
		// 名前の途中に引用符や \ がある書き方は、どこからが値か確かめられない。
		if word == nil {
			return false
		}
		literal, err := shellLiteral(&expand.Config{NoUnset: true}, word)
		if err != nil || !writtenHeader.MatchString(literal) {
			return false
		}
		f.add(start, end, "***")
		return true
	}
	if quote == "" {
		quote = m[1]
	}
	lines := strings.ContainsAny(source, "\r\n") || strings.HasPrefix(quote, "$") && strings.Contains(source, `\`)
	if plainHeaders[strings.ToLower(m[2])] && !lines {
		return true
	}
	at := len(m[0])
	at += len(headerScheme.FindString(source[at:]))
	f.maskRest(start, end, quote, from+at)
	return true
}

// unparsed は、構文を分解できない行を、形だけで伏せる。
func (f *writtenFinder) unparsed() {
	for _, m := range unparsedAssignment.FindAllStringSubmatchIndex(f.line, -1) {
		name := strings.TrimRight(f.line[m[4]:m[5]], "+=")
		if !f.shownName(name) && !f.input.shownWritten(f.line[m[6]:m[7]]) {
			f.addAssigned(m[4], m[6], m[7])
		}
	}
	for _, m := range unparsedHeader.FindAllStringSubmatchIndex(f.line, -1) {
		f.headerValue(m[4], m[5], 0, "", nil)
	}
}

// shownWritten は、じかに書いた値を見せてよいか。見せるのは、空・パス・ほかの変数を読むだけの値と、
// 中でコマンドを動かす値（隠すと、何が動くかを見落とす）。
func (i Input) shownWritten(source string) bool {
	if source == "" || source == "***" {
		return true
	}
	var words []*syntax.Word
	err := syntax.NewParser(syntax.Variant(syntax.LangBash)).Words(strings.NewReader(source), func(w *syntax.Word) bool {
		words = append(words, w)
		return true
	})
	if err != nil || len(words) != 1 {
		return false
	}
	runs, reads := false, true
	var text strings.Builder
	var parts func([]syntax.WordPart)
	parts = func(list []syntax.WordPart) {
		for _, part := range list {
			switch p := part.(type) {
			case *syntax.CmdSubst, *syntax.ProcSubst:
				runs = true
			case *syntax.ArithmExp:
				text.WriteByte(0)
			case *syntax.ParamExp:
				if p.Exp != nil || p.Repl != nil {
					reads = false // ${X:-値} は、値をじかに書いている
				}
				text.WriteByte(0)
			case *syntax.DblQuoted:
				parts(p.Parts)
			case *syntax.SglQuoted:
				if environmentReference.MatchString(p.Value) {
					text.WriteByte(0) // 伏せる前に変数の名前へ戻した値
				} else {
					text.WriteString(p.Value)
				}
			case *syntax.Lit:
				text.WriteString(p.Value)
			default:
				reads = false
			}
		}
	}
	parts(words[0].Parts)
	if runs {
		return true
	}
	value := text.String()
	if !reads {
		return false
	}
	if strings.Trim(value, "\x00") == "" {
		return true
	}
	for _, path := range strings.Split(value, ":") { // PATH のような : 区切り
		if path != "" && !i.writtenPath(path) {
			return false
		}
	}
	return true
}

// writtenPath は、最初の名前が実在するフォルダか、変数・~・.・.. で始まるパスか。
// / を含むだけの乱数は、パスとして扱わない。
func (i Input) writtenPath(path string) bool {
	first, _, nested := strings.Cut(strings.TrimPrefix(path, "/"), "/")
	switch {
	case first == "." || first == ".." || path == "/" || path == "~":
		return true
	case strings.HasPrefix(path, "/"):
		first = "/" + first
	case !nested:
		return path == "\x00"
	case first == "~" || first == "\x00":
		return true
	case !filepath.IsAbs(i.Cwd):
		return false
	default:
		first = filepath.Join(i.Cwd, first)
	}
	info, err := os.Stat(first)
	return err == nil && info.IsDir()
}

func applyMasks(line string, masks []writtenMask) string {
	sort.SliceStable(masks, func(a, b int) bool {
		if masks[a].start != masks[b].start {
			return masks[a].start < masks[b].start
		}
		return masks[a].end > masks[b].end
	})
	var out strings.Builder
	at := 0
	for _, m := range masks {
		if m.start < at {
			continue // 外側の伏せ字に入っている
		}
		out.WriteString(line[at:m.start])
		out.WriteString(m.safe)
		at = m.end
	}
	out.WriteString(line[at:])
	return out.String()
}

// hideWritten は、行全体と、行の一部を写した文から、じかに書いた値を伏せる。
func (i Input) hideWritten(text string, lines []string) string {
	var masks []writtenMask
	for _, line := range lines {
		found := i.writtenMasks(line)
		if len(found) == 0 {
			continue
		}
		text = strings.ReplaceAll(text, line, applyMasks(line, found))
		masks = append(masks, found...)
	}
	sort.SliceStable(masks, func(a, b int) bool { return len(masks[a].text) > len(masks[b].text) })
	for _, m := range masks {
		text = replaceWhole(text, m.text, m.safe)
	}
	return text
}

// replaceWhole は、前後に語が続かない所だけを置き換える（X=1 で MAX=1 や X=10 を書き換えない）。
func replaceWhole(text, old, safe string) string {
	wordByte := func(b byte) bool {
		return b == '_' || b >= '0' && b <= '9' || b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z'
	}
	var out strings.Builder
	for {
		at := strings.Index(text, old)
		if at < 0 || old == "" {
			out.WriteString(text)
			return out.String()
		}
		end := at + len(old)
		joined := at > 0 && wordByte(text[at-1]) && wordByte(old[0]) ||
			end < len(text) && wordByte(text[end]) && wordByte(old[len(old)-1])
		out.WriteString(text[:at])
		if joined {
			out.WriteString(old)
		} else {
			out.WriteString(safe)
		}
		text = text[end:]
	}
}

// writtenArgv は、語に分かれた引数の、伏せた写し。
func (i Input) writtenArgv(argv []string) []string {
	quoted := make([]string, len(argv))
	for n, arg := range argv {
		q, err := syntax.Quote(arg, syntax.LangBash)
		if err != nil {
			return argv
		}
		quoted[n] = q
	}
	line := strings.Join(quoted, " ")
	masks := i.writtenMasks(line)
	if len(masks) == 0 {
		return argv
	}
	safe := append([]string(nil), argv...)
	start := 0
	for n, q := range quoted {
		end := start + len(q)
		var local []writtenMask
		for _, m := range masks {
			if m.start >= start && m.end <= end {
				m.start, m.end = m.start-start, m.end-start
				local = append(local, m)
			}
		}
		if len(local) > 0 {
			if value, err := shellWord(applyMasks(q, local)); err == nil {
				safe[n] = value
			} else {
				safe[n] = "***"
			}
		}
		start = end + 1
	}
	return safe
}

func shellWord(source string) (string, error) {
	var value string
	var failed error
	err := syntax.NewParser(syntax.Variant(syntax.LangBash)).Words(strings.NewReader(source), func(w *syntax.Word) bool {
		value, failed = shellLiteral(&expand.Config{NoUnset: true}, w)
		return false
	})
	if err == nil {
		err = failed
	}
	return value, err
}
