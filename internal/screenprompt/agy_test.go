package screenprompt

import (
	"os"
	"strings"
	"testing"

	"github.com/kazuph/ikesu/internal/api"
)

func TestAgyQuestionObservedForm(t *testing.T) {
	data, err := os.ReadFile("testdata/agy-question.txt")
	if err != nil {
		t.Fatal(err)
	}
	screen := string(data)
	// The real layout has a blank row between the rule and question.
	p := Parse("agy", strings.Split(screen, "\n"))
	if p == nil {
		t.Fatal("question not detected")
	}
	if !p.AgyQuestion || p.Question != 1 || p.Total != 4 || p.Cursor != 0 || len(p.Params.Options) != 2 || p.Params.Options[0].Label != "(Recommended) Plain text" || !p.Params.AllowText || p.TextID != "3" {
		t.Fatalf("unexpected prompt: %+v", p)
	}
	next := Parse("agy", strings.Split(strings.Replace(screen, "Question 1/4:", "Question 2/4:", 1), "\n"))
	if next == nil || next.Signature() == p.Signature() {
		t.Fatal("question number must change identity")
	}
	for _, s := range []string{strings.Replace(screen, "esc Skip", "other", 1), strings.Replace(screen, "Question\n─", "Permission\n─", 1), strings.Replace(screen, "3. Write-in...", "3. Other", 1), strings.Replace(screen, "1. (Recommended)", "1. [ ] (Recommended)", 1), strings.Replace(screen, "enter Select", "space Toggle", 1)} {
		if Parse("agy", strings.Split(s, "\n")) != nil {
			t.Fatalf("accepted incomplete or unrelated screen: %s", s)
		}
	}
	withoutReview := strings.Replace(screen, " · ctrl+r Review", "", 1)
	if Parse("agy", strings.Split(withoutReview, "\n")) == nil {
		t.Fatal("question without Review was rejected")
	}
}

func TestAgyWriteInSelected(t *testing.T) {
	b, err := os.ReadFile("testdata/agy-question.txt")
	if err != nil {
		t.Fatal(err)
	}
	screen := strings.Replace(string(b), "> 1.", "  1.", 1)
	screen = strings.Replace(screen, "  3.", "> 3.", 1)
	screen = strings.Replace(screen, "enter Select", "enter Write-in", 1)
	p := Parse("agy", strings.Split(screen, "\n"))
	if p == nil || p.Cursor != 2 || p.TextID != "3" || !p.Params.AllowText {
		t.Fatalf("write-in: %+v", p)
	}
}

func TestAgyWriteInEditor(t *testing.T) {
	b, err := os.ReadFile("testdata/agy-question.txt")
	if err != nil {
		t.Fatal(err)
	}
	screen := strings.Replace(string(b), "> 1.", "  1.", 1)
	screen = strings.Replace(screen, "  3.", "> 3.", 1)
	screen = strings.Replace(screen, "↑/↓ Navigate · → Next · enter Select · esc Skip · ctrl+r Review", "Your answer:\n  custom answer\n\n\n\n  enter Submit · esc Back", 1)
	p := Parse("agy", strings.Split(screen, "\n"))
	if p == nil || !p.TextOpen || p.TextID != "3" {
		t.Fatalf("editor: %+v", p)
	}
	if Parse("agy", strings.Split(strings.Replace(screen, "enter Submit · esc Back", "Review", 1), "\n")) != nil {
		t.Fatal("accepted non-editor")
	}
	final := strings.Replace(screen, "Question 1/4:", "Question 4/4:", 1)
	final = strings.Replace(final, "enter Submit · esc Back", "enter Submit All · esc Back", 1)
	if p := Parse("agy", strings.Split(final, "\n")); p == nil || !p.TextOpen || p.Question != 4 {
		t.Fatalf("final editor: %+v", p)
	}
	if Parse("agy", strings.Split(strings.Replace(final, "Question 4/4:", "Question 1/4:", 1), "\n")) != nil {
		t.Fatal("accepted Submit All editor on a non-final question")
	}
}

