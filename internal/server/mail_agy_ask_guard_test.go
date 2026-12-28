package server

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/dispatch"
	"github.com/kazuph/ikesu/internal/runtime"
	"github.com/kazuph/ikesu/internal/teststate"
)

func spawnCapturedAgentMailPane(t *testing.T, s *Server, agent string, cols, rows int) (*runtime.Pane, string) {
	t.Helper()
	dir := t.TempDir()
	capPath := filepath.Join(dir, "pty.cap")
	link := agentLink(t, agent, "/bin/cat")
	p, err := s.sup.SpawnWith(1, dir, cols, rows, nil, []string{"/bin/sh", "-c", `stty raw -echo; exec "$1" > "$2"`, "cap", link, capPath})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		s.sup.KillAll()
		select {
		case <-p.Exited():
		case <-time.After(5 * time.Second):
		}
	})
	waitForegroundAgent(t, p, agent)
	s.sup.RestoreMailInputTimes(map[int]int64{1: 1})
	return p, capPath
}

func readFileSizeZero(t *testing.T, path string) {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil && !os.IsNotExist(err) {
		t.Fatalf("read %s: %v", path, err)
	}
	if len(b) != 0 {
		t.Fatalf("expected 0 bytes written to PTY, got %d bytes: %q", len(b), b)
	}
}

