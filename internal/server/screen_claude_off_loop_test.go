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
	f.transcript(t, f.recorded(d, "tool", before))
	waitPromptCondition(t, func() bool { // the pane's folder is known a moment after its start
		f.pane.PollProcess()
		_, _, ok := observedClaudeSession(f.pane)
		return ok
	})
	return d
}

// recorded is the question as Claude records it, with the header on screen.
func (f *review2Fixture) recorded(d api.Decision, tool string, at time.Time) any {
	row := f.question(d, tool, at, d.Title).(map[string]any)
	call := row["message"].(map[string]any)["content"].([]any)[0].(map[string]any)
	call["input"].(map[string]any)["questions"].([]any)[0].(map[string]any)["header"] = "Format"
	return row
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
	for until := time.Now().Add(300 * time.Millisecond); time.Now().Before(until); time.Sleep(time.Millisecond) {
		served := make(chan struct{})
		go func() { f.s.app.Do(func() {}); close(served) }()
		select {
		case <-served:
			continue
		case <-time.After(2 * time.Second):
			t.Error("the app loop waited for the transcript")
		}
		break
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
	release()
	// One result, whatever the pipe gave the first reader.
	if reason, ok := result(2 * time.Second); !ok || reason != "" && !strings.HasPrefix(reason, api.ErrDecisionStale) {
		t.Errorf("result of the answer: ok=%v %q", ok, reason)
	}
	if strings.Trim(f.typed(t), "1") != "" {
		t.Errorf("typed %q", f.typed(t))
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
			f.append(t, f.result("tool", time.Now()), f.recorded(d, "next", time.Now()))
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
			f.s.refreshClaudeTranscript(1)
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
	f.s.refreshClaudeTranscript(1)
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
