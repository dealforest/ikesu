package slack

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/bridge/core"
)

type advancingReactionClock struct{ *fakeClock }

func (c advancingReactionClock) AfterFunc(delay time.Duration, fn func()) Timer {
	timer := c.fakeClock.AfterFunc(delay, fn)
	c.Advance(delay)
	return timer
}

// testServerClient has the connections of srv to itself. httptest.Server.Close
// also closes the idle connections of http.DefaultTransport, which could cost a
// test running next to it the answer it was about to get.
func testServerClient(srv *httptest.Server, token, channel string) *Client {
	c := NewClient(token, "", channel, srv.URL)
	c.HTTP = srv.Client() // srv.Close closes its connections
	return c
}

// loggedReactions shows in a failed test why each attempt failed.
type loggedReactions struct {
	clientAPIAdapter
	t *testing.T
}

func (s loggedReactions) AddReaction(ctx context.Context, ts, name string) error {
	err := s.clientAPIAdapter.AddReaction(ctx, ts, name)
	if err != nil {
		s.t.Logf("add %s: %v (transport error: %v)", name, err, IsTransportError(err))
	}
	return err
}

func TestPostReactionRetries(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		name, retryAfter, code string
		status, failures       int
		wantAttempts           int
		wantDelay              time.Duration
		wantStop               bool
	}{
		{name: "rate limited", status: 429, retryAfter: "2", failures: 1, wantAttempts: 2, wantDelay: 2 * time.Second},
		{name: "default rate limit delay", status: 429, failures: 1, wantAttempts: 2, wantDelay: time.Second},
		{name: "long rate limit delay", status: 429, retryAfter: "120", failures: 1, wantAttempts: 2, wantDelay: 120 * time.Second},
		{name: "capped rate limit delay", status: 429, retryAfter: "999999", failures: 1, wantAttempts: 2, wantDelay: time.Hour},
		{name: "server unavailable", status: 503, failures: 1, wantAttempts: 2, wantDelay: 200 * time.Millisecond},
		{name: "retries exhausted", code: "internal_error", failures: 10, wantAttempts: 4, wantDelay: 200 * time.Millisecond, wantStop: true},
		{name: "permanent failure", code: "invalid_name", failures: 10, wantAttempts: 1, wantStop: true},
		{name: "already reacted", code: "already_reacted", failures: 1, wantAttempts: 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			start := time.Unix(1_700_000_000, 0)
			clock := advancingReactionClock{newFakeClock(start)}
			var logs, calls []string
			var attempts []time.Duration
			var mu sync.Mutex
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				mu.Lock()
				defer mu.Unlock()
				if r.URL.Path == "/reactions.get" {
					calls = append(calls, "get")
					q := r.URL.Query()
					if r.Method != http.MethodGet || q.Get("channel") != "C1" || q.Get("timestamp") != "1.2" || q.Get("full") != "true" {
						t.Errorf("unexpected reactions.get request: %s %s", r.Method, r.URL)
					}
					_, err := w.Write([]byte(`{"ok":true,"message":{"reactions":[{"name":"one","users":["U_BOT"],"count":1},{"name":"two","users":["U_BOT"],"count":1}]}}`))
					if err != nil {
						t.Error(err)
					}
					return
				}
				var params map[string]string
				if err := json.NewDecoder(r.Body).Decode(&params); err != nil || r.URL.Path != "/reactions.add" || params["channel"] != "C1" || params["timestamp"] != "1.2" {
					t.Errorf("unexpected add request: %s %v (%v)", r.URL, params, err)
					w.WriteHeader(http.StatusBadRequest)
					return
				}
				name := params["name"]
				calls = append(calls, name)
				if name == "one" {
					attempts = append(attempts, clock.Now().Sub(start))
					if len(attempts) <= tc.failures {
						if tc.status != 0 {
							if tc.retryAfter != "" {
								w.Header().Set("Retry-After", tc.retryAfter)
							}
							w.WriteHeader(tc.status)
							return
						}
						if err := json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": tc.code}); err != nil {
							t.Error(err)
						}
						return
					}
				}
				if err := json.NewEncoder(w).Encode(map[string]bool{"ok": true}); err != nil {
					t.Error(err)
				}
			}))
			defer srv.Close()
			d := NewDaemon(DaemonOptions{
				Slack: loggedReactions{clientAPIAdapter{testServerClient(srv, "", "C1")}, t}, Clock: clock, BotUserID: "U_BOT",
				Log: func(msg string) { logs = append(logs, msg) },
			})
			d.setPostReactions(t.Context(), "1.2", []string{"one", "two"})

			mu.Lock()
			defer mu.Unlock()
			wantCalls := slices.Repeat([]string{"one"}, tc.wantAttempts)
			if !tc.wantStop {
				wantCalls = append(wantCalls, "two", "get")
			}
			if !slices.Equal(calls, wantCalls) {
				t.Fatalf("calls = %v, want %v", calls, wantCalls)
			}
			for i, at := range attempts {
				if want := time.Duration(i) * tc.wantDelay; at != want {
					t.Errorf("attempt %d at %s, want %s", i+1, at, want)
				}
			}
			if tc.wantStop {
				if len(logs) != 1 || !strings.Contains(logs[0], "リアクションの追加に失敗") || !strings.Contains(logs[0], tc.code) {
					t.Fatalf("unexpected failure log: %v", logs)
				}
			} else if len(logs) != 0 {
				t.Fatalf("unexpected logs: %v", logs)
			}
		})
	}
}

