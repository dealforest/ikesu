package server

import (
	"bufio"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/teststate"
)

func (f *review2Fixture) path() string {
	return filepath.Join(f.root, "projects", "cwd", f.id+".jsonl")
}

// asked is a question on screen, recorded in the transcript and as a decision.
func (f *review2Fixture) asked(t *testing.T) api.Decision {
	t.Helper()
	before := time.Now()
	review2After(t, before.UnixMilli())
	d := f.create(t, `["`+f.id+`","tool",0]`)
	f.transcript(t, f.recorded(t, d, "tool", before))
	f.known(t)
	return d
}

// known waits for the pane's folder, which is known a moment after its start.
func (f *review2Fixture) known(t *testing.T) {
	t.Helper()
	waitPromptCondition(t, func() bool {
		f.pane.PollProcess()
		_, _, ok := observedClaudeSession(f.pane)
		return ok
	})
}

// recorded is the question as Claude records it, with the header on screen.
func (f *review2Fixture) recorded(t *testing.T, d api.Decision, tool string, at time.Time) any {
	t.Helper()
	row, err := json.Marshal(f.question(d, tool, at, d.Title))
	if err != nil {
		t.Fatal(err)
	}
	return json.RawMessage(strings.Replace(string(row), `"question":`, `"header":"Format","question":`, 1))
}

