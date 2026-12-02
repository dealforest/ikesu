package server

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/screenprompt"

	"github.com/kazuph/ikesu/internal/teststate"
)

func TestAgyQuestionPTYAnswerAndStale(t *testing.T) {
	teststate.Lock(t)
	s, pane, input := screenTerminal(t, "agy-question", "agy")
	scanScreen(s)
	d := screenRecord(t, s)
	if d.Origin == nil || d.Origin.Agent != "agy" || len(d.Options) != 2 {
		t.Fatalf("bad decision: %+v", d)
	}
	// A changed question must refuse input, even if its options are identical.
	paintScreen(pane, strings.Replace(screenDialog(t, "agy-question"), "Question 1/4:", "Question 2/4:", 1))
	if r := answerScreen(s, d, "1", nil); r.Err == nil {
		t.Fatal("stale answer accepted")
	}
	if b, _ := os.ReadFile(input); len(b) != 0 {
		t.Fatalf("stale answer wrote %q", b)
	}
	scanScreen(s)
	scanScreen(s)
	d = screenRecord(t, s)
	if r := answerScreen(s, d, "1", nil); r.Err != nil {
		t.Fatalf("answer: %+v", r.Err)
	}
	waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == "\r" })
}

func TestAgyEditorInputStopsOnChange(t *testing.T) {
	for _, stage := range []string{"text", "confirm"} {
		for _, cause := range []string{"question", "editor", "external input"} {
			t.Run(stage+"/"+cause, func(t *testing.T) {
				teststate.Lock(t)
				s, pane, input := screenTerminal(t, "agy-question", "agy")
				original := screenprompt.Parse("agy", strings.Split(screenDialog(t, "agy-question"), "\n"))
				s.app.Do(func() {
					if s.screenPrompts.watches == nil {
						s.screenPrompts.watches = map[int]*screenPromptWatch{}
					}
					s.screenPrompts.watches[1] = &screenPromptWatch{prompt: original, editingText: true, answerInputSequence: pane.ExternalInputSequence()}
				})
				editor := screenDialog(t, "agy-question")
				editor = strings.Replace(editor, "> 1.", "  1.", 1)
				editor = strings.Replace(editor, "  3.", "> 3.", 1)
				editor = strings.Replace(editor, "↑/↓ Navigate · → Next · enter Select · esc Skip · ctrl+r Review", "Your answer:\n  draft\n\n\n\n  enter Submit · esc Back", 1)
				if cause == "question" {
					editor = strings.Replace(editor, "Question 1/4:", "Question 2/4:", 1)
				}
				if cause == "editor" {
					editor = strings.Replace(editor, "enter Submit · esc Back", "Review", 1)
				}
				paintScreen(pane, editor)
				if cause == "external input" {
					pane.RecordExternalInput()
				}
				open := true
				data := "text"
				if stage == "confirm" {
					data = "\r"
				}
				expected := "draft"
				if stage == "text" {
					expected = ""
				}
				if err := s.screenInputCheckedPaste(1, original.Signature(), data, true, &open, nil, stage == "text", &expected); err == nil {
					t.Fatal("changed state accepted")
				}
				if b, _ := os.ReadFile(input); len(b) != 0 {
					t.Fatalf("unexpected input %q", b)
				}
			})
		}
	}
}

func TestAgyRejectsUnsafeWriteIn(t *testing.T) {
	for _, text := range []string{"", "escape\x1b[A", "return\r"} {
		t.Run(text, func(t *testing.T) {
			teststate.Lock(t)
			s, _, input := screenTerminal(t, "agy-question", "agy")
			scanScreen(s)
			d := screenRecord(t, s)
			if r := answerScreen(s, d, "", &text); r.Err == nil {
				t.Fatal("unsafe write-in accepted")
			}
			if b, _ := os.ReadFile(input); len(b) != 0 {
				t.Fatalf("unexpected input %q", b)
			}
		})
	}
	t.Run("text and option", func(t *testing.T) {
		teststate.Lock(t)
		s, _, input := screenTerminal(t, "agy-question", "agy")
		scanScreen(s)
		d := screenRecord(t, s)
		text := "custom"
		if r := answerScreen(s, d, "1", &text); r.Err == nil {
			t.Fatal("option and write-in accepted together")
		}
		if b, _ := os.ReadFile(input); len(b) != 0 {
			t.Fatalf("unexpected input %q", b)
		}
	})
}

