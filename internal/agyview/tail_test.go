package agyview

import "testing"

// 2026-11-26 に実物の agy（1.5.17・1.5.18）のペインで見た、質問の下の行。
func TestTailAcceptsObservedStatusAndQuotaRows(t *testing.T) {
	const status = "esc to cancel                     auto · Gemini 4 Neon · high"
	for name, rows := range map[string][]string{
		"status only":          {status},
		"old quota with Argon": {status, "Gemini 5h 0% (1h) · wk 2% (6d) │ Claude/GPT 5h 0% (<1m) · wk 50% (2d) │ Argon wk 0% (6d)"},
		"quota without Argon":  {status, "Gemini 5h 3% (2h39m) · wk 6% (6d16h) │ Claude/GPT 5h 0% (<1m) · wk 50% (1d22h)"},
		"quota wrapped":        {status, "Gemini 5h 11% (<1m) · wk 3% (6d18h)", "Claude/GPT 5h 100% (<1m) · wk 50% (2d1h)"},
		"quota cut off":        {status, "Gemini 5h 19% (11m) · wk 6%", "Claude/GPT 5h 0% (<1m) · wk"},
		"quota not yet":        {status, "quota: --"},
		"cut after separator":  {status, "Gemini 5h 3% (2h33m) · wk 6% (6d16h) │"},
		"cut in next name":     {status, "Gemini 5h 3% (2h33m) · wk 6% (6d16h) │ Cl"},
		"cut at next name":     {status, "Gemini 5h 3% (2h33m) · wk 6% (6d16h) │ Claude/GPT"},
		"cut in next window":   {status, "Gemini 5h 3% (2h33m) · wk 6% (6d16h) │ Claude/GPT 5"},
		"status with tasks":    {"esc to cancel                  auto · Gemini 4 Neon · medium · 1 task(s) · /tasks", "Gemini 5h 2% (2h46m) · wk 5% (6d16h) │ Claude/GPT 5h 0% (<1m) · wk 50% (1d22h)"},
		"blank rows":           {"", status, "", "quota: --", ""},
		"status without mode":  {"esc to cancel                                       Gemini 4 Neon · high", "Gemini 5h 3% (2h36m) · wk 6% (6d16h) │ Claude/GPT 5h 0% (<1m) · wk 50% (1d22h)"},
		// 2026-12-15, p17: no reset time after a percentage that has none to show.
		"quota without reset times": {status, "Gemini 5h 77% (36m) · wk 35% (4d17h) │ Claude/GPT 5h 0% · wk 0%"},
		"quota all without reset":   {status, "Gemini 5h 0% · wk 0% │ Claude/GPT 5h 0% · wk 0% │ Argon wk 0%"},
	} {
		if !Tail(rows) {
			t.Errorf("%s: rejected %q", name, rows)
		}
	}
}

func TestTailRejectsOtherRows(t *testing.T) {
	const status = "esc to cancel                     auto · Gemini 4 Neon · high"
	for name, rows := range map[string][]string{
		"no status":           {"Gemini 5h 3% (2h39m) · wk 6% (6d16h)"},
		"answer text below":   {status, "答え: ラーメン"},
		"prompt below":        {status, "> next question"},
		"too many quota rows": {status, "quota: --", "quota: --", "quota: --", "quota: --"},
		"other status":        {"? for shortcuts                   auto · Gemini 4 Neon · high"},
		"quota then text":     {status, "Gemini 5h 3% (2h39m) · wk 6% (6d16h)", "Thinking..."},
		"model name output":   {status, "Gemini finished"},
		"bare model names":    {status, "Argon"},
		"model then words":    {status, "Claude/GPT says hello"},
		"cut part alone":      {status, "Claude/GPT 5"},
		"words after a part":  {status, "Gemini 5h 3% (2h33m) · wk 6% (6d16h) │ Claude/GPT says"},
	} {
		if Tail(rows) {
			t.Errorf("%s: accepted %q", name, rows)
		}
	}
}

