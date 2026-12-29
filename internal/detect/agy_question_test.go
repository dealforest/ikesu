package detect

import (
	"os"
	"strings"
	"testing"
)

func TestAgyQuestionDetection(t *testing.T) {
	b, err := os.ReadFile("../screenprompt/testdata/agy-question.txt")
	if err != nil {
		t.Fatal(err)
	}
	screen := string(b)
	if d := Detect("agy", Input{Screen: screen}); d.State != Blocked || d.RuleID != "question_prompt" {
		t.Fatalf("question: %+v", d)
	}
	for _, s := range []string{strings.Replace(screen, "Question 1/4:", "Permission:", 1), strings.Replace(screen, "esc Skip", "", 1)} {
		if d := Detect("agy", Input{Screen: s}); d.RuleID == "question_prompt" {
			t.Fatalf("false question: %+v", d)
		}
	}
	if d := Detect("agy", Input{Screen: strings.Replace(screen, " · ctrl+r Review", "", 1)}); d.State != Blocked {
		t.Fatalf("question without Review: %+v", d)
	}
}

// 1問だけの質問（agy 1.5.17・1.5.18、2026-11-26 に実物で確認）は Next が無い。下に使用量の行が続いても待ちにする。
func TestAgySingleQuestionDetection(t *testing.T) {
	b, err := os.ReadFile("../screenprompt/testdata/agy-question-single.txt")
	if err != nil {
		t.Fatal(err)
	}
	screen := string(b)
	quota := "Gemini 5h 3% (2h31m) · wk 6% (6d16h) │ Claude/GPT 5h 0% (<1m) · wk 50% (1d22h)\n"
	// 2026-12-15 (p17): a percentage with nothing to reset shows no "(…)".
	bareQuota := "Gemini 5h 77% (36m) · wk 35% (4d17h) │ Claude/GPT 5h 0% · wk 0%\n"
	for name, s := range map[string]string{
		"plain":                      screen,
		"with quota":                 strings.TrimRight(screen, "\n") + "\n" + quota,
		"with quota lacking a reset": strings.TrimRight(screen, "\n") + "\n" + bareQuota,
	} {
		if d := Detect("agy", Input{Screen: s}); d.State != Blocked || d.RuleID != "question_prompt" {
			t.Fatalf("%s: %+v", name, d)
		}
	}
	if d := Detect("agy", Input{Screen: strings.Replace(screen, "esc Skip", "", 1)}); d.RuleID == "question_prompt" {
		t.Fatalf("false question: %+v", d)
	}
	// The short footer waits only under 1/1, the same rule the reader uses: 1/2 and 2/2 with it
	// are neither waiting nor answerable.
	for _, header := range []string{"Question 1/2:", "Question 2/2:"} {
		s := strings.Replace(screen, "Question 1/1:", header, 1)
		if d := Detect("agy", Input{Screen: s}); d.RuleID == "question_prompt" {
			t.Fatalf("%s with the short footer detected as waiting: %+v", header, d)
		}
	}
	// On the Write-in row the footer reads "enter Write-in · esc Skip" for the last question of any set:
	// detection and the reader agree on 1/1 and 2/2 (the reader's own check is in screenprompt).
	for _, header := range []string{"Question 1/1:", "Question 2/2:"} {
		s := strings.Replace(screen, "Question 1/1:", header, 1)
		s = strings.Replace(strings.Replace(s, "> 1.", "  1.", 1), "  4. Write-in", "> 4. Write-in", 1)
		s = strings.Replace(s, "enter Select", "enter Write-in", 1)
		if d := Detect("agy", Input{Screen: s}); d.State != Blocked || d.RuleID != "question_prompt" {
			t.Fatalf("%s on Write-in not waiting: %+v", header, d)
		}
	}
	// Ordinary output under the status row ends the question.
	if d := Detect("agy", Input{Screen: strings.TrimRight(screen, "\n") + "\nGemini finished\n"}); d.RuleID == "question_prompt" {
		t.Fatalf("old question kept after output: %+v", d)
	}
}