func TestAgyPTYNavigatesThenEntersOnce(t *testing.T) {
	teststate.Lock(t)
	s, pane, input := screenTerminal(t, "agy-question", "agy")
	scanScreen(s)
	d := screenRecord(t, s)
	done := make(chan api.Response, 1)
	go func() { done <- answerScreen(s, d, "2", nil) }()
	waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == "\x1b[B" })
	picture := screenDialog(t, "agy-question")
	picture = strings.Replace(picture, "> 1.", "  1.", 1)
	picture = strings.Replace(picture, "  2.", "> 2.", 1)
	paintScreen(pane, picture)
	select {
	case r := <-done:
		if r.Err != nil {
			t.Fatalf("answer: %+v", r.Err)
		}
	case <-time.After(4 * time.Second):
		t.Fatal("delivery timed out")
	}
	waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == "\x1b[B\r" })
}

func TestAgyWriteInPTY(t *testing.T) {
	for _, tc := range []struct {
		name, text                                  string
		bracketed, interrupt, occupied, final, fail bool
	}{
		{"single", "custom answer", false, false, false, false, false},
		{"multiline paste", "first\nsecond", true, false, false, false, false},
		{"final multiline paste", "first\nsecond", true, false, false, true, false},
		{"multiline without paste", "first\nsecond", false, false, false, false, true},
		{"changed question", "custom answer", false, true, false, false, true},
		{"occupied editor", "custom answer", false, false, true, false, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			teststate.Lock(t)
			s, pane, input := screenTerminal(t, "agy-question", "agy")
			if tc.final {
				final := strings.Replace(screenDialog(t, "agy-question"), "Question 1/4:", "Question 4/4:", 1)
				final = strings.Replace(final, "enter Select", "enter Submit All", 1)
				paintScreen(pane, final)
			}
			scanScreen(s)
			d := screenRecord(t, s)
			text := tc.text
			done := make(chan api.Response, 1)
			go func() { done <- answerScreen(s, d, "", &text) }()
			picture := screenDialog(t, "agy-question")
			if tc.final {
				picture = strings.Replace(picture, "Question 1/4:", "Question 4/4:", 1)
				picture = strings.Replace(picture, "enter Select", "enter Submit All", 1)
			}
			waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == "\x1b[B" })
			picture = strings.Replace(picture, "> 1.", "  1.", 1)
			picture = strings.Replace(picture, "  2.", "> 2.", 1)
			paintScreen(pane, picture)
			waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == "\x1b[B\x1b[B" })
			picture = strings.Replace(picture, "> 2.", "  2.", 1)
			picture = strings.Replace(picture, "  3.", "> 3.", 1)
			picture = strings.Replace(picture, "enter Select", "enter Write-in", 1)
			if tc.final {
				picture = strings.Replace(picture, "enter Submit All", "enter Write-in", 1)
			}
			paintScreen(pane, picture)
			waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == "\x1b[B\x1b[B\r" })
			editor := strings.Replace(picture, "↑/↓ Navigate · → Next · enter Write-in · esc Skip · ctrl+r Review", "Your answer:\n\n\n\n\n  enter Submit · esc Back", 1)
			if tc.final {
				editor = strings.Replace(editor, "enter Submit · esc Back", "enter Submit All · esc Back", 1)
			}
			if tc.interrupt {
				editor = strings.Replace(editor, "Question 1/4:", "Question 2/4:", 1)
			}
			if tc.occupied {
				editor = strings.Replace(editor, "Your answer:", "Your answer:\n  existing draft", 1)
			}
			if tc.bracketed {
				editor = "\x1b[?2004h" + editor
			}
			paintScreen(pane, editor)
			if !tc.fail {
				prefix := "\x1b[B\x1b[B\r"
				if tc.bracketed {
					prefix += "\x1b[200~" + text + "\x1b[201~"
				} else {
					prefix += text
				}
				waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == prefix })
				paintScreen(pane, strings.Replace(editor, "Your answer:", "Your answer:\n  "+text, 1))
			}
			select {
			case r := <-done:
				if (r.Err != nil) != tc.fail {
					t.Fatalf("response: %+v", r.Err)
				}
			case <-time.After(4 * time.Second):
				t.Fatal("delivery timed out")
			}
			want := "\x1b[B\x1b[B\r"
			if !tc.fail {
				if tc.bracketed {
					want += "\x1b[200~" + text + "\x1b[201~\r"
				} else {
					want += text + "\r"
				}
				// The server enqueues Enter before returning; the PTY reader
				// can record it after the response arrives.
				waitPromptCondition(t, func() bool {
					b, _ := os.ReadFile(input)
					return len(b) >= len(want)
				})
			}
			b, _ := os.ReadFile(input)
			if string(b) != want {
				t.Fatalf("input %q, want %q", b, want)
			}
		})
	}
}