func TestHasCancelTail(t *testing.T) {
	const status = "esc to cancel                                                        auto · Orchestrator · Gemini 4 Neon · high"
	const quota = "Gemini 5h 33% (11m) · wk 39% (2d23h) │ Claude/GPT 5h 0% (<1m) · wk 0% (<1m)"

	for name, rows := range map[string][]string{
		"prompt box with status and quota": {
			"──────────────────────────────────────────────────",
			">",
			"──────────────────────────────────────────────────",
			status,
			quota,
		},
		"prompt box with task panel and wrapped quota": {
			"──────────────────────────────────────────────────",
			">",
			"──────────────────────────────────────────────────",
			"  ● [16:18:52] npm run storybook running",
			"──────────────────────────────────────────────────",
			status,
			"Gemini 5h 11% (<1m) · wk 3% (6d18h)",
			"Claude/GPT 5h 100% (<1m) · wk 50% (2d1h)",
		},
		"bare esc to cancel without quota": {
			"──────────",
			">",
			"──────────",
			"esc to cancel",
		},
	} {
		if !HasCancelTail(rows) {
			t.Errorf("%s: rejected %q", name, rows)
		}
	}

	for name, rows := range map[string][]string{
		"idle prompt": {
			"──────────",
			">",
			"──────────",
			"? for shortcuts                    auto · Orchestrator",
		},
		"question prompt": {
			"Question",
			"─────────────────────────────────────────────────────────────",
			"Question 1/1: どれにする？",
			"> 1. A",
			"  ↑/↓ Navigate · enter Select · esc Skip",
			status,
			quota,
		},
		"ordinary text below status": {
			"──────────",
			">",
			"──────────",
			status,
			"Gemini finished",
		},
		"trailing rule with nothing below": {
			"──────────",
			">",
			"──────────",
			"",
		},
		"no horizontal rule": {
			status,
			quota,
		},
	} {
		if HasCancelTail(rows) {
			t.Errorf("%s: accepted %q", name, rows)
		}
	}
}

func TestHasCurrentFooterAndWriteInOptionBlockForClippedPrompt(t *testing.T) {
	clipped := []string{
		"1. 推奨: sample-webapp の main から専用 worktree を切って",
		".claude/settings.json を修正する。",
		"2. 調査のみで終了する。",
		"",
		"> 1. (Recommended) 案1を実行",
		"extra line",
		"  2. 案2を実行",
		"  3. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip",
		"esc to cancel                          auto · Gemini 4 Neon · medium",
	}
	start, ok := HasWriteInOptionBlock(clipped[:len(clipped)-2])
	if !ok || start != 4 {
		t.Fatalf("HasWriteInOptionBlock = (%d, %v), want (4, true)", start, ok)
	}
	if !HasCurrentFooter(clipped) {
		t.Fatal("HasCurrentFooter rejected clipped 1/1 prompt with Write-in block")
	}

	brokenHeader := append([]string{"Question", "────────────────────────────", "", "Permission: blocked"}, clipped[3:]...)
	if HasCurrentFooter(brokenHeader) {
		t.Fatal("HasCurrentFooter accepted broken Question/Permission header")
	}

	missingWriteIn := []string{
		"> 1. Only option",
		"  2. Second option",
		"  ↑/↓ Navigate · enter Select · esc Skip",
		"esc to cancel",
	}
	if HasCurrentFooter(missingWriteIn) {
		t.Fatal("HasCurrentFooter accepted clipped prompt without Write-in...")
	}
}

func TestTailQueuedStatusAndTopClippedOptions(t *testing.T) {
	queued := "Press ↑ to edit queued messages            auto · Gemini Neon · high"
	quota := "Gemini 5h 12% (1h) · wk 40% (6d) │ Claude/GPT 5h 0% · wk 0%"
	if !Tail([]string{queued, quota}) {
		t.Fatal("Tail rejected queued-messages status row")
	}
	if HasCancelTail([]string{"──────────", ">", "──────────", queued, quota}) {
		t.Fatal("HasCancelTail must not accept queued-messages status row")
	}

	topClipped := []string{
		"  3. Option C",
		"  4. Option D",
		"  5. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip",
		queued,
		quota,
	}
	optStart, firstID, total, ok := HasClippedWriteInOptionBlock(topClipped[:3])
	if !ok || optStart != 0 || firstID != 3 || total != 5 {
		t.Fatalf("HasClippedWriteInOptionBlock = (%d, %d, %d, %v), want (0, 3, 5, true)", optStart, firstID, total, ok)
	}
	if !HasCurrentFooter(topClipped) {
		t.Fatal("HasCurrentFooter rejected top-clipped options with queued-messages status row")
	}
	withProseAbove := append([]string{"unrelated line"}, topClipped...)
	if _, _, _, ok := HasClippedWriteInOptionBlock(withProseAbove[:4]); ok {
		t.Fatal("HasClippedWriteInOptionBlock accepted partial block with prose above row 0")
	}
}