func TestAgyFinalQuestionFooter(t *testing.T) {
	data, err := os.ReadFile("testdata/agy-question.txt")
	if err != nil {
		t.Fatal(err)
	}
	screen := strings.Replace(string(data), "Question 1/4:", "Question 4/4:", 1)
	for _, label := range []string{"Submit All", "Submit"} {
		final := strings.Replace(screen, "enter Select", "enter "+label, 1)
		if p := Parse("agy", strings.Split(final, "\n")); p == nil || p.Question != 4 {
			t.Fatalf("%s not parsed", label)
		}
	}
	for _, footer := range []string{"enter Select", "enter Submit All Extra", "enter Toggle"} {
		final := strings.Replace(screen, "enter Select", footer, 1)
		if Parse("agy", strings.Split(final, "\n")) != nil {
			t.Fatalf("accepted final footer %s", footer)
		}
	}
}

// agy 1.5.17 で1問だけ聞いた画面（2026-11-26 に実物から保存）。Next も Submit も無く、enter で答える。
func TestAgySingleQuestionObservedForm(t *testing.T) {
	data, err := os.ReadFile("testdata/agy-question-single.txt")
	if err != nil {
		t.Fatal(err)
	}
	screen := string(data)
	p := Parse("agy", strings.Split(screen, "\n"))
	if p == nil {
		t.Fatal("single question not detected")
	}
	if !p.AgyQuestion || p.Question != 1 || p.Total != 1 || p.Cursor != 0 || len(p.Params.Options) != 3 ||
		p.Params.Options[1].Label != "ラーメン" || p.TextID != "4" || p.Params.Title != "今日の夕飯はどれにする？" {
		t.Fatalf("unexpected prompt: %+v", p)
	}
	// The short footer belongs only to a lone question: in a longer set the last one shows Submit.
	if Parse("agy", strings.Split(strings.Replace(screen, "Question 1/1:", "Question 2/2:", 1), "\n")) != nil {
		t.Fatal("accepted the short footer on the last of several questions")
	}
	// On the Write-in row the last question of any set is answerable, the same as detection decides.
	for _, header := range []string{"Question 1/1:", "Question 2/2:"} {
		s := strings.Replace(screen, "Question 1/1:", header, 1)
		s = strings.Replace(strings.Replace(s, "> 1.", "  1.", 1), "  4. Write-in", "> 4. Write-in", 1)
		s = strings.Replace(s, "enter Select", "enter Write-in", 1)
		if p := Parse("agy", strings.Split(s, "\n")); p == nil || p.Cursor != 3 {
			t.Fatalf("%s on Write-in: %+v", header, p)
		}
	}
	if Parse("agy", strings.Split(strings.TrimRight(screen, "\n")+"\nGemini finished\n", "\n")) != nil {
		t.Fatal("old question kept after ordinary output")
	}
	for _, footer := range []string{"↑/↓ Navigate · → Next · enter Select · esc Skip", "↑/↓ Navigate · space Toggle · esc Skip", "↑/↓ Navigate · enter Select"} {
		if Parse("agy", strings.Split(strings.Replace(screen, "↑/↓ Navigate · enter Select · esc Skip", footer, 1), "\n")) != nil {
			t.Fatalf("accepted footer %q", footer)
		}
	}
}

func TestAgyRejectsStaleQuestionWithLaterScreen(t *testing.T) {
	b, err := os.ReadFile("testdata/agy-question.txt")
	if err != nil {
		t.Fatal(err)
	}
	for _, suffix := range []string{"Review\nSubmit", "────────\n>\n────────\n? for shortcuts", "Unknown screen", "esc to cancel   auto · Model · high"} {
		if Parse("agy", strings.Split(string(b)+"\n"+suffix, "\n")) != nil {
			t.Fatalf("accepted following screen %q", suffix)
		}
	}
	quota := "Gemini 5h 17% (2h50m) · wk 15% (6d16h) │ Claude/GPT 5h 0% (4h20m) · wk 0% (6d23h) │ Argon wk 0% (6d23h)"
	if Parse("agy", strings.Split(string(b)+"\n"+quota+"\n", "\n")) == nil {
		t.Fatal("observed quota rejected")
	}
}