func (f *review2Fixture) append(t *testing.T, records ...any) {
	t.Helper()
	file, err := os.OpenFile(f.path(), os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	for _, r := range records {
		if err := json.NewEncoder(file).Encode(r); err != nil {
			t.Fatal(err)
		}
	}
}

// read lets the app loop know the transcript as it is now.
func (f *review2Fixture) read() (read *claudeTranscriptRead) {
	f.s.refreshClaudeTranscript(1)
	f.s.app.Do(func() { read = f.s.claudeTranscriptScan(1).read })
	return read
}

// reading waits until someone is held at the transcript. It asks the app loop,
// so it reports false when the loop itself waits.
func (f *review2Fixture) reading() bool {
	held := make(chan bool, 1)
	go func() {
		for until := time.Now().Add(2 * time.Second); time.Now().Before(until); time.Sleep(time.Millisecond) {
			waits := false
			f.s.app.Do(func() {
				scan := f.s.claudeTranscriptScan(1)
				if waits = !scan.reading.TryLock(); !waits {
					scan.reading.Unlock()
				}
			})
			if waits {
				held <- true
				return
			}
		}
		held <- false
	}()
	select {
	case ok := <-held:
		return ok
	case <-time.After(3 * time.Second):
		return false
	}
}

func (f *review2Fixture) typed(t *testing.T) string {
	t.Helper()
	data, err := os.ReadFile(f.input)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

// holdTranscript makes whoever reads the transcript wait until release, as a
// transcript of 1.9 GB does for seconds: opening a named pipe waits for a writer.
func (f *review2Fixture) holdTranscript(t *testing.T) (release func()) {
	t.Helper()
	kept := f.path() + ".kept"
	if err := os.Rename(f.path(), kept); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Mkfifo(f.path(), 0600); err != nil {
		t.Fatal(err)
	}
	released := false
	release = func() {
		if released {
			return
		}
		released = true
		// Reading and writing never waits; it lets every waiting reader go on.
		pipe, err := os.OpenFile(f.path(), os.O_RDWR, 0)
		if err != nil {
			t.Error(err)
			return
		}
		defer pipe.Close()
		if err := os.Rename(kept, f.path()); err != nil {
			t.Error(err)
		}
	}
	t.Cleanup(release) // a failed test must not leave the server waiting
	return release
}

// The app loop has to serve the panes while an answer reads the transcript.
func TestAnswerReadsTheTranscriptOffTheAppLoop(t *testing.T) {
	teststate.Lock(t)
	f := newReview2Fixture(t)
	d := f.asked(t)
	release := f.holdTranscript(t)
	answered := make(chan api.Response, 1)
	go func() { answered <- answerScreen(f.s, d, "1", nil) }()
	if !f.reading() {
		t.Error("the app loop waited for the transcript")
	}
	select {
	case r := <-answered:
		t.Errorf("answered without the transcript: %+v", r)
	default:
	}
	release()
	// The pipe is not a transcript: an answer that read it sends nothing.
	if r := <-answered; r.Err != nil {
		if r.Err.Code != api.ErrDecisionStale || f.typed(t) != "" {
			t.Fatalf("%+v, typed %q", r.Err, f.typed(t))
		}
		if r := answerScreen(f.s, d, "1", nil); r.Err != nil {
			t.Fatal(r.Err)
		}
	}
	waitPromptCondition(t, func() bool { return f.typed(t) == "1" })
}

// The person who answers in an ikesu window keeps typing into the panes
// through the same connection.
func TestWindowIsServedWhileItsAnswerReadsTheTranscript(t *testing.T) {
	teststate.Lock(t)
	f := newReview2Fixture(t)
	d := f.asked(t)
	release := f.holdTranscript(t)
	f.s.endpointPeer = endpoint.Current()
	serverConn, clientConn := net.Pipe()
	attached := make(chan struct{})
	go func() { f.s.attach(serverConn); close(attached) }()
	t.Cleanup(func() { release(); clientConn.Close(); <-attached })
	if err := clientConn.SetWriteDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	c := &testConn{conn: clientConn, rd: bufio.NewReader(clientConn)}
	c.send(t, clientMsg{Type: "hello", Peer: endpoint.MachinePeer(), Cols: 120, Rows: 35})
	c.readUntil(t, time.Second, func(m clientMsg) bool { return m.Type == "welcome" })
	option := "1"
	result := func(within time.Duration) (reason string, ok bool) {
		t.Helper()
		c.readUntil(t, within, func(m clientMsg) bool {
			if m.Type == "decision_answer_result" {
				reason, ok = m.Reason, true
			}
			return ok
		})
		return reason, ok
	}
	c.send(t, clientMsg{Type: "decision_answer", DecisionAnswer: &api.DecisionAnswerParams{DecisionID: d.DecisionID, OptionID: &option}})
	c.send(t, clientMsg{Type: "decision_answer", DecisionAnswer: &api.DecisionAnswerParams{DecisionID: "dec-unknown", OptionID: &option}})
	if reason, ok := result(2 * time.Second); !ok || !strings.HasPrefix(reason, api.ErrDecisionNotFound) {
		t.Errorf("the next message waited for the transcript: ok=%v %q", ok, reason)
	}
	if !f.reading() {
		t.Error("the answer does not read the transcript")
	}
	release()
	// One result, whatever the pipe gave the first reader, and the key it says.
	reason, ok := result(2 * time.Second)
	want := "1"
	if reason != "" {
		want = ""
	}
	if !ok || reason != "" && !strings.HasPrefix(reason, api.ErrDecisionStale) {
		t.Errorf("result of the answer: ok=%v %q", ok, reason)
	}
	waitPromptCondition(t, func() bool { return f.typed(t) == want })
	c.send(t, clientMsg{Type: "decision_answer", DecisionAnswer: &api.DecisionAnswerParams{DecisionID: "dec-unknown", OptionID: &option}})
	if reason, ok := result(2 * time.Second); !ok || !strings.HasPrefix(reason, api.ErrDecisionNotFound) {
		t.Errorf("a second result for one answer: ok=%v %q", ok, reason)
	}
	if got := f.typed(t); got != want {
		t.Errorf("typed %q, want %q", got, want)
	}
}

// The transcript is read before the app loop answers. Whatever happens in
// between must be noticed there.
func TestAnswerRefusesWhatChangedAfterReading(t *testing.T) {
	teststate.Lock(t)
	for name, change := range map[string]func(*testing.T, *review2Fixture, api.Decision){
		"answered in the pane": func(t *testing.T, f *review2Fixture, d api.Decision) {
			f.append(t, f.result("tool", time.Now()))
		},
		"asked the same again": func(t *testing.T, f *review2Fixture, d api.Decision) {
			f.append(t, f.result("tool", time.Now()), f.recorded(t, d, "next", time.Now()))
		},
		"another question on screen": func(t *testing.T, f *review2Fixture, d api.Decision) {
			paintScreen(f.pane, strings.ReplaceAll(f.picture, d.Title, "A completely different question?"))
		},
		"another session in the pane": func(t *testing.T, f *review2Fixture, d api.Decision) {
			records, err := filepath.Glob(filepath.Join(f.root, "sessions", "*.json"))
			if err != nil || len(records) != 1 {
				t.Fatal(records, err)
			}
			data, err := os.ReadFile(records[0])
			if err != nil {
				t.Fatal(err)
			}
			next := strings.ReplaceAll(string(data), f.id, "cdcdcdcd-cdcd-cdcd-cdcd-cdcdcdcdcdcd")
			if err := os.WriteFile(records[0], []byte(next), 0600); err != nil {
				t.Fatal(err)
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			f := newReview2Fixture(t)
			d := f.asked(t)
			f.read()
			var ok, unread bool
			var signature string
			f.s.app.Do(func() {
				p := f.s.readScreenPrompt(1)
				signature = p.Signature()
				_, _, ok, _, _, unread = f.s.claudeTranscriptPrompt(1, p)
			})
			if !ok || unread {
				t.Fatalf("the read question is not usable: ok=%v unread=%v", ok, unread)
			}
			change(t, f, d)
			// A key of an answer on its way is held back as well.
			if err := f.s.screenInput(1, signature, "1", true, nil); err == nil {
				t.Error("a key was sent for the question that was read")
			}
			if r := answerScreen(f.s, d, "1", nil); r.Err == nil || r.Err.Code != api.ErrDecisionStale {
				t.Errorf("answered the question that was read: %+v", r)
			}
			if got := f.typed(t); got != "" {
				t.Errorf("typed %q", got)
			}
		})
	}
}

// Rows that say nothing about the question only cost another short read.
func TestAnswerFollowsAGrowingTranscript(t *testing.T) {
	teststate.Lock(t)
	f := newReview2Fixture(t)
	d := f.asked(t)
	f.read()
	full := func() (at time.Time) {
		f.s.app.Do(func() {
			scan := f.s.claudeTranscriptScan(1)
			scan.reading.Lock()
			defer scan.reading.Unlock()
			at = scan.cache.LastFullRead()
		})
		return at
	}
	first := full()
	f.append(t, map[string]any{"sessionId": f.id, "message": map[string]any{"content": "a background task finished"}})
	if r := answerScreen(f.s, d, "1", nil); r.Err != nil {
		t.Fatal(r.Err)
	}
	waitPromptCondition(t, func() bool { return f.typed(t) == "1" })
	if first.IsZero() || !full().Equal(first) {
		t.Fatal("answering read the whole transcript again")
	}
}

// While a key waits for the transcript, the background scan can move on to the
// next question. One that looks the same must not get the answer.
func TestKeyIsNotTypedIntoTheNextSameQuestion(t *testing.T) {
	teststate.Lock(t)
	f := newReview2Fixture(t)
	d := f.asked(t)
	var signature string
	f.s.app.Do(func() {
		w := f.s.screenPrompts.watches[1]
		signature = w.signature
		f.s.screenPrompts.answering = map[int]*screenPromptWatch{1: w} // startScreenAnswer
	})
	f.append(t, f.result("tool", time.Now()), f.recorded(t, d, "next", time.Now()))
	f.s.app.Do(func() {
		p := f.s.readScreenPrompt(1)
		f.s.screenPrompts.watches[1] = &screenPromptWatch{prompt: p, signature: signature, lastMatched: true, transcriptID: `["` + f.id + `","next",0]`}
	})
	if err := f.s.screenInput(1, signature, "1", true, nil); err == nil {
		t.Error("the answer went to the next question")
	}
	if got := f.typed(t); got != "" {
		t.Errorf("typed %q", got)
	}
}

func TestAnswerRemembersItsQuestionOnlyWhileTyping(t *testing.T) {
	teststate.Lock(t)
	f := newReview2Fixture(t)
	d := f.asked(t)
	if r := answerScreen(f.s, d, "1", nil); r.Err != nil {
		t.Fatal(r.Err)
	}
	f.s.app.Do(func() {
		if len(f.s.screenPrompts.answering) != 0 {
			t.Error("still answering after the key was typed")
		}
	})
}

// The background scan could not read the transcript a moment ago. An answer
// looks for itself and finds that the question was answered in the pane.
func TestAnswerDoesNotTrustAFailedBackgroundRead(t *testing.T) {
	teststate.Lock(t)
	f := newReview2Fixture(t)
	before := time.Now()
	review2After(t, before.UnixMilli())
	d := f.create(t, "")
	f.known(t)
	waitPromptCondition(t, func() bool {
		scanScreen(f.s)
		failed := false
		f.s.app.Do(func() {
			read := f.s.claudeTranscriptScan(1).latest.read
			failed = read != nil && !read.readable
		})
		return failed
	})
	f.transcript(t, f.recorded(t, d, "tool", before), f.result("tool", time.Now()))
	if r := answerScreen(f.s, d, "1", nil); r.Err == nil {
		t.Error("an answered question took another answer")
	}
	if got := f.typed(t); got != "" {
		t.Errorf("typed %q", got)
	}
}

// The scan matched a read made a moment ago; the question was answered since.
func TestScanBindsOnlyWhatTheTranscriptSaysNow(t *testing.T) {
	teststate.Lock(t)
	f := newReview2Fixture(t)
	before := time.Now()
	review2After(t, before.UnixMilli())
	d := f.create(t, "")
	f.known(t)
	waitPromptCondition(t, func() bool { _, _, _, ok, _ := f.s.store.ClaudeScreenContext(d.DecisionID); return ok })
	f.transcript(t, f.recorded(t, d, "tool", before))
	read := f.read()
	scan := func() (bound string) {
		f.s.app.Do(func() {
			w := f.s.screenPrompts.watches[1]
			id, params, ok, _, _, _ := read.match(w.prompt)
			if !ok {
				t.Error("the question was not read")
			}
			background := f.s.claudeTranscriptScan(1)
			background.result = nil
			background.latest = claudeTranscriptResult{signature: w.signature, id: id, params: params, ok: ok, read: read, started: time.Now()}
			f.s.scanScreenPrompts()
			bound = w.transcriptID
		})
		return bound
	}
	f.append(t, f.result("tool", time.Now()))
	if bound := scan(); bound != "" {
		t.Fatalf("bound to %s, which was answered meanwhile", bound)
	}
	f.transcript(t, f.recorded(t, d, "tool", before))
	read = f.read()
	if bound := scan(); bound == "" {
		t.Fatal("not bound to the question the transcript has")
	}
}

// A read that failed says only what was there when it began. The transcript
// can be back before the app loop uses it.
func TestFailedReadIsUsedOnlyWhileNothingChanged(t *testing.T) {
	teststate.Lock(t)
	f := newReview2Fixture(t)
	before := time.Now()
	review2After(t, before.UnixMilli())
	d := f.create(t, "")
	f.known(t)
	usable := func(read *claudeTranscriptRead) (usable bool) {
		t.Helper()
		f.s.app.Do(func() {
			f.s.claudeTranscriptScan(1).read = read
			_, _, ok, _, _, unread := f.s.claudeTranscriptPrompt(1, f.s.readScreenPrompt(1))
			if ok {
				t.Error("found a question without a transcript")
			}
			usable = !unread
		})
		return usable
	}
	missing := f.read()
	if missing.readable || !usable(missing) {
		t.Fatal("a question without a transcript cannot be answered")
	}
	if err := os.WriteFile(f.path(), []byte("{broken\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if usable(missing) {
		t.Error("used the failed read after the transcript appeared")
	}
	broken := f.read()
	if broken.readable || !usable(broken) {
		t.Fatal("a question with a broken transcript cannot be answered")
	}
	f.transcript(t, f.recorded(t, d, "tool", before), f.result("tool", time.Now()))
	if usable(broken) {
		t.Error("used the failed read after the transcript was repaired")
	}
}

func TestAnswerNoticesASecondTranscriptAtOnce(t *testing.T) {
	teststate.Lock(t)
	f := newReview2Fixture(t)
	d := f.asked(t)
	f.read()
	data, err := os.ReadFile(f.path())
	if err != nil {
		t.Fatal(err)
	}
	other := filepath.Join(f.root, "projects", "other")
	if err := os.MkdirAll(other, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(other, f.id+".jsonl"), data, 0600); err != nil {
		t.Fatal(err)
	}
	if r := answerScreen(f.s, d, "1", nil); r.Err == nil || f.typed(t) != "" {
		t.Errorf("answered from one of two transcripts: %+v, typed %q", r, f.typed(t))
	}
}

// Two answers on their way to one pane could not be told apart, so the second
// one waits for its turn.
func TestPaneTakesOneAnswerAtATime(t *testing.T) {
	teststate.Lock(t)
	f := newReview2Fixture(t)
	d := f.asked(t)
	first := &screenPromptWatch{decisionID: "dec-before"}
	f.s.app.Do(func() { f.s.screenPrompts.answering = map[int]*screenPromptWatch{1: first} })
	if r := answerScreen(f.s, d, "1", nil); r.Err == nil || r.Err.Code != api.ErrDecisionStale || f.typed(t) != "" {
		t.Fatalf("a second answer started: %+v, typed %q", r, f.typed(t))
	}
	if got, err := f.s.store.Decision(d.DecisionID); err != nil || got.Status != "pending" {
		t.Fatalf("the refused answer changed the decision: %+v %v", got, err)
	}
	f.s.app.Do(func() { f.s.screenAnswerTyped(1, first) })
	if r := answerScreen(f.s, d, "1", nil); r.Err != nil {
		t.Fatal(r.Err)
	}
	waitPromptCondition(t, func() bool { return f.typed(t) == "1" })
}

// The file is as it was, but the pane shows another session or none.
func TestReadEndsWithTheSessionOfThePane(t *testing.T) {
	teststate.Lock(t)
	f := newReview2Fixture(t)
	f.asked(t)
	read := f.read()
	if !read.readable || !read.current(f.pane) {
		t.Fatal("the transcript is not readable")
	}
	records, err := filepath.Glob(filepath.Join(f.root, "sessions", "*.json"))
	if err != nil || len(records) != 1 {
		t.Fatal(records, err)
	}
	if err := os.Remove(records[0]); err != nil {
		t.Fatal(err)
	}
	if read.current(f.pane) {
		t.Error("used the transcript of a session the pane no longer shows")
	}
	if changed := (claudeTranscriptRead{}); changed.current(f.pane) {
		t.Error("used a read during which the process changed")
	}
}
