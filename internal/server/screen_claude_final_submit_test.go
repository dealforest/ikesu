package server

import (
	"errors"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/teststate"
)

func readTestInput(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return ""
		}
		t.Fatal(err)
	}
	return string(b)
}

func multiAskTranscriptRecord(sessionID, toolID string, at time.Time) any {
	return map[string]any{
		"timestamp": at.UTC().Format(time.RFC3339Nano),
		"sessionId": sessionID,
		"message": map[string]any{
			"content": []any{
				map[string]any{
					"type": "tool_use",
					"name": "AskUserQuestion",
					"id":   toolID,
					"input": map[string]any{
						"questions": []any{
							map[string]any{
								"header":   "Color",
								"question": "Which color do you want?",
								"options": []map[string]string{
									{"label": "Red", "description": "Choose red."},
									{"label": "Blue", "description": "Choose blue."},
								},
							},
							map[string]any{
								"header":   "Size",
								"question": "Which size do you want?",
								"options": []map[string]string{
									{"label": "Small", "description": "Choose small."},
									{"label": "Large", "description": "Choose large."},
								},
							},
						},
					},
				},
			},
		},
	}
}

// Reproduces the production failure where answering a Claude "最終確認"
// (Submit answers / Cancel) decision while the transcript still has the
// unanswered AskUserQuestion records returned decision_stale:
// "cannot verify the recorded question against the current screen".
func TestScreenClaudeFinalConfirmAnswersWithPendingTranscript(t *testing.T) {
	teststate.Lock(t)
	f := newReview2Fixture(t)
	f.transcript(t, multiAskTranscriptRecord(f.id, "toolu_final", time.Now()))
	f.known(t)
	f.read()

	paintScreen(f.pane, screenDialog(t, "claude-ask-tabs-narrow-submit"))
	scanScreen(f.s)
	d := screenRecord(t, f.s)
	if d.QuestionLabel == nil || *d.QuestionLabel != "最終確認" {
		t.Fatalf("got decision %+v, want 最終確認", d)
	}

	if resp := answerScreen(f.s, d, "1", nil); resp.Err != nil {
		t.Fatalf("answering Submit answers failed: %+v", resp.Err)
	}
	waitPromptCondition(t, func() bool {
		return readTestInput(t, f.input) == "\r"
	})
}

// Reproduces the case where the tab bar is absent from the visible screen on
// one or more questions of a multi-question AskUserQuestion: transcript knows
// the full flow, so answering all questions through ikesu must still auto-submit
// the review screen without creating a 最終確認 decision.
func TestScreenClaudeAskTabsAutoSubmitsWhenTabBarMissingWithTranscript(t *testing.T) {
	teststate.Lock(t)
	f := newReview2Fixture(t)
	f.transcript(t, multiAskTranscriptRecord(f.id, "toolu_auto", time.Now()))
	f.known(t)

	// Q1 without tab bar (simulating a tall question whose tab bar scrolled off).
	q1NoTabs := strings.Join([]string{
		"Which color do you want?",
		" ❯ 1. Red",
		"      Choose red.",
		"   2. Blue",
		"      Choose blue.",
		"   3. Type something.",
		"Enter to select · ↑/↓ to navigate · Esc to cancel",
	}, "\n")
	paintScreen(f.pane, q1NoTabs)
	waitPromptCondition(t, func() bool {
		scanScreen(f.s)
		var matched bool
		f.s.app.Do(func() {
			if w := f.s.screenPrompts.watches[1]; w != nil && w.decisionID != "" && w.transcriptID != "" {
				matched = true
			}
		})
		return matched
	})
	first := screenRecord(t, f.s)
	if resp := answerScreen(f.s, first, "1", nil); resp.Err != nil {
		t.Fatalf("answer Q1 failed: %+v", resp.Err)
	}
	waitPromptCondition(t, func() bool { return readTestInput(t, f.input) == "1" })

	// Q2 also without tab bar.
	q2NoTabs := strings.Join([]string{
		"Which size do you want?",
		" ❯ 1. Small",
		"      Choose small.",
		"   2. Large",
		"      Choose large.",
		"   3. Type something.",
		"Enter to select · ↑/↓ to navigate · Esc to cancel",
	}, "\n")
	paintScreen(f.pane, q2NoTabs)
	waitPromptCondition(t, func() bool {
		scanScreen(f.s)
		var id string
		f.s.app.Do(func() {
			if w := f.s.screenPrompts.watches[1]; w != nil && w.transcriptID != "" {
				id = w.decisionID
			}
		})
		return id != "" && id != first.DecisionID
	})
	second := screenRecord(t, f.s)
	if resp := answerScreen(f.s, second, "2", nil); resp.Err != nil {
		t.Fatalf("answer Q2 failed: %+v", resp.Err)
	}
	waitPromptCondition(t, func() bool { return readTestInput(t, f.input) == "12" })
	waitPromptCondition(t, func() bool {
		ready := false
		f.s.app.Do(func() {
			fl := f.s.screenPrompts.flows[1]
			ready = fl != nil && !fl.delivering && fl.answered[0] && fl.answered[1]
		})
		return ready
	})

	paintScreen(f.pane, screenDialog(t, "claude-ask-tabs-narrow-submit"))
	waitPromptCondition(t, func() bool {
		scanScreen(f.s)
		return readTestInput(t, f.input) == "12\r"
	})
	all, err := f.s.store.Decisions("")
	if err != nil || len(all) != 2 {
		t.Fatalf("review screen became a decision instead of auto-submitting: count=%d err=%v", len(all), err)
	}
}