func TestAgyWrappedQuestionAndOption(t *testing.T) {
	// Verbatim live S127 p8 capture where option 1 wrapped onto the next line at column 0.
	s127Wrapped := strings.Join([]string{
		"Question",
		"───────────────────────────────────────────────────────────────────────────────────────────────────────────────",
		"",
		"Question 1/1: Cloudflare API トークンの Turnstile / Access 作成権限不足（403）をどう対応しますか？",
		"",
		"> 1. (Recommended) Cloudflare Dashboard で API トークンに Turnstile: Edit / Access: Apps and Policies: Edit",
		"を付与したので再実行する",
		"  2. Cloudflare Dashboard で Turnstile ウィジェットと Access アプリを手動作成する（作成後に値を渡す）",
		"  3. 先にコード修正・D1設定・staging デプロイだけ進め、Turnstile / Access は後から設定する",
		"  4. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip · ctrl+r Review",
		"esc to cancel                                                        auto · Orchestrator · Gemini 4 Neon · high",
		"Gemini 5h 33% (10m) · wk 40% (2d23h) │ Claude/GPT 5h 0% (<1m) · wk 0% (<1m)",
	}, "\n")

	p := Parse("agy", strings.Split(s127Wrapped, "\n"))
	if p == nil {
		t.Fatal("wrapped S127 agy question was rejected")
	}
	if !p.AgyQuestion || p.Question != 1 || p.Total != 1 || p.Cursor != 0 || p.TextID != "4" || len(p.Params.Options) != 3 {
		t.Fatalf("unexpected wrapped prompt: %+v", p)
	}
	if !strings.Contains(p.Params.Options[0].Label, "Turnstile: Edit / Access: Apps and Policies: Edit") || !strings.Contains(p.Params.Options[0].Label, "を付与したので再実行する") {
		t.Fatalf("wrapped option 1 label = %q", p.Params.Options[0].Label)
	}

	wrappedTitle := strings.Join([]string{
		"Question",
		"─────────────────────────────────────────────────────────────",
		"",
		"Question 1/2: 長い質問文のタイトルが途中で折り返されて",
		"次の行に続いている場合はどうしますか？",
		"",
		"> 1. 案1",
		"  2. Write-in...",
		"",
		"  ↑/↓ Navigate · → Next · enter Select · esc Skip",
		"esc to cancel                     auto · Gemini 4 Neon · high",
	}, "\n")
	qt := Parse("agy", strings.Split(wrappedTitle, "\n"))
	if qt == nil || qt.Question != 1 || qt.Total != 2 || !strings.Contains(qt.Params.Title, "長い質問文のタイトルが途中で折り返されて次の行に続いている場合はどうしますか？") {
		t.Fatalf("wrapped title failed: %+v", qt)
	}

	// Blank line before stray text or stray text after Write-in must still be rejected.
	strayAfterBlank := strings.Replace(s127Wrapped, "\nを付与したので再実行する", "\n\nを付与したので再実行する", 1)
	if Parse("agy", strings.Split(strayAfterBlank, "\n")) != nil {
		t.Fatal("accepted stray line after blank line")
	}
	strayAfterWriteIn := strings.Replace(s127Wrapped, "  4. Write-in...", "  4. Write-in...\nstray", 1)
	if Parse("agy", strings.Split(strayAfterWriteIn, "\n")) != nil {
		t.Fatal("accepted stray line after Write-in")
	}

	multiPara := strings.Join([]string{
		"Question",
		"─────────────────────────────────────────────────────────────",
		"",
		"Question 1/1: どちらをアイコンに採用しますか？",
		"",
		"【経緯】Ghostty 風に制作しました。",
		"【推奨理由】視認性が高いためです。",
		"",
		"【選んだ後の結果】",
		"1) 新アイコン反映",
		"",
		"> 1. (Recommended) 新しいアイコン",
		"  2. 従来のアイコン",
		"  3. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip",
		"esc to cancel                         auto · Gemini 4 Neon",
	}, "\n")
	mp := Parse("agy", strings.Split(multiPara, "\n"))
	if mp == nil {
		t.Fatal("multi-paragraph agy question was rejected")
	}
	wantTitle := "どちらをアイコンに採用しますか？\n\n【経緯】Ghostty 風に制作しました。【推奨理由】視認性が高いためです。\n\n【選んだ後の結果】 1) 新アイコン反映"
	if mp.Params.Title != wantTitle {
		t.Fatalf("multi-paragraph title = %q, want %q", mp.Params.Title, wantTitle)
	}
}