func TestAgyWriteInScrolledViewportPTY(t *testing.T) {
	const longMultiline = "Accessはあるし、添付の画面までは言った。\n今って、何かログインできるアカウントある？\n例えば、\nkazu.hommaと石井くんのデバイスたちは株式会社モノとして登録して\nkazuhiro.homma@monocorp.jp\nでログインできるようにしてほしいな？\n添付画像: /Users/kazuph/.local/state/ikesu/plugins/kazuph.mac-dialog-decisions/attachments/local/dec-4d89f455e0ed24e2625cf30f49bdfcd9/1.png"

	for _, tc := range []struct {
		name    string
		visible string
		fail    bool
	}{
		{"scrolled suffix submits", "625cf30f49bdfcd9/1.png", false},
		{"prefix only fails", "Accessはあるし", true},
		{"unrelated text fails", "different text", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			teststate.Lock(t)
			s, pane, input := screenTerminal(t, "agy-question", "agy")
			scanScreen(s)
			d := screenRecord(t, s)
			text := longMultiline
			done := make(chan api.Response, 1)
			go func() { done <- answerScreen(s, d, "", &text) }()

			picture := screenDialog(t, "agy-question")
			waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == "\x1b[B" })
			picture = strings.Replace(picture, "> 1.", "  1.", 1)
			picture = strings.Replace(picture, "  2.", "> 2.", 1)
			paintScreen(pane, picture)
			waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == "\x1b[B\x1b[B" })
			picture = strings.Replace(picture, "> 2.", "  2.", 1)
			picture = strings.Replace(picture, "  3.", "> 3.", 1)
			picture = strings.Replace(picture, "enter Select", "enter Write-in", 1)
			paintScreen(pane, picture)
			waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == "\x1b[B\x1b[B\r" })

			editor := "\x1b[?2004h" + strings.Replace(picture, "↑/↓ Navigate · → Next · enter Write-in · esc Skip · ctrl+r Review", "Your answer:\n\n\n\n\n  enter Submit · esc Back", 1)
			paintScreen(pane, editor)

			prefix := "\x1b[B\x1b[B\r\x1b[200~" + text + "\x1b[201~"
			waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == prefix })
			paintScreen(pane, strings.Replace(editor, "Your answer:", "Your answer:\n  "+tc.visible, 1))

			select {
			case r := <-done:
				if (r.Err != nil) != tc.fail {
					t.Fatalf("response: %+v", r.Err)
				}
			case <-time.After(5 * time.Second):
				t.Fatal("delivery timed out")
			}

			want := prefix
			if !tc.fail {
				want += "\r"
				waitPromptCondition(t, func() bool {
					b, _ := os.ReadFile(input)
					return len(b) >= len(want)
				})
			}
			b, _ := os.ReadFile(input)
			if string(b) != want {
				t.Fatalf("input %q, want %q", b, want)
			}
		})
	}
}