type recordingReactionSlack struct {
	*mockSlack
	clock   Clock
	forced  []SlackReaction
	calls   []string
	addedAt []time.Time
}

func (s *recordingReactionSlack) AddReaction(ctx context.Context, ts, name string) error {
	s.calls = append(s.calls, "+"+name)
	s.addedAt = append(s.addedAt, s.clock.Now())
	return s.mockSlack.AddReaction(ctx, ts, name)
}

func (s *recordingReactionSlack) RemoveReaction(ctx context.Context, ts, name string) error {
	s.calls = append(s.calls, "-"+name)
	return s.mockSlack.RemoveReaction(ctx, ts, name)
}

func (s *recordingReactionSlack) MessageReactions(ctx context.Context, ts string) ([]SlackReaction, error) {
	s.calls = append(s.calls, "get")
	if s.forced != nil {
		return s.forced, nil
	}
	return s.mockSlack.MessageReactions(ctx, ts)
}

func TestRepairPostReactionOrder(t *testing.T) {
	t.Parallel()
	one := SlackReaction{Name: "one", Count: 1, Users: []string{"U_BOT"}}
	two := SlackReaction{Name: "two", Count: 1, Users: []string{"U_BOT"}}
	attach := SlackReaction{Name: AttachLocalMediaEmoji, Count: 1, Users: []string{"U_BOT"}}
	for _, tc := range []struct {
		name          string
		initial       []SlackReaction
		wantNames     []string
		wantCalls     []string
		alwaysReverse bool
		wantLog       string
	}{
		{
			name: "move only two", initial: []SlackReaction{two, one}, wantNames: []string{"one", "two"},
			wantCalls: []string{"+one", "+two", "get", "-two", "+two", "get"},
		},
		{
			name: "space number and attachment", initial: []SlackReaction{attach, two, one}, wantNames: []string{"one", "two", attach.Name},
			wantCalls: []string{"+one", "+two", "+" + attach.Name, "get", "-" + attach.Name, "-two", "+two", "+" + attach.Name, "get"},
		},
		{
			name: "preserve user reaction", initial: []SlackReaction{{Name: "two", Count: 2, Users: []string{"U_BOT", "U1"}}, one},
			wantNames: []string{"two", "one"}, wantCalls: []string{"+one", "+two", "get"}, wantLog: "ボットだけのリアクションと確認できません",
		},
		{
			name: "preserve unlisted user", initial: []SlackReaction{{Name: "two", Count: 2, Users: []string{"U_BOT"}}, one},
			wantNames: []string{"two", "one"}, wantCalls: []string{"+one", "+two", "get"}, wantLog: "ボットだけのリアクションと確認できません",
		},
		{
			name: "limit repairs", initial: []SlackReaction{two, one}, alwaysReverse: true, wantNames: []string{"one", "two"},
			wantCalls: []string{"+one", "+two", "get", "-two", "+two", "get", "-two", "+two", "get"}, wantLog: "付け直しの上限に到達",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			clock := advancingReactionClock{newFakeClock(time.Unix(1_700_000_000, 0))}
			s := &recordingReactionSlack{mockSlack: newMockSlack("C1"), clock: clock}
			initial := slices.Clone(tc.initial)
			for i := range initial {
				initial[i].Users = slices.Clone(initial[i].Users)
			}
			s.posts["1.2"] = &mockPost{Reactions: initial}
			if tc.alwaysReverse {
				s.forced = tc.initial
			}
			names := []string{"one", "two"}
			if slices.Contains(tc.wantNames, attach.Name) {
				names = append(names, attach.Name)
			}
			var logs []string
			d := NewDaemon(DaemonOptions{Slack: s, Clock: clock, BotUserID: "U_BOT", Log: func(msg string) { logs = append(logs, msg) }})
			d.setPostReactions(t.Context(), "1.2", names)
			if !slices.Equal(s.calls, tc.wantCalls) {
				t.Fatalf("calls = %v, want %v", s.calls, tc.wantCalls)
			}
			var gotNames []string
			for _, r := range s.posts["1.2"].Reactions {
				gotNames = append(gotNames, r.Name)
			}
			if !slices.Equal(gotNames, tc.wantNames) {
				t.Errorf("stored order = %v, want %v", gotNames, tc.wantNames)
			}
			for i := len(names); i < len(s.addedAt); i++ {
				if gap := s.addedAt[i].Sub(s.addedAt[i-1]); gap < time.Second {
					t.Errorf("repair gap %d = %s, want at least 1s", i, gap)
				}
			}
			if tc.wantLog != "" {
				if len(logs) != 1 || !strings.Contains(logs[0], tc.wantLog) {
					t.Errorf("logs = %v, want one occurrence of %q", logs, tc.wantLog)
				}
			} else if len(logs) != 0 {
				t.Errorf("unexpected logs: %v", logs)
			}
		})
	}
}