func TestAgyIdleAndActivePriority(t *testing.T) {
	idle := "──────────\n>\n──────────\n? for shortcuts                         auto · Gemini 4 Neon · medium\n"
	d := Detect("agy", Input{Screen: idle})
	if d.State != Idle || !d.VisibleIdle || d.RuleID != "idle_prompt" {
		t.Fatalf("idle: %+v", d)
	}
	for _, footer := range []string{"? for shortcuts · manual · Other Model · high", "? for shortcuts", "? for shortcuts · auto · Model\nquota 20%"} {
		screen := "──────────\n>\n──────────\n" + footer + "\n"
		if d := Detect("agy", Input{Screen: screen}); d.State != Idle || !d.VisibleIdle {
			t.Fatalf("alternate idle: %+v", d)
		}
	}
	for _, bad := range []string{strings.Replace(idle, ">\n", "> draft\n", 1), strings.Replace(idle, "? for shortcuts", "other", 1), strings.Replace(idle, "──────────\n>\n", "text\n>\n", 1)} {
		if d := Detect("agy", Input{Screen: bad}); d.VisibleIdle {
			t.Fatalf("false idle: %+v", d)
		}
	}
	if d := Detect("agy", Input{Screen: "Requesting permission for: command\nDo you want to proceed?\n" + idle}); d.State != Blocked {
		t.Fatalf("permission priority: %+v", d)
	}
	b, _ := os.ReadFile("../screenprompt/testdata/agy-question.txt")
	if d := Detect("agy", Input{Screen: idle + string(b)}); d.State != Blocked {
		t.Fatalf("question priority: %+v", d)
	}
}

func TestAgyBackgroundTasksLeavePromptIdle(t *testing.T) {
	// agy displays the task panel below the blank input box.
	prompt := "──────────\n>\n──────────\n"
	task := "  ● [16:18:52] npm run storybook running\n"
	footer := "──────────\n? for shortcuts    auto · Gemini 4 Neon · medium · 1 task(s) · /tasks\n"
	quota := "Gemini 5h 21% (<1m) · wk 17% (6d10h) │ Claude/GPT 5h 0% (<1m) · wk 0% (6d18h) │ Argon wk 0% (6d18h)\n"
	idle := prompt + task + footer + quota
	for _, screen := range []string{idle, prompt + strings.Repeat(task, 5) + strings.Replace(footer, "1 task(s)", "5 task(s)", 1)} {
		d := Detect("agy", Input{Screen: screen})
		if d.State != Idle || !d.VisibleIdle || d.VisibleWorking {
			t.Fatalf("background tasks with idle prompt: %+v", d)
		}
	}
	for _, screen := range []string{footer + quota, idle + "unknown screen\n", strings.Replace(idle, ">\n", "> unsent draft\n", 1)} {
		d := Detect("agy", Input{Screen: screen})
		if d.VisibleIdle || d.VisibleWorking {
			t.Fatalf("task footer alone must not signal a state: %+v", d)
		}
	}
	for _, tc := range []struct {
		prefix string
		state  State
	}{
		{"⣻  Working...\n", Working},
		{"Requesting permission for: command\nDo you want to proceed?\n", Blocked},
	} {
		if d := Detect("agy", Input{Screen: tc.prefix + idle}); d.State != tc.state {
			t.Fatalf("foreground priority: %+v", d)
		}
	}
}

func TestAgyFinalQuestionDetection(t *testing.T) {
	b, err := os.ReadFile("../screenprompt/testdata/agy-question.txt")
	if err != nil {
		t.Fatal(err)
	}
	for _, label := range []string{"Submit All", "Submit"} {
		screen := strings.Replace(strings.Replace(string(b), "Question 1/4:", "Question 4/4:", 1), "enter Select", "enter "+label, 1)
		if d := Detect("agy", Input{Screen: screen}); d.State != Blocked {
			t.Fatalf("%s: %+v", label, d)
		}
	}
}

func TestAgyOldQuestionDoesNotBlockNewScreen(t *testing.T) {
	b, err := os.ReadFile("../screenprompt/testdata/agy-question.txt")
	if err != nil {
		t.Fatal(err)
	}
	for _, suffix := range []string{"Review\nSubmit", "────────\n>\n────────\n? for shortcuts", "Unknown screen"} {
		if d := Detect("agy", Input{Screen: string(b) + "\n" + suffix}); d.RuleID == "question_prompt" {
			t.Fatalf("stale blocked: %+v", d)
		}
	}
}