func TestAgyFinalQuestionPTYEntersOnlyOnce(t *testing.T) {
	teststate.Lock(t)
	s, pane, input := screenTerminal(t, "agy-question", "agy")
	picture := strings.Replace(screenDialog(t, "agy-question"), "Question 1/4:", "Question 4/4:", 1)
	picture = strings.Replace(picture, "enter Select", "enter Submit All", 1)
	paintScreen(pane, picture)
	scanScreen(s)
	d := screenRecord(t, s)
	if r := answerScreen(s, d, "1", nil); r.Err != nil {
		t.Fatalf("final answer: %+v", r.Err)
	}
	waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == "\r" })
}

func TestAgyStaleQuestionLaterScreenPTYNoInput(t *testing.T) {
	for _, suffix := range []string{"Review\nSubmit", "────────\n>\n────────\n? for shortcuts", "Unknown screen"} {
		t.Run(suffix, func(t *testing.T) {
			teststate.Lock(t)
			s, pane, input := screenTerminal(t, "agy-question", "agy")
			scanScreen(s)
			d := screenRecord(t, s)
			paintScreen(pane, screenDialog(t, "agy-question")+"\n"+suffix)
			if r := answerScreen(s, d, "1", nil); r.Err == nil {
				t.Fatal("stale answer accepted")
			}
			if b, _ := os.ReadFile(input); len(b) > 0 {
				t.Fatalf("unexpected input %q", b)
			}
		})
	}
}