func TestAgyClippedP5AndBodyBulletsAndWriteInStability(t *testing.T) {
	// 1. Live clipped p5 form (Question / ─── / Question 1/1: clipped off top, body contains 1..4 bullets).
	p5 := []string{
		"╭─ kazuph@Air-3 · ~/dotfiles · git master",
		"╰─ ❯ agy",
		"○ Thought for 59.3s (Standard hooks documentation recommends re...)",
		"- dotfiles / ~/.claude/settings.json には参照なし（2026-07 に削除済み）。",
		"",
		"【各選択肢の結果】",
		"1. 推奨: mimamorin-web の main から専用 worktree を切って",
		".claude/settings.json を修正する。",
		"2. 変更しない: ここで終了する。",
		"",
		"> 1. (Recommended) mimamorin-web に切り替えて、新 worktree で",
		`"$CLAUDE_PROJECT_DIR"/.claude/hooks/env-production-guard.py`,
		"に修正する（PR 用の独立修正）",
		"  2. 作業中 worktree 内の .claude/settings.json だけ直す",
		"  3. hook 定義を削除する",
		"  4. 調査のみで終了する",
		"  5. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip",
		"esc to cancel                          auto · Gemini 4 Neon · medium",
		"Gemini 5h 26% (1h22m) · wk 41% (5d19h)",
	}
	parsed := Parse("agy", p5)
	if parsed == nil {
		t.Fatal("clipped p5 prompt was not parsed")
	}
	if !parsed.Truncated || !parsed.AgyQuestion || !parsed.Params.AllowText || parsed.TextID != "5" || len(parsed.Params.Options) != 4 {
		t.Fatalf("unexpected clipped p5 prompt: %+v", parsed)
	}
	if !strings.HasPrefix(parsed.Params.Title, TruncatedNotice) {
		t.Fatalf("missing TruncatedNotice in title: %q", parsed.Params.Title)
	}
	if parsed.Params.Body == nil {
		t.Fatalf("expected full body in Params.Body for truncated p5 prompt")
	}
	if strings.Contains(*parsed.Params.Body, "Thought for 59.3s") {
		t.Fatalf("body leaked Thought history line: %q", *parsed.Params.Body)
	}
	if !strings.Contains(*parsed.Params.Body, "dotfiles / ~/.claude/settings.json") || !strings.Contains(*parsed.Params.Body, "1. 推奨:") {
		t.Fatalf("body lost visible body bullets: %q", *parsed.Params.Body)
	}
	if !strings.Contains(parsed.Params.Options[0].Label, "に修正する（PR 用の独立修正）") {
		t.Fatalf("wrapped option 1 incomplete: %q", parsed.Params.Options[0].Label)
	}

	// Verify FromDecision produces exact same Signature().
	decSig := FromDecision(api.Decision{
		Title:         parsed.Params.Title,
		Body:          parsed.Params.Body,
		QuestionLabel: parsed.Params.QuestionLabel,
		Options:       parsed.Params.Options,
		AllowText:     parsed.Params.AllowText,
		MultiSelect:   parsed.Params.MultiSelect,
		Origin:        &api.DecisionOrigin{Agent: "agy"},
	})
	if decSig != parsed.Signature() {
		t.Fatalf("FromDecision signature mismatch: got %s, want %s", decSig, parsed.Signature())
	}

	// 2. When Write-in... editor opens and clips 5 more top lines (and user types literal "Question" / "Your answer:"),
	// Signature() stays strict, while MatchesClippedAgyEdit confirms it belongs to the same question.
	editorText := strings.Join(p5[5:], "\n") // top lines scrolled off further!
	editorText = strings.Replace(editorText, "> 1. (Recommended)", "  1. (Recommended)", 1)
	editorText = strings.Replace(editorText, "  5. Write-in...", "> 5. Write-in...", 1)
	editorText = strings.Replace(editorText, "  ↑/↓ Navigate · enter Select · esc Skip", "Your answer:\n  Question\n  Your answer:\n  自由記述ドラフト\n\n  enter Submit · esc Back", 1)
	editorParsed := Parse("agy", strings.Split(editorText, "\n"))
	if editorParsed == nil || !editorParsed.TextOpen || editorParsed.TextID != "5" || editorParsed.Cursor != 4 {
		t.Fatalf("clipped editor screen failed: %+v", editorParsed)
	}
	if !strings.Contains(editorParsed.TextValue, "Question\n") || !strings.Contains(editorParsed.TextValue, "Your answer:\n") {
		t.Fatalf("editor dropped user lines containing Question / Your answer:: %q", editorParsed.TextValue)
	}
	if !parsed.MatchesClippedAgyEdit(editorParsed) {
		t.Fatalf("MatchesClippedAgyEdit rejected further-clipped same question")
	}

	// Different clipped question with identical options must have a different Signature() and fail MatchesClippedAgyEdit.
	otherClipped := append([]string(nil), p5...)
	otherClipped[6] = "1. 別案件の推奨: 全く違う質問内容です。"
	otherParsed := Parse("agy", otherClipped)
	if otherParsed == nil || otherParsed.Signature() == parsed.Signature() {
		t.Fatalf("different clipped questions collided in Signature()")
	}
	if otherParsed.MatchesClippedAgyEdit(editorParsed) {
		t.Fatalf("MatchesClippedAgyEdit accepted a different clipped question with identical options")
	}

	// Wrapped Thought continuation is excluded, while Japanese "● " body bullets are kept.
	withThoughtWrapAndBullets := []string{
		"○ Thought for 59.3s (Standard hooks documentation recommends",
		"reading the docs)",
		"● 重要な補足: これは質問本文の箇条書きです。",
		"",
		"> 1. 案A",
		"  2. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip",
		"esc to cancel                         auto · Gemini 4 Neon",
	}
	wtb := Parse("agy", withThoughtWrapAndBullets)
	if wtb == nil || wtb.Params.Body == nil || !strings.Contains(*wtb.Params.Body, "● 重要な補足") || strings.Contains(*wtb.Params.Body, "reading the docs") {
		t.Fatalf("thought continuation / bullet handling wrong: %+v", wtb)
	}

	// 3. Normal untruncated Question 1/1 with 1./2. body bullets above options keeps bullets in Title,
	// and transitions smoothly when editing clips the header off the top.
	withBullets := []string{
		"Question",
		"─────────────────────────────────────────────────────────────",
		"",
		"Question 1/1: どの進め方にしますか？",
		"",
		"【各選択肢の結果】",
		"1. 推奨: 案Aを採用",
		"2. 保留: 調査だけ実施",
		"",
		"> 1. (Recommended) 案A",
		"  2. 案B",
		"  3. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip",
		"esc to cancel                         auto · Gemini 4 Neon",
	}
	wb := Parse("agy", withBullets)
	if wb == nil || wb.Truncated || len(wb.Params.Options) != 2 || !strings.Contains(wb.Params.Title, "1. 推奨: 案Aを採用") {
		t.Fatalf("untruncated prompt with 1./2. body bullets failed: %+v", wb)
	}
	wbClippedText := strings.Join(withBullets[5:], "\n")
	wbClippedText = strings.Replace(wbClippedText, "> 1. (Recommended)", "  1. (Recommended)", 1)
	wbClippedText = strings.Replace(wbClippedText, "  3. Write-in...", "> 3. Write-in...", 1)
	wbClippedText = strings.Replace(wbClippedText, "  ↑/↓ Navigate · enter Select · esc Skip", "Your answer:\n  draft\n\n  enter Submit · esc Back", 1)
	wbClipped := Parse("agy", strings.Split(wbClippedText, "\n"))
	if wbClipped == nil || !wbClipped.Truncated || !wbClipped.TextOpen || !wb.MatchesClippedAgyEdit(wbClipped) {
		t.Fatalf("untruncated -> clipped editor transition failed: %+v", wbClipped)
	}
}