func TestHasInputBox(t *testing.T) {
	const (
		rule        = "────────────────────────────────────────────────────────────"
		idleStatus  = "? for shortcuts                    auto · Gemini Neon · high"
		workStatus  = "esc to cancel                      auto · Gemini Neon · high"
		queueStatus = "Press ↑ to edit queued messages    auto · Gemini Neon · high"
		quota       = "Gemini 5h 6% (45m) · wk 76% (6d3h) │ Claude/GPT 5h 0% · wk 0%"
	)

	// True cases: idle, working, queued, with task panel, multiline draft, ultra-narrow 4-row pane.
	for name, lines := range map[string][]string{
		"idle": {
			"● Finished task.",
			rule,
			">",
			rule,
			idleStatus,
			quota,
		},
		"working": {
			"⠋ Working... 5s",
			rule,
			">",
			rule,
			workStatus,
			quota,
		},
		"queued": {
			rule,
			">",
			rule,
			queueStatus,
			quota,
		},
		"idle_with_tasks": {
			rule,
			">",
			rule,
			"  ● [16:18:52] npm run storybook running",
			"  ● [16:19:00] go test ./... running",
			rule,
			"? for shortcuts    auto · Gemini Neon · high · 2 task(s) · /tasks",
			quota,
		},
		"multiline_draft": {
			rule,
			"> 1行目の下書き",
			"  2行目の続き",
			"  3行目の続き",
			rule,
			idleStatus,
			quota,
		},
		"ultra_narrow_4rows_top_rule_clipped": {
			">",
			rule,
			idleStatus,
			quota,
		},
	} {
		if !HasInputBox(lines) {
			t.Errorf("%s: HasInputBox = false, want true", name)
		}
	}

	// False cases: ask questions, narrow queued question, clipped options, multi-select,
	// write-in editor, permission prompt, unreadable/empty, previous "> message" above question.
	for name, lines := range map[string][]string{
		"question_single": {
			"Question",
			rule,
			"Question 1/1: 今日の夕飯はどれにする？",
			"",
			"> 1. カレー",
			"  2. Write-in...",
			"  ↑/↓ Navigate · enter Select · esc Skip",
			workStatus,
		},
		"narrow_14rows_queued_question": {
			"Question 1/1: 進めてよいですか？",
			"",
			"> 1. はい",
			"  2. いいえ",
			"  3. Write-in...",
			"  ↑/↓ Navigate · enter Select · esc Skip",
			queueStatus,
			quota,
		},
		"top_clipped_options": {
			"  3. Option C",
			"  4. Write-in...",
			"  ↑/↓ Navigate · enter Select · esc Skip",
			workStatus,
		},
		"multi_select": {
			"Question",
			rule,
			"Question 1/1: 対象を選択",
			"> [ ] 1. Web",
			"  [ ] 2. API",
			"  ↑/↓ Navigate · space Toggle · enter Submit · esc Skip",
			workStatus,
		},
		"write_in_editor": {
			"Question",
			rule,
			"Question 1/1: 方針",
			"  1. A案",
			"> 2. Write-in...",
			"Your answer:",
			"  入力中",
			"enter Submit · esc Back",
			workStatus,
		},
		"permission_prompt": {
			"Requesting permission for: bash",
			rule,
			"Do you want to proceed?",
			"> 1. Allow once",
			"  2. Deny",
			workStatus,
		},
		"previous_prompt_above_question": {
			rule,
			"> 前の発言",
			rule,
			"Question",
			rule,
			"Question 1/1: 続行しますか？",
			"> 1. はい",
			"  2. Write-in...",
			"  ↑/↓ Navigate · enter Select · esc Skip",
			workStatus,
		},
		"previous_prompt_above_clipped_question": {
			rule,
			"> 前の発言",
			rule,
			"> 1. はい",
			"  2. Write-in...",
			"  ↑/↓ Navigate · enter Select · esc Skip",
			workStatus,
		},
		"plain_text_above_prompt_without_top_rule": {
			"some ordinary output",
			">",
			rule,
			idleStatus,
		},
		"unreadable_empty": {
			"",
			"",
		},
	} {
		if HasInputBox(lines) {
			t.Errorf("%s: HasInputBox = true, want false", name)
		}
	}
}