func TestAgyForegroundOverridesStaleReportedClaudeAndCapturesTallQuestion(t *testing.T) {
	teststate.Lock(t)
	s := newTestServer(t, "screen")
	teststate.Setenv(t, "SHELL", "/bin/sh")
	dir := t.TempDir()
	agy := filepath.Join(dir, "agy")
	var tall []string
	tall = append(tall,
		"Question",
		"────────────────────────────────────────────",
		"",
		"Question 1/1: どちらを採用しますか？",
		"",
	)
	for n := 1; n <= 18; n++ {
		tall = append(tall, fmt.Sprintf("詳細行 %02d: 長文の質問ブロック", n))
	}
	tall = append(tall,
		"",
		"> 1. (Recommended) 案A",
		"  2. 案B",
		"  3. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip",
		"esc to cancel                 auto · Gemini 4 Neon",
	)
	script := "#!/bin/sh\n" +
		"printf '" + strings.Join(tall, "\\r\\n") + "\\r\\n'\n" +
		"read -r done\n"
	if err := os.WriteFile(agy, []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	pane, err := s.sup.SpawnWith(1, dir, 70, 12, nil, []string{agy})
	if err != nil {
		t.Fatal(err)
	}
	pane.SetAgent("claude")
	s.app.SetReportedSource(1, "claude", "working", "claude")
	s.initDecisionHub()
	s.app.SetQuitHook(s.stopDecisions)
	done := make(chan struct{})
	go func() { s.app.Run(); close(done) }()
	t.Cleanup(func() {
		_, _ = pane.WriteToPTY([]byte("\n"))
		s.app.Stop()
		<-done
		s.sup.KillAll()
		select {
		case <-pane.Exited():
		case <-time.After(5 * time.Second):
		}
		if s.store != nil {
			s.store.Close()
		}
	})
	waitPromptCondition(t, func() bool {
		pane.PollProcess()
		return pane.Snapshot().ForegroundAgent == "agy" && strings.Contains(pane.ScreenText(), "esc to cancel")
	})
	var infoAgent string
	s.app.Do(func() {
		if info, ok := s.paneInfo(1); ok && info.Agent != nil {
			infoAgent = *info.Agent
		}
	})
	if infoAgent != "agy" {
		t.Fatalf("paneInfo Agent = %q, want agy despite stale claude report", infoAgent)
	}
	waitPromptCondition(t, func() bool {
		var statusKey string
		s.app.Do(func() {
			statusKey = s.app.PaneStatusKey(1)
		})
		return statusKey == "blocked"
	})
	scanScreen(s)
	d := screenRecord(t, s)
	if d.Origin == nil || d.Origin.Agent != "agy" || len(d.Options) != 2 {
		t.Fatalf("expected captured agy decision from tall prompt, got: %+v", d)
	}
	if !strings.Contains(d.Title, "どちらを採用しますか？") {
		t.Fatalf("captured decision lost question header: %q", d.Title)
	}

	// Astra P2 #1: verify readScreenPrompt still captures a tall scrolled agy
	// question once Write-in opens and the footer switches to enter Submit · esc Back.
	var tallEditor []string
	tallEditor = append(tallEditor, tall[:len(tall)-6]...)
	tallEditor = append(tallEditor,
		"  1. (Recommended) 案A",
		"  2. 案B",
		"> 3. Write-in...",
		"Your answer:",
		"  自由入力の回答",
		"",
		"  enter Submit · esc Back",
		"esc to cancel                 auto · Gemini 4 Neon",
	)
	paintScreen(pane, strings.Join(tallEditor, "\n"))
	var capturedOK bool
	var capturedDebug string
	s.app.Do(func() {
		if w := s.screenPrompts.watches[1]; w != nil {
			w.editingText = true
		}
		p := s.readScreenPrompt(1)
		capturedOK = p != nil && p.AgyQuestion && p.TextOpen && strings.Contains(p.Params.Title, "どちらを採用しますか？")
		capturedDebug = fmt.Sprintf("%+v", p)
	})
	if !capturedOK {
		t.Fatalf("readScreenPrompt dropped tall write-in editor: %s", capturedDebug)
	}
}

func TestAgyClippedP5WriteInEndToEndPTY(t *testing.T) {
	teststate.Lock(t)
	s, pane, input := screenTerminal(t, "agy-question", "agy")
	clippedLines := []string{
		"○ Thought for 59.3s (Standard hooks check)",
		"- dotfiles / ~/.claude/settings.json には参照なし。",
		"",
		"1. 推奨: 案1",
		"2. 変更しない: 終了",
		"",
		"> 1. (Recommended) 案1",
		"  2. 案2",
		"  3. 案3",
		"  4. 案4",
		"  5. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip",
		"esc to cancel                          auto · Gemini 4 Neon · medium",
	}
	baseScreen := "\x1b[?2004h" + strings.Join(clippedLines, "\n")
	paintScreen(pane, baseScreen)
	scanScreen(s)
	d := screenRecord(t, s)
	if d.Origin == nil || d.Origin.Agent != "agy" || len(d.Options) != 4 || !d.AllowText {
		t.Fatalf("clipped p5 decision not captured cleanly: %+v", d)
	}
	if !strings.HasPrefix(d.Title, screenprompt.TruncatedNotice) || d.Body == nil || !strings.Contains(*d.Body, "1. 推奨: 案1") {
		t.Fatalf("unexpected clipped p5 decision title/body: title=%q body=%v", d.Title, d.Body)
	}

	reply := "自由記述テスト回答"
	done := make(chan api.Response, 1)
	go func() { done <- answerScreen(s, d, "", &reply) }()

	// Step through 4 down arrows to reach row 5 ("5. Write-in...").
	picture := baseScreen
	for step := 1; step <= 4; step++ {
		wantPrefix := strings.Repeat("\x1b[B", step)
		waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == wantPrefix })
		prev := fmt.Sprintf("> %d.", step)
		if step > 1 {
			prev = fmt.Sprintf("> %d.", step)
		}
		picture = strings.Replace(picture, prev, fmt.Sprintf("  %d.", step), 1)
		picture = strings.Replace(picture, fmt.Sprintf("  %d.", step+1), fmt.Sprintf("> %d.", step+1), 1)
		if step == 4 {
			picture = strings.Replace(picture, "enter Select", "enter Write-in", 1)
		}
		paintScreen(pane, picture)
	}

	// Expect Enter to open the Write-in editor.
	enterPrefix := strings.Repeat("\x1b[B", 4) + "\r"
	waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == enterPrefix })

	// Simulate Ink clipping 2 more top lines when "Your answer:" editor opens.
	editorLines := strings.Split(strings.TrimPrefix(picture, "\x1b[?2004h"), "\n")[2:]
	editor := "\x1b[?2004h" + strings.Replace(
		strings.Join(editorLines, "\n"),
		"↑/↓ Navigate · enter Write-in · esc Skip",
		"Your answer:\n\n\n\n\n  enter Submit · esc Back",
		1,
	)
	paintScreen(pane, editor)

	pastePrefix := enterPrefix + "\x1b[200~" + reply + "\x1b[201~"
	waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == pastePrefix })
	paintScreen(pane, strings.Replace(editor, "Your answer:", "Your answer:\n  "+reply, 1))

	select {
	case r := <-done:
		if r.Err != nil {
			t.Fatalf("clipped write-in answer failed: %+v", r.Err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("clipped write-in delivery timed out")
	}

	want := pastePrefix + "\r"
	waitPromptCondition(t, func() bool {
		b, _ := os.ReadFile(input)
		return string(b) == want
	})
}

func TestAgyUntruncatedBecomesClippedOnWriteInOpenPTY(t *testing.T) {
	teststate.Lock(t)
	s, pane, input := screenTerminal(t, "agy-question", "agy")
	initialLines := []string{
		"Question",
		"─────────────────────────────────────────────────────────────",
		"",
		"Question 1/1: どの進め方にしますか？",
		"",
		"1. 推奨: 案1",
		"2. 変更しない: 終了",
		"",
		"> 1. (Recommended) 案1",
		"  2. 案2",
		"  3. Write-in...",
		"",
		"  ↑/↓ Navigate · enter Select · esc Skip",
		"esc to cancel                          auto · Gemini 4 Neon · medium",
	}
	baseScreen := "\x1b[?2004h" + strings.Join(initialLines, "\n")
	paintScreen(pane, baseScreen)
	scanScreen(s)
	d := screenRecord(t, s)

	reply := "自由記述"
	done := make(chan api.Response, 1)
	go func() { done <- answerScreen(s, d, "", &reply) }()

	picture := baseScreen
	for step := 1; step <= 2; step++ {
		wantPrefix := strings.Repeat("\x1b[B", step)
		waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == wantPrefix })
		picture = strings.Replace(picture, fmt.Sprintf("> %d.", step), fmt.Sprintf("  %d.", step), 1)
		picture = strings.Replace(picture, fmt.Sprintf("  %d.", step+1), fmt.Sprintf("> %d.", step+1), 1)
		if step == 2 {
			picture = strings.Replace(picture, "enter Select", "enter Write-in", 1)
		}
		paintScreen(pane, picture)
	}

	enterPrefix := "\x1b[B\x1b[B\r"
	waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == enterPrefix })

	// Opening "Your answer:" pushes "Question / ─── / Question 1/1:" off the top of the screen.
	clippedEditorLines := strings.Split(strings.TrimPrefix(picture, "\x1b[?2004h"), "\n")[5:]
	editor := "\x1b[?2004h" + strings.Replace(
		strings.Join(clippedEditorLines, "\n"),
		"↑/↓ Navigate · enter Write-in · esc Skip",
		"Your answer:\n\n\n\n\n  enter Submit · esc Back",
		1,
	)
	paintScreen(pane, editor)

	pastePrefix := enterPrefix + "\x1b[200~" + reply + "\x1b[201~"
	waitPromptCondition(t, func() bool { b, _ := os.ReadFile(input); return string(b) == pastePrefix })
	paintScreen(pane, strings.Replace(editor, "Your answer:", "Your answer:\n  "+reply, 1))

	select {
	case r := <-done:
		if r.Err != nil {
			t.Fatalf("untruncated->clipped write-in answer failed: %+v", r.Err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("untruncated->clipped write-in delivery timed out")
	}

	want := pastePrefix + "\r"
	waitPromptCondition(t, func() bool {
		b, _ := os.ReadFile(input)
		return string(b) == want
	})
}