func TestAgyClippedSafetyAndMultiLineThought(t *testing.T) {
	// 1. Body-less clipped prompt fails closed in screenprompt.Parse (no signature collision).
	bodyless := []string{
		"○ Thought for 12.0s (completed summary)",
		"",
		"> 1. 案A",
		"  2. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip",
		"esc to cancel                         auto · Gemini 4 Neon",
	}
	if got := Parse("agy", bodyless); got != nil {
		t.Fatalf("body-less clipped prompt should fail closed, got %+v", got)
	}

	// 2. Multi-line wrapped Thought block (3+ lines) is fully stripped while visible body below it remains.
	threeLineThought := []string{
		"○ Thought for 59.3s (First wrapped thought line",
		"  second wrapped thought line",
		"  third closing thought line)",
		"質問の本文はここから始まります。",
		"",
		"> 1. 案A",
		"  2. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip",
		"esc to cancel                         auto · Gemini 4 Neon",
	}
	parsedThought := Parse("agy", threeLineThought)
	if parsedThought == nil {
		t.Fatalf("3-line wrapped thought prompt failed to parse")
	}
	thoughtBodyText := parsedThought.Params.Title
	if parsedThought.Params.Body != nil {
		thoughtBodyText += "\n" + *parsedThought.Params.Body
	}
	for _, leaked := range []string{"First wrapped", "second wrapped", "third closing"} {
		if strings.Contains(thoughtBodyText, leaked) {
			t.Fatalf("multi-line thought leaked %q into text: %q", leaked, thoughtBodyText)
		}
	}
	if !strings.Contains(thoughtBodyText, "質問の本文はここから始まります。") {
		t.Fatalf("body missing after multi-line thought: %q", thoughtBodyText)
	}

	// 3. MatchesClippedAgyEdit rejects empty currBody and non-final -> Submit All finality mismatch.
	orig1of2 := Parse("agy", []string{
		"Question",
		"─────────────────────────────────────────────────────────────",
		"",
		"Question 1/2: 最初の質問ですか？",
		"",
		"> 1. 案A",
		"  2. Write-in...",
		"",
		"  ↑/↓ Navigate · → Next · enter Select · esc Skip",
		"esc to cancel                         auto · Gemini 4 Neon",
	})
	if orig1of2 == nil || orig1of2.Question != 1 || orig1of2.Total != 2 {
		t.Fatalf("unexpected 1/2 prompt: %+v", orig1of2)
	}
	submitAllClipped := Parse("agy", []string{
		"最初の質問ですか？",
		"",
		"  1. 案A",
		"> 2. Write-in...",
		"",
		"Your answer:",
		"  draft",
		"",
		"  enter Submit All · esc Back",
		"esc to cancel                         auto · Gemini 4 Neon",
	})
	if submitAllClipped == nil {
		t.Fatalf("clipped Submit All editor failed to parse")
	}
	if orig1of2.MatchesClippedAgyEdit(submitAllClipped) {
		t.Fatalf("MatchesClippedAgyEdit accepted Submit All editor for Question 1/2")
	}

	emptyBodyEdit := &Prompt{
		AgyQuestion: true,
		Truncated:   true,
		TextOpen:    true,
		TextID:      "2",
		Params: api.DecisionCreateParams{
			AllowText: true,
			Title:     TruncatedNotice,
			Options:   orig1of2.Params.Options,
		},
	}
	if orig1of2.MatchesClippedAgyEdit(emptyBodyEdit) {
		t.Fatalf("MatchesClippedAgyEdit accepted empty currBody")
	}
}