type observedReactionClock struct {
	*fakeClock
	timers chan time.Duration
}

func (c observedReactionClock) AfterFunc(delay time.Duration, fn func()) Timer {
	timer := c.fakeClock.AfterFunc(delay, fn)
	c.timers <- delay
	return timer
}

type hookedReactionSlack struct {
	*mockSlack
	add       func(context.Context, string, string) error
	deleteErr error
}

func (s hookedReactionSlack) AddReaction(ctx context.Context, ts, name string) error {
	return s.add(ctx, ts, name)
}

func (s hookedReactionSlack) DeleteMessage(ctx context.Context, ts string) error {
	if s.deleteErr != nil {
		return s.deleteErr
	}
	return s.mockSlack.DeleteMessage(ctx, ts)
}

func receiveReactionTest[T any](t *testing.T, ch <-chan T) T {
	t.Helper()
	select {
	case val := <-ch:
		return val
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for reaction worker")
		var zero T
		return zero
	}
}

func TestPostReactionsCancelDuringWait(t *testing.T) {
	t.Parallel()
	for _, reason := range []string{"resolved", "deleted", "stopped"} {
		t.Run(reason, func(t *testing.T) {
			t.Parallel()
			clock := observedReactionClock{newFakeClock(time.Unix(1_700_000_000, 0)), make(chan time.Duration, 8)}
			var calls []string
			s := hookedReactionSlack{mockSlack: newMockSlack("C1"), add: func(_ context.Context, _, name string) error {
				calls = append(calls, name)
				return &APIError{Code: "ratelimited", RetryAfter: 30 * time.Second}
			}}
			d := NewDaemon(DaemonOptions{Slack: s, Clock: clock, GlassesState: func(context.Context) string { return "" }})
			t.Cleanup(d.Stop)
			machine := core.Machine{ID: "local"}
			dec := makeDecision("wait", api.DecisionOption{ID: "a"}, api.DecisionOption{ID: "b"})
			d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: machine, Decision: &dec})
			if delay := receiveReactionTest(t, clock.timers); delay != 30*time.Second {
				t.Fatalf("delay = %s, want 30s", delay)
			}
			post := postRef{Channel: "C1", TS: s.order[0]}
			d.mu.Lock()
			job := d.reactionJobs[post]
			d.mu.Unlock()
			if job == nil {
				t.Fatal("no pending reaction job")
			}
			switch reason {
			case "resolved":
				dec.Status = "answered"
				d.HandleWatchEvent(core.WatchEvent{Event: "resolved", Machine: machine, Decision: &dec})
			case "deleted":
				d.HandleSocketPayload(map[string]any{"type": "message", "subtype": "message_deleted", "channel": post.Channel, "deleted_ts": post.TS})
			case "stopped":
				go d.Stop()
			}
			receiveReactionTest(t, job.done)
			if !slices.Equal(calls, []string{"one"}) {
				t.Errorf("calls after cancellation = %v, want only the first one", calls)
			}
		})
	}
}