func TestAgyWorkingDetection(t *testing.T) {
	const cancelFooter = "───────────────────────────────────────────────────────────────────────────────────────────────────────────────\n>\n───────────────────────────────────────────────────────────────────────────────────────────────────────────────\nesc to cancel                                                        auto · Orchestrator · Gemini 4 Neon · high\nGemini 5h 32% (12m) · wk 39% (2d23h) │ Claude/GPT 5h 0% (<1m) · wk 0% (<1m)\n"

	// 1. Live S127 captures (steps + thought summary, steps + Working..., steps + Running command... + checklist)
	s127ThoughtSummary := "● Ran 3 commands (cd /Users/sample/src... ×3)\n" +
		"● Explored 2 files (cloudflare-process-60r4Z2Zf.mjs, mailer.ts) (ctrl+o to expand)\n" +
		"⣯  ✓ 5/5 steps · Custom domain configuration on the target zone handles DNS and SSL provisioning automat... 17s\n" +
		cancelFooter
	s127StepsWorking := "● Explored 2 files (cloudflare-process-60r4Z2Zf.mjs, mailer.ts)\n" +
		"● Used ExitPlanMode (Created At: 2026-11-30T16:05:25+09:00) (ctrl+o to expand)\n" +
		"⣯  ✓ 5/5 steps · Working... 6s\n" +
		cancelFooter
	s127RunningChecklist := "● Ran (cd /Users/sample/src/github.com/example-org/sample-webapp/.worktree/feat/app-deploy-turnstile && rg...)\n" +
		"○ Running (cd /Users/sample/src/github.com/example-org/sample-webapp/.worktree/feat/b...) (ctrl+o to expand)\n" +
		"⣷  0/4 steps · Running command... 7s\n" +
		"  ⎿  ● Provision Cloudflare resources and env keys\n" +
		"     ○ Update Void config, secret sync, workflows\n" +
		"     ○ Deploy and verify app-stg.dev.test live\n" +
		"     ○ Commit, push PR 100, verify CI\n" +
		cancelFooter

	for name, screen := range map[string]string{
		"s127 thought summary":   s127ThoughtSummary,
		"s127 steps working":     s127StepsWorking,
		"s127 running checklist": s127RunningChecklist,
		"thought summary plain":  "⠋  Custom domain configuration on the target zone... 1m 12s\n" + cancelFooter,
	} {
		d := Detect("agy", Input{Screen: screen})
		if d.State != Working || !d.VisibleWorking || d.RuleID != "spinner_working" {
			t.Fatalf("%s: got %+v", name, d)
		}
	}

	// 2. active_prompt_working without any spinner line
	activeBare := "● Ran 3 commands\n" + cancelFooter
	activeDraft := "● Ran 3 commands\n" +
		"──────────\n> あとこれも確認して\n──────────\n" +
		"esc to cancel                                                        auto · Orchestrator · Gemini 4 Neon · high\n" +
		"Gemini 5h 32% (12m) · wk 39% (2d23h) │ Claude/GPT 5h 0% (<1m) · wk 0% (<1m)\n"
	activeWithTasks := "● Ran 3 commands\n" +
		"──────────\n>\n──────────\n" +
		"  ● [16:18:52] npm run storybook running\n" +
		"──────────\n" +
		"esc to cancel                  auto · Gemini 4 Neon · medium · 1 task(s) · /tasks\n" +
		"Gemini 5h 21% (<1m) · wk 17% (6d10h) │ Claude/GPT 5h 0% (<1m) · wk 0% (6d18h)\n"

	for name, screen := range map[string]string{
		"active bare prompt":  activeBare,
		"active queued draft": activeDraft,
		"active with tasks":   activeWithTasks,
	} {
		d := Detect("agy", Input{Screen: screen})
		if d.State != Working || !d.VisibleWorking || d.RuleID != "active_prompt_working" {
			t.Fatalf("%s: got %+v", name, d)
		}
	}

	// 3. Priority and false-positive guards
	idleWithBanner := " ┃ Press Shift+Tab to switch agent modes, or change\n" +
		" ┃ Agent Mode in /config.\n" +
		" ┃ esc to dismiss\n" +
		"──────────────────────────────────────────────────────\n" +
		"> Auto mode: edits & safe commands auto-approved (...\n" +
		"──────────────────────────────────────────────────────\n" +
		"? for shortcuts                    auto · Orchestrator\n" +
		"Gemini 5h 0% (4h59m) · wk 31% (3d5h)\n"
	if d := Detect("agy", Input{Screen: idleWithBanner}); d.State != Idle || d.VisibleWorking {
		t.Fatalf("idle with banner: got %+v", d)
	}

	multiSelectQuestion := "Question\n" +
		"─────────────────────────────────────────────────────────────\n\n" +
		"Question 1/1: Select targets\n\n" +
		"> [ ] 1. Web\n" +
		"  [ ] 2. API\n\n" +
		"  ↑/↓ Navigate · space Toggle · enter Submit · esc Skip\n" +
		"esc to cancel                     auto · Gemini 4 Neon · high\n"
	if d := Detect("agy", Input{Screen: multiSelectQuestion}); d.State == Working || d.VisibleWorking {
		t.Fatalf("multi-select question falsely working: %+v", d)
	}

	if d := Detect("agy", Input{Screen: "Requesting permission for: command\nDo you want to proceed?\n" + s127StepsWorking}); d.State != Blocked || d.RuleID != "permission_prompt" {
		t.Fatalf("permission priority over working: %+v", d)
	}

	for _, name := range []string{"../screenprompt/testdata/agy-question.txt", "../screenprompt/testdata/agy-question-single.txt"} {
		b, err := os.ReadFile(name)
		if err != nil {
			t.Fatal(err)
		}
		if d := Detect("agy", Input{Screen: string(b)}); d.State != Blocked || d.RuleID != "question_prompt" {
			t.Fatalf("%s: got %+v", name, d)
		}
	}

	if d := Detect("agy", Input{Screen: activeBare + "Gemini finished\n"}); d.State == Working || d.VisibleWorking {
		t.Fatalf("ordinary text below esc to cancel must not be working: %+v", d)
	}

	qb, err := os.ReadFile("../screenprompt/testdata/agy-question.txt")
	if err != nil {
		t.Fatal(err)
	}
	if d := Detect("agy", Input{Screen: string(qb) + "\n" + s127StepsWorking}); d.State != Working || !d.VisibleWorking {
		t.Fatalf("stale question followed by live working: %+v", d)
	}

	if d := Detect("agy", Input{Screen: "⣯  note about braille\n"}); d.State == Working || d.VisibleWorking {
		t.Fatalf("braille prose without working markers falsely working: %+v", d)
	}

	// 4. Resilient active_prompt_working & spinner_working edge cases:
	// - long (>5 line) queued draft in input box
	// - wrapped background task lines in narrow pane
	// - single space after "esc to cancel"
	// - localized spinner ending with "..."
	longQueuedDraft := "──────────\n> line1\nline2\nline3\nline4\nline5\nline6\nline7\n──────────\nesc to cancel auto · Gemini 4 Neon · medium\nGemini 5h 3% (3h28m) · wk 8% (5d20h)\nClaude/GPT 5h 0% (<1m) · wk 0% (<1m)\n"
	wrappedTaskPanel := "──────────\n>\n──────────\n  ● [13:08:26] ssh 100.64.100.100 \"cat << 'EOF' >\n    ~/models_work/bench.py\" running\n──────────\nesc to cancel · 1 task(s) · /tasks\nGemini 5h 3% (3h28m) · wk 8% (5d20h)\n"
	localizedSpinner := "⠋  コマンドを実行中...\n"
	for name, screen := range map[string]string{
		"long queued draft":  longQueuedDraft,
		"wrapped task panel": wrappedTaskPanel,
		"localized spinner":  localizedSpinner,
	} {
		if d := Detect("agy", Input{Screen: screen}); d.State != Working || !d.VisibleWorking {
			t.Fatalf("%s: expected Working (VisibleWorking=true), got %+v", name, d)
		}
	}

	// 5. Idle prompt with built-in Auto mode placeholder must set VisibleIdle=true
	// so stale working reports can expire cleanly.
	idlePlaceholder := "──────────────────────────────────────────────────────────────────────\n> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)\n──────────────────────────────────────────────────────────────────────\n? for shortcuts                          auto · Gemini 4 Neon · medium\n"
	if d := Detect("agy", Input{Screen: idlePlaceholder}); d.State != Idle || !d.VisibleIdle || d.RuleID != "idle_prompt" {
		t.Fatalf("idle placeholder: got %+v", d)
	}
}