func TestAgyQuestionHeaderWrappedToNextLine(t *testing.T) {
	screen := []string{
		"Question",
		"────────────────────────────────────────────────────────────────────────────────",
		"",
		"Question 1/1:",
		"リメイク脚本『一秒ぶんの雨』（全4P・16コマ）の内容をご確認いただき、進め方を教えてください。",
		"",
		"> 1. (Recommended) この脚本でOK！",
		"  2. 一部修正したい",
		"  3. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip · ctrl+r Review",
		"esc to cancel                                        auto · Gemini 4 Neon · high",
	}
	p := Parse("agy", screen)
	if p == nil {
		t.Fatal("wrapped Question 1/1: header not detected")
	}
	if !p.AgyQuestion || p.Question != 1 || p.Total != 1 || p.Cursor != 0 || len(p.Params.Options) != 2 || p.TextID != "3" {
		t.Fatalf("unexpected prompt: %+v", p)
	}
	if !strings.Contains(p.Params.Title, "リメイク脚本『一秒ぶんの雨』") {
		t.Fatalf("unexpected title: %q", p.Params.Title)
	}

	emptyTitle := []string{
		"Question",
		"────────────────────────────────────────────────────────────────────────────────",
		"",
		"Question 1/1:",
		"",
		"> 1. 案A",
		"  2. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip · ctrl+r Review",
		"esc to cancel                                        auto · Gemini 4 Neon · high",
	}
	if Parse("agy", emptyTitle) != nil {
		t.Fatal("accepted Question 1/1: with empty title")
	}
}