func TestAgyMailHoldsDuringAskAndDeliversAfterInputBoxReturns(t *testing.T) {
	const (
		rule        = "────────────────────────────────────────────────────────────"
		idleStatus  = "? for shortcuts                    auto · Gemini Neon · high"
		workStatus  = "esc to cancel                      auto · Gemini Neon · high"
		queueStatus = "Press ↑ to edit queued messages    auto · Gemini Neon · high"
		quota       = "Gemini 5h 6% (45m) · wk 76% (6d3h) │ Claude/GPT 5h 0% · wk 0%"
	)
	idleInputBox := strings.Join([]string{
		"● 完了しました。",
		rule,
		">",
		rule,
		idleStatus,
		quota,
	}, "\n")

	// 1. Real question screens (2 testdata fixtures, narrow 14-row + queued status,
	//    top-clipped options, multi-select, write-in editor) hold BOTH regular mail
	//    and job notices at 0 bytes even when reported status is working or idle.
	t.Run("holds_regular_and_job_mail_with_zero_bytes_on_all_ask_screens", func(t *testing.T) {
		qMulti, err := os.ReadFile("../screenprompt/testdata/agy-question.txt")
		if err != nil {
			t.Fatal(err)
		}
		qSingle, err := os.ReadFile("../screenprompt/testdata/agy-question-single.txt")
		if err != nil {
			t.Fatal(err)
		}
		screens := []struct {
			name   string
			rows   int
			screen string
		}{
			{name: "testdata_agy_question", rows: 24, screen: string(qMulti)},
			{name: "testdata_agy_question_single", rows: 24, screen: string(qSingle)},
			{
				name: "narrow_14rows_queued_status",
				rows: 14,
				screen: strings.Join([]string{
					"Question 1/1: 進めてよいですか？",
					"",
					"> 1. はい",
					"  2. いいえ",
					"  3. Write-in...",
					"",
					"  ↑/↓ Navigate · enter Select · esc Skip",
					queueStatus,
					quota,
				}, "\n"),
			},
			{
				name: "top_clipped_options",
				rows: 14,
				screen: strings.Join([]string{
					"  3. Option C",
					"  4. Option D",
					"  5. Write-in...",
					"",
					"  ↑/↓ Navigate · enter Select · esc Skip",
					workStatus,
				}, "\n"),
			},
			{
				name: "multi_select",
				rows: 24,
				screen: strings.Join([]string{
					"Question",
					rule,
					"Question 1/1: 対象を選択",
					"",
					"> [ ] 1. Web",
					"  [ ] 2. API",
					"",
					"  ↑/↓ Navigate · space Toggle · enter Submit · esc Skip",
					workStatus,
				}, "\n"),
			},
			{
				name: "write_in_editor",
				rows: 24,
				screen: strings.Join([]string{
					"Question",
					rule,
					"Question 1/1: 方針",
					"",
					"  1. A案",
					"> 2. Write-in...",
					"Your answer:",
					"  入力中の回答",
					"enter Submit · esc Back",
					workStatus,
				}, "\n"),
			},
			{
				// Test 3: previous "> 前の発言" with rules above a question must not be mistaken for input box.
				name: "previous_prompt_above_question",
				rows: 24,
				screen: strings.Join([]string{
					rule,
					"> 前の発言",
					rule,
					"Question",
					rule,
					"Question 1/1: 続行しますか？",
					"",
					"> 1. はい",
					"  2. いいえ",
					"  3. Write-in...",
					"",
					"  ↑/↓ Navigate · enter Select · esc Skip",
					workStatus,
				}, "\n"),
			},
		}

		for _, tc := range screens {
			for _, reportedStatus := range []string{"working", "idle"} {
				t.Run(tc.name+"_reported_"+reportedStatus, func(t *testing.T) {
					teststate.Lock(t)
					teststate.Setenv(t, dispatch.DBPathEnvVar, filepath.Join(t.TempDir(), "mail.db"))
					s := newTestServer(t, "agy-hold-"+tc.name)
					s.mailCh = make(chan mailWrite, 4)
					s.mailInFlight = map[int64]bool{}
					s.jobInFlight = map[string]bool{}
					p, capPath := spawnCapturedAgentMailPane(t, s, "agy", 100, tc.rows)
					s.app.SetReported(1, "agy", reportedStatus)
					paintScreen(p, tc.screen)

					if written, err := s.deliverMailWrite(mailWrite{
						pane:    1,
						owner:   p,
						payload: []byte("regular-mail-body\r"),
						msgID:   101,
					}); written || !errors.Is(err, runtime.ErrMailInputActive) {
						t.Fatalf("regular mail = (%v, %v), want (false, ErrMailInputActive)", written, err)
					}
					if written, err := s.deliverMailWrite(mailWrite{
						pane:    1,
						owner:   p,
						payload: []byte("[ikesu run] exit=0\r"),
						msgIDs:  []int64{201},
						room:    dispatch.JobsRoom,
						toAgent: "p1",
					}); written || !errors.Is(err, runtime.ErrMailInputActive) {
						t.Fatalf("job notice = (%v, %v), want (false, ErrMailInputActive)", written, err)
					}
					readFileSizeZero(t, capPath)
				})
			}
		}
	})

	// 2. When the question clears (including via Esc while transcript still has an
	//    unanswered ask_question) and the input box returns, queued messages deliver
	//    once in exact order.
	t.Run("delivers_queued_mail_once_in_order_after_esc_and_input_box_returns", func(t *testing.T) {
		teststate.Lock(t)
		home := t.TempDir()
		t.Setenv("HOME", home)
		teststate.Setenv(t, dispatch.DBPathEnvVar, filepath.Join(t.TempDir(), "mail.db"))

		// Leave an unanswered ask_question in the transcript to prove Esc cancellation
		// still delivers once the input box returns.
		writeServerAgyTranscript(t, home, "11111111-2222-3333-4444-555555555555", []string{
			agyTranscriptAskJSON(t, 10, []map[string]any{
				{"question": "続行しますか？", "options": []string{"はい", "いいえ"}, "is_multi_select": false},
			}),
		})

		s := newTestServer(t, "agy-queue-order")
		s.mailCh = make(chan mailWrite, 8)
		s.mailInFlight = map[int64]bool{}
		s.jobInFlight = map[string]bool{}
		p, capPath := spawnCapturedAgentMailPane(t, s, "agy", 100, 24)
		store, err := s.db()
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = store.Close() })

		appDone := make(chan struct{})
		go func() { defer close(appDone); s.app.Run() }()
		workerDone := make(chan struct{})
		go func() { defer close(workerDone); s.mailWorker() }()
		t.Cleanup(func() {
			close(s.mailCh)
			<-workerDone
			s.app.Stop()
			<-appDone
		})

		s.app.Do(func() { s.app.SetReported(1, "agy", "working") })
		qSingle, err := os.ReadFile("../screenprompt/testdata/agy-question-single.txt")
		if err != nil {
			t.Fatal(err)
		}
		paintScreen(p, string(qSingle))

		gen := s.app.State().PaneGeneration(1)
		m1, err := store.InsertPaneMessage("default", "", "boss", "p1", "FIRST_MSG", nil, false, gen)
		if err != nil {
			t.Fatal(err)
		}
		m2, err := store.InsertPaneMessage("default", "", "boss", "p1", "SECOND_MSG", nil, false, gen)
		if err != nil {
			t.Fatal(err)
		}
		s.mailMu.Lock()
		s.mailInFlight[m1.ID] = true
		s.mailInFlight[m2.ID] = true
		s.mailMu.Unlock()
		s.mailCh <- mailWrite{pane: 1, owner: p, payload: []byte("FIRST_MSG\r"), msgID: m1.ID}
		s.mailCh <- mailWrite{pane: 1, owner: p, payload: []byte("SECOND_MSG\r"), msgID: m2.ID}

		// Wait across at least one mailWorker retry cycle (jobActiveRefresh = 1s)
		// while the ask screen stays visible: PTY must remain 0 bytes.
		time.Sleep(jobActiveRefresh + 300*time.Millisecond)
		readFileSizeZero(t, capPath)

		// Simulate Esc closing the question and the input box returning (idle).
		paintScreen(p, idleInputBox)
		s.app.Do(func() { s.app.SetReported(1, "agy", "idle") })

		waitPromptCondition(t, func() bool {
			b, _ := os.ReadFile(capPath)
			return strings.Contains(string(b), "FIRST_MSG\r") && strings.Contains(string(b), "SECOND_MSG\r")
		})
		// Wait across another retry cycle to ensure neither message is delivered twice.
		time.Sleep(jobActiveRefresh + 300*time.Millisecond)
		gotBytes, err := os.ReadFile(capPath)
		if err != nil {
			t.Fatal(err)
		}
		got := string(gotBytes)
		want := "FIRST_MSG\rSECOND_MSG\r"
		if got != want {
			t.Fatalf("PTY bytes = %q, want exact single ordered delivery %q", got, want)
		}
		waitPromptCondition(t, func() bool {
			pending, err := store.PendingForAgentCreationOrder("p1")
			return err == nil && len(pending) == 0
		})
	})

	// 4. Idle, working, queued-messages, task-panel, and multiline-draft screens all deliver.
	t.Run("delivers_on_idle_working_queued_tasks_and_multiline_draft", func(t *testing.T) {
		cases := []struct {
			name   string
			screen string
		}{
			{
				name:   "idle",
				screen: idleInputBox,
			},
			{
				name: "working",
				screen: strings.Join([]string{
					"⠋ Working... 5s",
					rule,
					">",
					rule,
					workStatus,
					quota,
				}, "\n"),
			},
			{
				name: "queued_messages",
				screen: strings.Join([]string{
					rule,
					">",
					rule,
					queueStatus,
					quota,
				}, "\n"),
			},
			{
				name: "with_task_panel",
				screen: strings.Join([]string{
					rule,
					">",
					rule,
					"  ● [16:18:52] npm run storybook running",
					rule,
					"? for shortcuts    auto · Gemini Neon · high · 1 task(s) · /tasks",
					quota,
				}, "\n"),
			},
			{
				name: "multiline_draft",
				screen: strings.Join([]string{
					rule,
					"> 1行目の下書き",
					"  2行目の続き",
					"  3行目の続き",
					rule,
					idleStatus,
					quota,
				}, "\n"),
			},
		}

		for idx, tc := range cases {
			t.Run(tc.name, func(t *testing.T) {
				teststate.Lock(t)
				teststate.Setenv(t, dispatch.DBPathEnvVar, filepath.Join(t.TempDir(), "mail.db"))
				s := newTestServer(t, "agy-send-"+tc.name)
				s.mailCh = make(chan mailWrite, 4)
				s.mailInFlight = map[int64]bool{}
				s.jobInFlight = map[string]bool{}
				p, capPath := spawnCapturedAgentMailPane(t, s, "agy", 100, 24)
				paintScreen(p, tc.screen)

				payload := "deliver-" + tc.name + "\r"
				if written, err := s.deliverMailWrite(mailWrite{
					pane:    1,
					owner:   p,
					payload: []byte(payload),
					msgID:   int64(300 + idx),
				}); !written || err != nil {
					t.Fatalf("deliverMailWrite on %s = (%v, %v), want (true, nil)", tc.name, written, err)
				}
				waitPromptCondition(t, func() bool {
					b, _ := os.ReadFile(capPath)
					return string(b) == payload
				})
			})
		}
	})

	// 5. Claude, Codex, and pi delivery behavior is unchanged (does not require agy input box).
	t.Run("claude_codex_and_pi_delivery_unchanged", func(t *testing.T) {
		for idx, agent := range []string{"claude", "codex", "pi"} {
			t.Run(agent, func(t *testing.T) {
				teststate.Lock(t)
				teststate.Setenv(t, dispatch.DBPathEnvVar, filepath.Join(t.TempDir(), "mail.db"))
				s := newTestServer(t, "other-agent-"+agent)
				s.mailCh = make(chan mailWrite, 4)
				s.mailInFlight = map[int64]bool{}
				s.jobInFlight = map[string]bool{}
				p, capPath := spawnCapturedAgentMailPane(t, s, agent, 100, 24)
				// Screen intentionally has no agy input box.
				paintScreen(p, "ordinary "+agent+" prompt screen\n> ")

				payload := "mail-for-" + agent + "\r"
				if written, err := s.deliverMailWrite(mailWrite{
					pane:    1,
					owner:   p,
					payload: []byte(payload),
					msgID:   int64(400 + idx),
				}); !written || err != nil {
					t.Fatalf("%s deliverMailWrite = (%v, %v), want (true, nil)", agent, written, err)
				}
				waitPromptCondition(t, func() bool {
					b, _ := os.ReadFile(capPath)
					return string(b) == payload
				})
			})
		}
	})
}