func TestAgyClippedLiveP5QuestionDetection(t *testing.T) {
	// Verbatim structure from live pane p5 (agy 1.5.22) where Ink clipped "Question / ─── / Question 1/1:" off the top.
	lines := []string{
		"╭─ sample@Mac-3 · ~/dotfiles · git master",
		"╰─ ❯ agy",
		"○ Thought for 59.3s (Standard hooks documentation recommends re...)",
		"- dotfiles / ~/.claude/settings.json には参照なし（2026-07 に削除済み）。",
		"",
		"【各選択肢の結果】",
		"1. 推奨: sample-webapp の main から専用 worktree を切って .claude/settings.json を修正。",
		"2. 作業中 worktree 修正: feat/app-device-setup 内の .claude/settings.json を直接修正。",
		"3. 削除: sample-webapp の .claude/settings.json から該当 hook 定義を外す。",
		"4. 変更しない: ここで終了する。",
		"",
		`> 1. (Recommended) sample-webapp に切り替えて、新 worktree で`,
		`"$CLAUDE_PROJECT_DIR"/.claude/hooks/env-production-guard.py`,
		"に修正する（PR 用の独立修正）",
		`  2. sample-webapp の作業中 worktree（feat/app-device-setup）内の`,
		`.claude/settings.json だけ今すぐ "$CLAUDE_PROJECT_DIR" 参照に直す`,
		"  3. env-production-guard hook は不要なので sample-webapp から設定・スクリプトを削除する",
		"  4. 調査のみで終了する（変更しない）",
		"  5. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip",
		"esc to cancel                          auto · Gemini 4 Neon · medium",
		"Gemini 5h 26% (1h22m) · wk 41% (5d19h)",
		"Claude/GPT 5h 0% (<1m) · wk 0% (<1m)",
	}
	full := strings.Join(lines, "\n") + "\n"
	if d := Detect("agy", Input{Screen: full}); d.State != Blocked || d.RuleID != "question_prompt" {
		t.Fatalf("clipped p5 full: %+v", d)
	}
	visibleOnly := strings.Join(lines[3:], "\n") + "\n"
	if d := Detect("agy", Input{Screen: visibleOnly}); d.State != Blocked || d.RuleID != "question_prompt" {
		t.Fatalf("clipped p5 visible-only: %+v", d)
	}
}