// Verifies that answering a 最終確認 decision uses arrow navigation + Enter when
// the target option is not currently focused (both Down for Cancel and Up for
// Submit answers).
func TestScreenClaudeFinalConfirmUsesArrowNavigationAndEnter(t *testing.T) {
	teststate.Lock(t)
	submitFocused := screenDialog(t, "claude-ask-tabs-narrow-submit")
	cancelFocused := strings.Replace(
		strings.Replace(submitFocused, "❯ 1. Submit answers", "  1. Submit answers", 1),
		"  2. Cancel", "❯ 2. Cancel", 1,
	)

	t.Run("select Cancel moves cursor down then presses Enter", func(t *testing.T) {
		f := newReview2Fixture(t)
		f.transcript(t, multiAskTranscriptRecord(f.id, "toolu_nav_down", time.Now()))
		f.known(t)
		f.read()
		paintScreen(f.pane, submitFocused)
		scanScreen(f.s)
		d := screenRecord(t, f.s)

		done := make(chan struct{})
		var respErr string
		go func() {
			if resp := answerScreen(f.s, d, "2", nil); resp.Err != nil {
				respErr = resp.Err.Message
			}
			close(done)
		}()
		waitPromptCondition(t, func() bool { return readTestInput(t, f.input) == "\x1b[B" })
		paintScreen(f.pane, cancelFocused)
		<-done
		if respErr != "" {
			t.Fatalf("answer Cancel failed: %s", respErr)
		}
		waitPromptCondition(t, func() bool { return readTestInput(t, f.input) == "\x1b[B\r" })
	})

	t.Run("select Submit answers moves cursor up then presses Enter", func(t *testing.T) {
		f := newReview2Fixture(t)
		f.transcript(t, multiAskTranscriptRecord(f.id, "toolu_nav_up", time.Now()))
		f.known(t)
		f.read()
		paintScreen(f.pane, cancelFocused)
		scanScreen(f.s)
		d := screenRecord(t, f.s)

		done := make(chan struct{})
		var respErr string
		go func() {
			if resp := answerScreen(f.s, d, "1", nil); resp.Err != nil {
				respErr = resp.Err.Message
			}
			close(done)
		}()
		waitPromptCondition(t, func() bool { return readTestInput(t, f.input) == "\x1b[A" })
		paintScreen(f.pane, submitFocused)
		<-done
		if respErr != "" {
			t.Fatalf("answer Submit failed: %s", respErr)
		}
		waitPromptCondition(t, func() bool { return readTestInput(t, f.input) == "\x1b[A\r" })
	})
}