func TestAgyTopClippedNoDecisionAndQueuedQuestionAnswers(t *testing.T) {
	// 1. Top-clipped options: blocked (tested in detect), mail 0 bytes (tested above),
	//    and NO decision is created.
	t.Run("top_clipped_creates_no_decision", func(t *testing.T) {
		teststate.Lock(t)
		s, p, _ := screenTerminalSize(t, "agy-question-single", "agy", 100, 14)
		topClipped := strings.Join([]string{
			"  3. オプション3を実行する",
			"> 4. オプション4を実行する",
			"  5. Write-in...",
			"",
			"  ↑/↓ Navigate · enter Select · esc Skip",
			"Press ↑ to edit queued messages            auto · Gemini Neon · high",
			"Gemini 5h 12% (1h) · wk 40% (6d) │ Claude/GPT 5h 0% · wk 0%",
		}, "\n")
		paintScreen(p, topClipped)

		scanScreen(s)
		scanScreen(s)
		store, err := s.db()
		if err != nil {
			t.Fatal(err)
		}
		all, err := store.Decisions("pending")
		if err != nil {
			t.Fatal(err)
		}
		if len(all) != 0 {
			t.Fatalf("expected 0 decisions for top-clipped options, got %d", len(all))
		}
	})

	// 2. Complete (unclipped) question with queued-messages status row:
	//    decision is created AND choosing an option delivers the submit key.
	t.Run("queued_unclipped_question_creates_decision_and_answers", func(t *testing.T) {
		teststate.Lock(t)
		s, p, keysPath := screenTerminalSize(t, "agy-question-single", "agy", 100, 24)
		raw := screenDialog(t, "agy-question-single")
		queued := strings.Replace(raw, "esc to cancel", "Press ↑ to edit queued messages", 1)
		paintScreen(p, queued)

		scanScreen(s)
		d := screenRecord(t, s)
		if d.Status != "pending" || len(d.Options) != 3 {
			t.Fatalf("unexpected decision for queued agy question: %+v", d)
		}
		resp := answerScreen(s, d, "1", nil)
		if resp.Err != nil {
			t.Fatalf("answerScreen failed: %+v", resp.Err)
		}
		waitPromptCondition(t, func() bool {
			b, _ := os.ReadFile(keysPath)
			return strings.Contains(string(b), "\r")
		})
	})
}