func TestPostReactionJobsSerializeNewAndReusedPost(t *testing.T) {
	t.Parallel()
	const originalTS = "1700000000.000001"
	firstStarted := make(chan struct{})
	firstCancelled := make(chan struct{})
	firstReturning := make(chan struct{})
	releaseFirst := make(chan struct{})
	release := sync.OnceFunc(func() { close(releaseFirst) })
	defer release()
	otherAdded := make(chan struct{})
	markOtherAdded := sync.OnceFunc(func() { close(otherAdded) })
	var originalCalls atomic.Int32
	m := newMockSlack("C1")
	s := hookedReactionSlack{mockSlack: m, deleteErr: &APIError{Code: "cant_delete_message"}}
	s.add = func(ctx context.Context, ts, name string) error {
		if ts != originalTS {
			defer markOtherAdded()
			return m.AddReaction(ctx, ts, name)
		}
		if originalCalls.Add(1) == 1 {
			close(firstStarted)
			<-ctx.Done()
			close(firstCancelled)
			<-releaseFirst
			close(firstReturning)
			return ctx.Err()
		}
		select {
		case <-firstReturning:
		default:
			t.Error("a second job called Slack before the first returned")
		}
		return m.AddReaction(ctx, ts, name)
	}
	d := NewDaemon(DaemonOptions{
		Slack: s, BotUserID: "U_BOT", Clock: newFakeClock(time.Unix(1_700_000_000, 0)),
		GlassesState: func(context.Context) string { return "" },
	})
	t.Cleanup(d.Stop)
	machine := core.Machine{ID: "local"}
	first := makeDecision("first", api.DecisionOption{ID: "a"}, api.DecisionOption{ID: "b"})
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: machine, Decision: &first})
	receiveReactionTest(t, firstStarted)
	post := postRef{Channel: "C1", TS: originalTS}
	d.mu.Lock()
	firstJob := d.reactionJobs[post]
	d.mu.Unlock()
	if firstJob == nil {
		t.Fatal("new post did not schedule reactions")
	}
	d.schedulePostReactions(firstJob.entry)

	other := makeDecision("other", api.DecisionOption{ID: "other"})
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: machine, Decision: &other})
	receiveReactionTest(t, otherAdded)

	second := first
	first.Status = "cancelled"
	d.HandleWatchEvent(core.WatchEvent{Event: "resolved", Machine: machine, Decision: &first})
	receiveReactionTest(t, firstCancelled)
	second.DecisionID = "second"
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: machine, Decision: &second})
	d.mu.Lock()
	secondJob := d.reactionJobs[post]
	d.mu.Unlock()
	if secondJob == nil || secondJob == firstJob || secondJob.entry.Key != core.DecisionKey("local", "second") {
		t.Fatalf("reused post did not schedule replacement reactions: %v", secondJob)
	}
	d.schedulePostReactions(secondJob.entry)
	if got := originalCalls.Load(); got != 1 {
		t.Fatalf("calls while first job is blocked = %d, want 1", got)
	}
	release()
	receiveReactionTest(t, secondJob.done)
	if got := originalCalls.Load(); got != 3 {
		t.Errorf("total calls for original TS = %d, want 3", got)
	}
	if got := len(m.order); got != 2 {
		t.Errorf("posted %d messages, want one reused post and one unrelated post", got)
	}
}

func TestBotReactionsPreserveUserSelection(t *testing.T) {
	t.Parallel()
	clock := newFakeClock(time.Unix(1_700_000_000, 0))
	m := newMockSlack("C1")
	d := NewDaemon(DaemonOptions{Slack: m, Clock: clock, BotUserID: "U_BOT"})
	post := &postRef{Channel: "C1", TS: "1.2"}
	e := &slackEntry{
		Key: "pending", Post: post, SeenReactions: make(map[string]bool), SeenReplies: make(map[string]bool),
		Decision:  makeDecision("pending", api.DecisionOption{ID: "a"}, api.DecisionOption{ID: "b"}),
		Selection: map[int]bool{0: true}, HasLastNumber: true, LastNumberAt: clock.Now(),
	}
	e.Decision.MultiSelect = true
	d.entries[e.Key] = e
	d.posts[e.Key] = &storedPost{Channel: post.Channel, TS: post.TS}
	m.posts[post.TS] = &mockPost{TS: post.TS, Reactions: []SlackReaction{
		{Name: "one", Users: []string{"U_BOT", "U1"}, Count: 2},
		{Name: "two", Users: []string{"U_BOT"}, Count: 1},
	}}
	if !d.establishAnswerBaseline(e) || len(e.SeenReactions) != 1 || !e.SeenReactions["one:U1"] {
		t.Fatalf("baseline reactions = %v, want user reaction only", e.SeenReactions)
	}
	lastNumberAt := e.LastNumberAt
	clock.Advance(time.Second)
	d.HandleSocketPayload(map[string]any{
		"type": "reaction_removed", "user": "U_BOT", "reaction": "one", "event_ts": "1700000001.000",
		"item": map[string]any{"type": "message", "ts": post.TS},
	})
	if len(e.Selection) != 1 || !e.Selection[0] || !e.LastNumberAt.Equal(lastNumberAt) {
		t.Fatalf("bot removal event changed selection %v or time %s", e.Selection, e.LastNumberAt)
	}
	d.pollEntryReactions(e, &SlackMessage{Reactions: []SlackReaction{{Name: "one", Users: []string{"U1"}, Count: 1}}})
	d.pollEntryReactions(e, &SlackMessage{Reactions: m.posts[post.TS].Reactions})
	if len(e.Selection) != 1 || !e.Selection[0] || !e.LastNumberAt.Equal(lastNumberAt) || len(e.SeenReactions) != 1 || !e.SeenReactions["one:U1"] {
		t.Fatalf("bot reactions changed polled selection %v, time %s or baseline %v", e.Selection, e.LastNumberAt, e.SeenReactions)
	}
}