// Verifies safety boundaries for auto-submit and Final verification:
//   - A stale decision bound to a question must still be rejected if the screen
//     has already advanced to 最終確認.
//   - Truncated tab headers ("…") match the full transcript headers, while
//     different flows, different question counts, one-sided empty flows,
//     resolved ToolIDs, changed sessions, or missing/Cancel cursors do not
//     auto-submit.
//   - If the cursor moves to Cancel after a first auto-submit attempt, the
//     最終確認 decision is not hidden indefinitely.
//   - Manual Final answers fail closed when session context changed or when
//     no cursor row is present (no silent number-key fallback).
func TestScreenClaudeFinalConfirmSafetyBoundaries(t *testing.T) {
	teststate.Lock(t)

	t.Run("bound question decision refuses answer once screen reaches Final", func(t *testing.T) {
		f := newReview2Fixture(t)
		f.transcript(t, multiAskTranscriptRecord(f.id, "toolu_stale_q", time.Now()))
		f.known(t)
		q1 := strings.Join([]string{
			"Which color do you want?",
			" ❯ 1. Red",
			"      Choose red.",
			"   2. Blue",
			"      Choose blue.",
			"   3. Type something.",
			"Enter to select · ↑/↓ to navigate · Esc to cancel",
		}, "\n")
		paintScreen(f.pane, q1)
		waitPromptCondition(t, func() bool {
			scanScreen(f.s)
			var ok bool
			f.s.app.Do(func() {
				if w := f.s.screenPrompts.watches[1]; w != nil && w.decisionID != "" && w.transcriptID != "" {
					ok = true
				}
			})
			return ok
		})
		q1Decision := screenRecord(t, f.s)
		paintScreen(f.pane, screenDialog(t, "claude-ask-tabs-narrow-submit"))
		resp := answerScreen(f.s, q1Decision, "1", nil)
		if resp.Err == nil || resp.Err.Code != "decision_stale" {
			t.Fatalf("answering Q1 while Final is on screen must fail with decision_stale, got %+v", resp)
		}
	})

	t.Run("sameFlowNames handles narrow truncation without accepting mismatches", func(t *testing.T) {
		if !sameFlowNames("VeryLongHeader…\x00Second", "VeryLongHeaderFull\x00Second") {
			t.Fatal("truncated header should match full header")
		}
		if !sameFlowNames("VeryLongHeaderFull\x00Second", "VeryLongHeader…\x00Second") {
			t.Fatal("full header should match truncated header")
		}
		if sameFlowNames("Color\x00Size", "Color\x00Other") {
			t.Fatal("different header matched")
		}
		if sameFlowNames("Color\x00Size", "Color\x00Size\x00Extra") {
			t.Fatal("different tab count matched")
		}
		if sameFlowNames("…\x00Size", "Color\x00Size") || sameFlowNames("\x00Size", "\x00Size") || sameFlowNames("", "Color\x00Size") {
			t.Fatal("ellipsis-only or empty header matched")
		}
	})

	t.Run("auto-submit does not fire when cursor is on Cancel or missing", func(t *testing.T) {
		for name, screen := range map[string]string{
			"cursor on Cancel": strings.Replace(
				strings.Replace(screenDialog(t, "claude-ask-tabs-narrow-submit"), "❯ 1. Submit answers", "  1. Submit answers", 1),
				"  2. Cancel", "❯ 2. Cancel", 1,
			),
			"no cursor": strings.Replace(screenDialog(t, "claude-ask-tabs-narrow-submit"), "❯ 1. Submit answers", "  1. Submit answers", 1),
		} {
			t.Run(name, func(t *testing.T) {
				f := newReview2Fixture(t)
				f.transcript(t, multiAskTranscriptRecord(f.id, "toolu_cursor", time.Now()))
				f.known(t)
				// Bind the session before creating Final so the answer reaches
				// cursor validation instead of racing the first transcript read.
				f.read()
				paintScreen(f.pane, screen)
				f.s.app.Do(func() {
					p := f.s.readScreenPrompt(1)
					f.s.screenPrompts.flows = map[int]*screenAnswerFlow{
						1: {name: p.Flow, total: 2, inputSequence: f.pane.ExternalInputSequence(), answered: map[int]bool{0: true, 1: true}},
					}
				})
				scanScreen(f.s)
				if got := readTestInput(t, f.input); got != "" {
					t.Fatalf("auto-submit fired (%s): %q", name, got)
				}
				d := screenRecord(t, f.s)
				if d.QuestionLabel == nil || *d.QuestionLabel != "最終確認" {
					t.Fatalf("expected fallback 最終確認 decision (%s), got %+v", name, d)
				}
				if name == "no cursor" {
					resp := answerScreen(f.s, d, "1", nil)
					if resp.Err == nil || resp.Err.Code != "screen_prompt_unsupported" {
						t.Fatalf("manual Final answer without cursor must be unsupported, got %+v", resp)
					}
					if got := readTestInput(t, f.input); got != "" {
						t.Fatalf("manual Final answer without cursor wrote keys: %q", got)
					}
				}
			})
		}
	})

	t.Run("moving cursor to Cancel after first submit exposes 最終確認 immediately", func(t *testing.T) {
		f := newReview2Fixture(t)
		f.transcript(t, multiAskTranscriptRecord(f.id, "toolu_cancel_after", time.Now()))
		f.known(t)
		cancelFocused := strings.Replace(
			strings.Replace(screenDialog(t, "claude-ask-tabs-narrow-submit"), "❯ 1. Submit answers", "  1. Submit answers", 1),
			"  2. Cancel", "❯ 2. Cancel", 1,
		)
		paintScreen(f.pane, cancelFocused)
		f.s.app.Do(func() {
			p := f.s.readScreenPrompt(1)
			f.s.screenPrompts.flows = map[int]*screenAnswerFlow{
				1: {
					name:           p.Flow,
					total:          2,
					inputSequence:  f.pane.ExternalInputSequence(),
					answered:       map[int]bool{0: true, 1: true},
					submitted:      true,
					submittedAt:    time.Now(),
					submitAttempts: 1,
				},
			}
		})
		scanScreen(f.s)
		d := screenRecord(t, f.s)
		if d.QuestionLabel == nil || *d.QuestionLabel != "最終確認" {
			t.Fatalf("final confirmation stayed hidden after cursor moved to Cancel: %+v", d)
		}
	})

	t.Run("resolved ToolID flow or mismatched session does not auto-submit or pass manual Final", func(t *testing.T) {
		f := newReview2Fixture(t)
		now := time.Now()
		f.transcript(t, multiAskTranscriptRecord(f.id, "toolu_done", now), f.result("toolu_done", now.Add(time.Second)))
		f.known(t)
		f.read()
		paintScreen(f.pane, screenDialog(t, "claude-ask-tabs-narrow-submit"))
		f.s.app.Do(func() {
			p := f.s.readScreenPrompt(1)
			f.s.screenPrompts.flows = map[int]*screenAnswerFlow{
				1: {name: p.Flow, toolID: "toolu_done", total: 2, inputSequence: f.pane.ExternalInputSequence(), answered: map[int]bool{0: true, 1: true}},
			}
		})
		scanScreen(f.s)
		if got := readTestInput(t, f.input); got != "" {
			t.Fatalf("resolved ToolID auto-submitted: %q", got)
		}
		d := screenRecord(t, f.s)
		// Mutate the watch's captured session to simulate a session change before DB capture finishes.
		f.s.app.Do(func() {
			f.s.screenPrompts.watches[1].claudeSessionID = "other-session-id"
		})
		resp := answerScreen(f.s, d, "1", nil)
		if resp.Err == nil || resp.Err.Code != "decision_stale" {
			t.Fatalf("manual Final with mismatched watch session must fail with decision_stale, got %+v", resp)
		}
	})

	t.Run("external input after first submit exposes 最終確認 instead of hiding it", func(t *testing.T) {
		f := newReview2Fixture(t)
		f.transcript(t, multiAskTranscriptRecord(f.id, "toolu_ext", time.Now()))
		f.known(t)
		f.read()
		paintScreen(f.pane, screenDialog(t, "claude-ask-tabs-narrow-submit"))
		f.s.app.Do(func() {
			p := f.s.readScreenPrompt(1)
			f.s.screenPrompts.flows = map[int]*screenAnswerFlow{
				1: {
					name:           p.Flow,
					toolID:         "toolu_ext",
					total:          2,
					inputSequence:  f.pane.ExternalInputSequence(),
					answered:       map[int]bool{0: true, 1: true},
					submitted:      true,
					submittedAt:    time.Now(),
					submitAttempts: 1,
				},
			}
		})
		f.pane.RecordExternalInput()
		// Wait past user-active window isn't needed if we test screenFlowSubmitting directly.
		var submitting bool
		f.s.app.Do(func() {
			p := f.s.readScreenPrompt(1)
			submitting = f.s.screenFlowSubmitting(1, p)
		})
		if submitting {
			t.Fatal("screenFlowSubmitting stayed true after external input changed sequence")
		}
	})

	t.Run("stale transcript snapshot refuses auto-submit for known ToolID", func(t *testing.T) {
		f := newReview2Fixture(t)
		f.transcript(t, multiAskTranscriptRecord(f.id, "toolu_stale_file", time.Now()))
		f.known(t)
		f.read()
		// Modify transcript on disk after the last read so read.version.Current() is false.
		f.append(t, f.result("toolu_stale_file", time.Now().Add(time.Second)))
		paintScreen(f.pane, screenDialog(t, "claude-ask-tabs-narrow-submit"))
		f.s.app.Do(func() {
			p := f.s.readScreenPrompt(1)
			f.s.screenPrompts.flows = map[int]*screenAnswerFlow{
				1: {name: p.Flow, toolID: "toolu_stale_file", total: 2, inputSequence: f.pane.ExternalInputSequence(), answered: map[int]bool{0: true, 1: true}},
			}
		})
		scanScreen(f.s)
		if got := readTestInput(t, f.input); got != "" {
			t.Fatalf("stale transcript snapshot still auto-submitted: %q", got)
		}
	})

	t.Run("manual Final without captured session or DB context refuses when live Claude runs", func(t *testing.T) {
		f := newReview2Fixture(t)
		f.transcript(t, multiAskTranscriptRecord(f.id, "toolu_noctx", time.Now()))
		f.known(t)
		paintScreen(f.pane, screenDialog(t, "claude-ask-tabs-narrow-submit"))
		var dID string
		f.s.app.Do(func() {
			store, err := f.s.db()
			if err != nil {
				t.Error(err)
				return
			}
			p := f.s.readScreenPrompt(1)
			w := &screenPromptWatch{prompt: p, signature: p.Signature(), lastMatched: true}
			f.s.screenPrompts.watches = map[int]*screenPromptWatch{1: w}
			params := p.Params
			params.Origin = &api.DecisionOrigin{PaneID: "p1", Agent: "claude", Machine: "local", Reason: "screen_prompt"}
			created, err := store.CreateDecision(params, time.Now())
			if err != nil {
				t.Error(err)
				return
			}
			w.decisionID = created.DecisionID
			dID = created.DecisionID
		})
		d, err := f.s.store.Decision(dID)
		if err != nil {
			t.Fatal(err)
		}
		resp := answerScreen(f.s, d, "1", nil)
		if resp.Err == nil || resp.Err.Code != "decision_stale" {
			t.Fatalf("unbound Final without watch/DB session context must fail with decision_stale, got %+v", resp)
		}
	})
}