func TestAgyQueuedStatusAndTopClippedOptionsDetection(t *testing.T) {
	// Narrow 14-row pane with queued-messages status row and options 1..2 clipped off the top.
	narrowQueued := strings.Join([]string{
		"  3. オプション3を実行する",
		"  4. オプション4を実行する",
		"  5. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip",
		"Press ↑ to edit queued messages            auto · Gemini Neon · high",
		"Gemini 5h 12% (1h) · wk 40% (6d) │ Claude/GPT 5h 0% · wk 0%",
	}, "\n") + "\n"
	if d := Detect("agy", Input{Screen: narrowQueued}); d.State != Blocked || d.RuleID != "question_prompt" {
		t.Fatalf("narrow queued top-clipped options: got %+v", d)
	}

	// Complete question with queued-messages status row (14-row narrow pane).
	b, err := os.ReadFile("../screenprompt/testdata/agy-question-single.txt")
	if err != nil {
		t.Fatal(err)
	}
	queuedFull := strings.Replace(string(b), "esc to cancel", "Press ↑ to edit queued messages", 1)
	if d := Detect("agy", Input{Screen: queuedFull}); d.State != Blocked || d.RuleID != "question_prompt" {
		t.Fatalf("question with queued status row: got %+v", d)
	}

	// HasCancelTail (active_prompt_working) MUST NOT treat queued-messages status row as working.
	queuedInputBox := "──────────\n>\n──────────\nPress ↑ to edit queued messages            auto · Gemini Neon · high\n"
	if d := Detect("agy", Input{Screen: queuedInputBox}); d.RuleID == "active_prompt_working" {
		t.Fatalf("queued status must not trigger active_prompt_working: got %+v", d)
	}
}
