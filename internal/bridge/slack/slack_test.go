package slack

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/bridge/core"
	"github.com/kazuph/ikesu/internal/config"
)

type fakeTimer struct {
	mu      sync.Mutex
	at      time.Time
	fn      func()
	stopped bool
	fired   bool
}

func (ft *fakeTimer) Stop() bool {
	ft.mu.Lock()
	defer ft.mu.Unlock()
	wasActive := !ft.stopped && !ft.fired
	ft.stopped = true
	return wasActive
}

type fakeClock struct {
	mu     sync.Mutex
	now    time.Time
	timers []*fakeTimer
}

func newFakeClock(t time.Time) *fakeClock {
	return &fakeClock{now: t}
}

func (fc *fakeClock) Now() time.Time {
	fc.mu.Lock()
	defer fc.mu.Unlock()
	return fc.now
}

func (fc *fakeClock) AfterFunc(d time.Duration, fn func()) Timer {
	fc.mu.Lock()
	defer fc.mu.Unlock()
	ft := &fakeTimer{at: fc.now.Add(d), fn: fn}
	fc.timers = append(fc.timers, ft)
	return ft
}

func (fc *fakeClock) Advance(d time.Duration) {
	fc.mu.Lock()
	fc.now = fc.now.Add(d)
	target := fc.now
	fc.mu.Unlock()

	for {
		fc.mu.Lock()
		var ready *fakeTimer
		for _, t := range fc.timers {
			t.mu.Lock()
			if !t.stopped && !t.fired && !t.at.After(target) {
				t.fired = true
				ready = t
				t.mu.Unlock()
				break
			}
			t.mu.Unlock()
		}
		fc.mu.Unlock()
		if ready == nil {
			return
		}
		ready.fn()
	}
}

type mockPost struct {
	TS        string
	Text      string
	Blocks    []map[string]any
	Deleted   bool
	Reactions []SlackReaction
	Replies   []SlackMessage
}

type mockUpload struct {
	FilePath string
	ThreadTS string
}

type mockSlack struct {
	mu           sync.Mutex
	nextTS       int
	posts        map[string]*mockPost
	order        []string
	channel      string
	repliesDelay time.Duration
	uploads      []mockUpload
	deletedFiles []string
}

func newMockSlack(channel string) *mockSlack {
	return &mockSlack{
		channel: channel,
		posts:   make(map[string]*mockPost),
	}
}

func (m *mockSlack) ChannelID() string   { return m.channel }
func (m *mockSlack) MentionText() string { return "" }

func (m *mockSlack) PostMessage(_ context.Context, text string, blocks []map[string]any) (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.nextTS++
	ts := fmt.Sprintf("1700000000.%06d", m.nextTS)
	m.posts[ts] = &mockPost{TS: ts, Text: text, Blocks: blocks}
	m.order = append(m.order, ts)
	return ts, nil
}

func (m *mockSlack) UpdateMessage(_ context.Context, ts, text string, blocks []map[string]any) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if p := m.posts[ts]; p != nil {
		p.Text = text
		p.Blocks = blocks
	}
	return nil
}

func (m *mockSlack) DeleteMessage(_ context.Context, ts string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if p := m.posts[ts]; p != nil {
		p.Deleted = true
	}
	return nil
}

func (m *mockSlack) PostThreadReply(_ context.Context, threadTS, text string) (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.nextTS++
	ts := fmt.Sprintf("1700000000.%06d", m.nextTS)
	if p := m.posts[threadTS]; p != nil {
		p.Replies = append(p.Replies, SlackMessage{TS: ts, ThreadTS: threadTS, Text: text, BotID: "B1"})
	}
	return ts, nil
}

func (m *mockSlack) PostThreadBlocks(_ context.Context, threadTS, text string, blocks []map[string]any) (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.nextTS++
	ts := fmt.Sprintf("1700000000.%06d", m.nextTS)
	m.posts[ts] = &mockPost{TS: ts, Text: text, Blocks: blocks}
	return ts, nil
}

func (m *mockSlack) UploadFileToThread(_ context.Context, filePath, _, _, threadTS string) (UploadResult, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.uploads = append(m.uploads, mockUpload{FilePath: filePath, ThreadTS: threadTS})
	fileID := fmt.Sprintf("F%03d", len(m.uploads))
	if p := m.posts[threadTS]; p != nil {
		m.nextTS++
		ts := fmt.Sprintf("1700000000.%06d", m.nextTS)
		p.Replies = append(p.Replies, SlackMessage{
			TS:       ts,
			ThreadTS: threadTS,
			BotID:    "B1",
			Files:    []SlackFile{{ID: fileID}},
		})
	}
	return UploadResult{OK: true, Type: "file", Channel: m.channel, FileID: fileID, Path: filePath}, nil
}

func (m *mockSlack) DeleteFile(_ context.Context, fileID string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.deletedFiles = append(m.deletedFiles, fileID)
	return nil
}

func (m *mockSlack) AddReaction(_ context.Context, ts, name string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	p := m.posts[ts]
	if p == nil || p.Deleted {
		return &APIError{Code: "message_not_found"}
	}
	for i, r := range p.Reactions {
		if r.Name != name {
			continue
		}
		if slices.Contains(r.Users, "U_BOT") {
			return &APIError{Code: "already_reacted"}
		}
		p.Reactions[i].Users = append(r.Users, "U_BOT")
		p.Reactions[i].Count = max(r.Count, len(r.Users)) + 1
		return nil
	}
	p.Reactions = append(p.Reactions, SlackReaction{Name: name, Users: []string{"U_BOT"}, Count: 1})
	return nil
}

func (m *mockSlack) RemoveReaction(_ context.Context, ts, name string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	p := m.posts[ts]
	if p == nil || p.Deleted {
		return &APIError{Code: "message_not_found"}
	}
	for i, r := range p.Reactions {
		if r.Name != name {
			continue
		}
		if bot := slices.Index(r.Users, "U_BOT"); bot >= 0 {
			p.Reactions[i].Users = slices.Delete(r.Users, bot, bot+1)
			p.Reactions[i].Count--
			if p.Reactions[i].Count == 0 {
				p.Reactions = slices.Delete(p.Reactions, i, i+1)
			}
			return nil
		}
	}
	return &APIError{Code: "no_reaction"}
}

func (m *mockSlack) MessageReactions(ctx context.Context, ts string) ([]SlackReaction, error) {
	msg, err := m.Message(ctx, ts)
	if err != nil {
		return nil, err
	}
	return msg.Reactions, nil
}

func (m *mockSlack) Message(_ context.Context, ts string) (*SlackMessage, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	p := m.posts[ts]
	if p == nil || p.Deleted {
		return nil, ErrMessageNotFound
	}
	reactions := slices.Clone(p.Reactions)
	for i, r := range reactions {
		reactions[i].Users = slices.Clone(r.Users)
	}
	return &SlackMessage{
		TS:        p.TS,
		Text:      p.Text,
		User:      "U_BOT",
		BotID:     "B_BOT",
		Blocks:    p.Blocks,
		Reactions: reactions,
	}, nil
}

func (m *mockSlack) RecentMessages(_ context.Context, limit int) ([]SlackMessage, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if limit <= 0 {
		limit = RecentMessagesLimit
	}
	var out []SlackMessage
	for i := len(m.order) - 1; i >= 0 && len(out) < limit; i-- {
		p := m.posts[m.order[i]]
		if p == nil || p.Deleted {
			continue
		}
		out = append(out, SlackMessage{
			TS:     p.TS,
			Text:   p.Text,
			User:   "U_BOT",
			BotID:  "B_BOT",
			Blocks: p.Blocks,
		})
	}
	return out, nil
}

func (m *mockSlack) Replies(_ context.Context, threadTS string) ([]SlackMessage, error) {
	m.mu.Lock()
	delay := m.repliesDelay
	m.mu.Unlock()
	if delay > 0 {
		time.Sleep(delay)
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	p := m.posts[threadTS]
	if p == nil {
		return []SlackMessage{}, nil
	}
	out := []SlackMessage{{TS: p.TS, Text: p.Text}}
	out = append(out, p.Replies...)
	return out, nil
}

func strPtr(s string) *string { return &s }

func makeDecision(id string, opts ...api.DecisionOption) api.Decision {
	return api.Decision{
		DecisionID:    id,
		Kind:          "agent_prompt",
		Status:        "pending",
		Title:         "Choose next action",
		AllowText:     true,
		CreatedUnixMS: 1_700_000_000_000,
		Origin: &api.DecisionOrigin{
			PaneID:         "p1",
			WorkspaceLabel: "ikesu",
			Agent:          "codex",
		},
		Options: opts,
	}
}

func blocksText(blocks []map[string]any) string {
	var parts []string
	for _, b := range blocks {
		parts = append(parts, blockPlainText(b))
	}
	return strings.Join(parts, "\n")
}

func TestBuildDecisionBlocks(t *testing.T) {
	t.Parallel()
	now := time.Unix(1_700_000_000, 0)
	dec := api.Decision{
		DecisionID:  "d-guard",
		Kind:        "command_guard",
		Title:       "Run command?",
		MultiSelect: true,
		AllowText:   true,
		Origin: &api.DecisionOrigin{
			Cwd:     "/tmp/proj",
			Command: "rm -rf /tmp/foo && echo <ok>",
			CommandUnits: []api.CommandUnit{
				{Op: "", Text: "rm -rf /tmp/foo", Label: "消す", Verdict: "ask", Reason: "危険 <tag>", Rule: "rm-root"},
				{Op: "&&", Text: "echo ok", Label: "実行", Verdict: "allow"},
			},
		},
		Options: []api.DecisionOption{
			{ID: "allow", Label: "Allow", Description: strPtr("Execute once")},
			{ID: "deny", Label: "Deny"},
		},
	}

	blocks := BuildDecisionBlocks(BlockOptions{
		Decision:    dec,
		Machine:     core.Machine{ID: "local", Label: "Mac-3"},
		Status:      "pending",
		Now:         now,
		RepeatCount: 2,
	})
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(blocks)
	s := buf.String()
	if !strings.Contains(s, "同じ申請 2回目") || !strings.Contains(s, "&lt;tag&gt;") || !strings.Contains(s, ":one: :white_medium_square: Allow") {
		t.Fatalf("unexpected rendered blocks: %s", s)
	}

	// 変数の中身は、確認対象の行の下に出す。行が決まらない時はコマンドの後に出す。通知の文には入れない。
	dec.Origin.CommandUnits[0].Variables = []string{"$temp = /outside/<x>"}
	pageBlocks := BuildDecisionBlocks(BlockOptions{Decision: dec, Machine: core.Machine{ID: "local"}, Status: "pending", Now: now})
	page := blocksText(pageBlocks)
	if value, reason := strings.Index(page, "$temp = /outside/<x>"), strings.Index(page, "理由: 危険"); value < 0 || reason < value || strings.Count(page, "理由: 危険") != 1 {
		t.Fatalf("variables: %q", page)
	}
	if text := FallbackText(dec, core.Machine{ID: "local"}) + PageFallback(pageBlocks); strings.Contains(text, "/outside/") {
		t.Fatalf("variables in the notification: %q", text)
	}
	// Whole command variables.
	whole := dec
	whole.Origin = &api.DecisionOrigin{Command: `rm "$x"`, CommandVariables: []string{"$x は空です"}}
	if page := blocksText(BuildDecisionBlocks(BlockOptions{Decision: whole, Machine: core.Machine{ID: "local"}, Status: "pending", Now: now})); !strings.Contains(page, "$x は空です") {
		t.Fatalf("whole command variables: %q", page)
	}

	// Unicode whole command must not show a spurious partial target range.
	wholeJapanese := api.Decision{
		DecisionID: "d-jp-whole",
		Kind:       "command_guard",
		Title:      "Run?",
		Origin:     &api.DecisionOrigin{Command: "echo こんにちは 🎉"},
	}
	if page := blocksText(BuildDecisionBlocks(BlockOptions{Decision: wholeJapanese, Machine: core.Machine{ID: "local"}, Status: "pending", Now: now})); strings.Contains(page, "止めた部分：") {
		t.Fatalf("whole unicode command unexpectedly showed partial target range: %q", page)
	}

	// Unicode prefix target range must count characters (runes), not UTF-8 bytes or UTF-16 units.
	prefixUnicode := api.Decision{
		DecisionID: "d-jp-prefix",
		Kind:       "command_guard",
		Title:      "Run?",
		Origin: &api.DecisionOrigin{
			Command:       "rm /outside/日本語🔥.txt && echo 完了",
			TargetCommand: "rm /outside/日本語🔥.txt",
		},
	}
	if page := blocksText(BuildDecisionBlocks(BlockOptions{Decision: prefixUnicode, Machine: core.Machine{ID: "local"}, Status: "pending", Now: now})); !strings.Contains(page, "止めた部分：1文字目から20文字") {
		t.Fatalf("unicode prefix range mismatch: %q", page)
	}

	// Pagination above 50 blocks must split cleanly without losing blocks.
	var many []map[string]any
	for i := 0; i < 65; i++ {
		many = append(many, sectionBlock("mrkdwn", fmt.Sprintf("block %d", i)))
	}
	pages := BlockPages(many)
	if len(pages) != 2 || len(pages[0]) != 50 || len(pages[1]) != 15 {
		t.Fatalf("unexpected pagination: %d pages", len(pages))
	}

	// Delivery pending/failed view.
	dec.Status = "answered"
	dec.Delivery = &api.DecisionDelivery{Status: "pending", Text: "queued reply"}
	delivBlocks := BuildDecisionBlocks(BlockOptions{Decision: dec, Machine: core.Machine{ID: "local", Label: "Mac-3"}, Status: "answered"})
	if !strings.Contains(PageFallback(delivBlocks), "配達待ち") {
		t.Fatalf("expected delivery pending message, got %q", PageFallback(delivBlocks))
	}
}

func TestComputeNotifyPlan(t *testing.T) {
	t.Parallel()
	now := time.UnixMilli(1_700_000_050_000)
	cfg := &config.NotifyJSON{
		Enabled:        true,
		ReachTimeoutMS: 20_000,
		Channels: []config.NotifyChannelJSON{
			{ID: "slack", Send: "unanswered", AfterMS: 180_000, FallbackFor: []string{"android"}},
		},
	}
	dec := makeDecision("d-np")
	dec.CreatedUnixMS = 1_700_000_000_000
	dec.Reach = map[string]api.DecisionReach{
		"android": {State: api.ReachNoClient, AtUnixMS: 1_700_000_001_000},
	}
	if p := ComputeNotifyPlan(cfg, dec, now); p == nil || !p.At.Equal(now) {
		t.Fatalf("expected immediate no_client plan, got %+v", p)
	}
	dec.Reach["android"] = api.DecisionReach{State: api.ReachShown, AtUnixMS: 1_700_000_010_000}
	if p := ComputeNotifyPlan(cfg, dec, now); p == nil || p.At.UnixMilli() != 1_700_000_190_000 {
		t.Fatalf("expected shown+180s plan, got %+v", p)
	}
	dec.Reach = nil
	if p := ComputeNotifyPlan(cfg, dec, now); p == nil || p.At.UnixMilli() != 1_700_000_020_000 {
		t.Fatalf("expected reach timeout fallback, got %+v", p)
	}
}

func TestLocalMediaDecisionPostsWithoutFileDelivery(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	page := filepath.Join(dir, "preview.html")
	video := filepath.Join(dir, "preview.mp4")
	for _, path := range []string{page, video} {
		if err := os.WriteFile(path, []byte("dummy preview"), 0600); err != nil {
			t.Fatal(err)
		}
	}

	// This daemon uses a messaging-only client; it has no file delivery API.
	ms := newMockSlack("C1")
	d := NewDaemon(DaemonOptions{
		Config:       Config{StateDir: dir, PollInterval: time.Hour},
		Slack:        ms,
		BotUserID:    "U_BOT",
		Clock:        newFakeClock(time.Unix(1_700_000_100, 0)),
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return &config.NotifyJSON{}, nil },
	})
	if err := d.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer d.Stop()

	dec := makeDecision("d-preview", api.DecisionOption{ID: "opt1", Label: "Review"})
	body := "HTML: " + page + "\nVideo: " + video
	dec.Body = &body
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "local"}, Decision: &dec})

	ms.mu.Lock()
	defer ms.mu.Unlock()
	if len(ms.order) != 1 || len(ms.posts[ms.order[0]].Blocks) == 0 {
		t.Fatal("expected the usual Slack decision message")
	}
}

func TestReactionGraceSingleMultiRemoveAndNFKC(t *testing.T) {
	t.Parallel()
	fc := newFakeClock(time.Unix(1_700_000_100, 0))
	ms := newMockSlack("C1")
	var ansMu sync.Mutex
	var answers [][]string

	d := NewDaemon(DaemonOptions{
		Config: Config{
			StateDir:     t.TempDir(),
			PollInterval: time.Hour,
			SocketMode:   false,
		},
		Slack:        ms,
		BotUserID:    "U_BOT",
		Clock:        fc,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return &config.NotifyJSON{}, nil },
		RunAnswer: func(_ context.Context, args []string) core.CommandResult {
			ansMu.Lock()
			answers = append(answers, args)
			ansMu.Unlock()
			return core.CommandResult{Code: 0}
		},
	})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := d.Start(ctx); err != nil {
		t.Fatal(err)
	}
	defer d.Stop()

	// 1. Multi-select reaction grace: add :one:, add :three:, remove :one:, let 15s grace expire -> only opt3!
	d1 := makeDecision("d-multi",
		api.DecisionOption{ID: "opt1", Label: "One"},
		api.DecisionOption{ID: "opt2", Label: "Two"},
		api.DecisionOption{ID: "opt3", Label: "Three"},
	)
	d1.MultiSelect = true
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "local"}, Decision: &d1})

	ts1 := ms.order[0]
	d.HandleSocketPayload(map[string]any{
		"type": "event_callback",
		"event": map[string]any{
			"type": "reaction_added", "user": "U1", "reaction": "one", "event_ts": "1700000101.000",
			"item": map[string]any{"type": "message", "ts": ts1},
		},
	})
	fc.Advance(5 * time.Second)
	d.HandleSocketPayload(map[string]any{
		"type": "event_callback",
		"event": map[string]any{
			"type": "reaction_added", "user": "U1", "reaction": "three", "event_ts": "1700000106.000",
			"item": map[string]any{"type": "message", "ts": ts1},
		},
	})
	fc.Advance(5 * time.Second)
	d.HandleSocketPayload(map[string]any{
		"type": "event_callback",
		"event": map[string]any{
			"type": "reaction_removed", "user": "U1", "reaction": "one", "event_ts": "1700000111.000",
			"item": map[string]any{"type": "message", "ts": ts1},
		},
	})
	// Keep message reactions consistent with server truth for finishReaction history read.
	ms.mu.Lock()
	ms.posts[ts1].Reactions = append(ms.posts[ts1].Reactions, SlackReaction{Name: "three", Users: []string{"U1"}})
	ms.mu.Unlock()

	fc.Advance(14 * time.Second)
	ansMu.Lock()
	if len(answers) != 0 {
		t.Fatalf("answer submitted before 15s grace expired: %v", answers)
	}
	ansMu.Unlock()

	fc.Advance(2 * time.Second)
	ansMu.Lock()
	if len(answers) != 1 || !slices.Equal(answers[0], []string{"decision", "answer", "d-multi", "opt3", "--responder", "slack", "--machine", "local"}) {
		t.Fatalf("unexpected multi-select answer: %v", answers)
	}
	ansMu.Unlock()

	// 2. Free-text override during reaction grace + NFKC full-width digits on a third decision.
	d2 := makeDecision("d-text", api.DecisionOption{ID: "o1", Label: "A"})
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "local"}, Decision: &d2})
	ts2 := ms.order[1]
	d.HandleSocketPayload(map[string]any{
		"type": "event_callback",
		"event": map[string]any{
			"type": "reaction_added", "user": "U1", "reaction": "one", "event_ts": "1700000130.000",
			"item": map[string]any{"type": "message", "ts": ts2},
		},
	})
	ms.mu.Lock()
	ms.posts[ts2].Reactions = append(ms.posts[ts2].Reactions, SlackReaction{Name: "one", Users: []string{"U1"}})
	ms.mu.Unlock()

	d.HandleSocketPayload(map[string]any{
		"type": "event_callback",
		"event": map[string]any{
			"type": "message", "user": "U1", "thread_ts": ts2, "ts": "1700000131.000", "text": "custom reply",
		},
	})
	fc.Advance(16 * time.Second)
	ansMu.Lock()
	if len(answers) != 2 || !slices.Equal(answers[1], []string{"decision", "answer", "d-text", "--responder", "slack", "--machine", "local", "--text", "custom reply"}) {
		t.Fatalf("expected free-text override answer, got: %v", answers)
	}
	ansMu.Unlock()

	d3 := makeDecision("d-nfkc",
		api.DecisionOption{ID: "a1", Label: "One"},
		api.DecisionOption{ID: "a2", Label: "Two"},
		api.DecisionOption{ID: "a3", Label: "Three"},
	)
	d3.MultiSelect = true
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "local"}, Decision: &d3})
	ts3 := ms.order[2]
	d.HandleSocketPayload(map[string]any{
		"type": "event_callback",
		"event": map[string]any{
			"type": "message", "user": "U1", "thread_ts": ts3, "ts": "1700000160.000", "text": "１，３",
		},
	})
	ansMu.Lock()
	if len(answers) != 3 || !slices.Equal(answers[2], []string{"decision", "answer", "d-nfkc", "a1", "a3", "--responder", "slack", "--machine", "local"}) {
		t.Fatalf("expected NFKC reply answer, got: %v", answers)
	}
	ansMu.Unlock()
}

func TestPostReuseGuardCoalescingAndMachineReconcile(t *testing.T) {
	t.Parallel()
	fc := newFakeClock(time.Unix(1_700_000_000, 0))
	ms := newMockSlack("C1")
	ms.repliesDelay = 25 * time.Millisecond
	postsFile := filepath.Join(t.TempDir(), "posts.json")

	var lookupStatusMu sync.Mutex
	lookupStatus := "pending"

	d := NewDaemon(DaemonOptions{
		Config: Config{
			StateDir:              t.TempDir(),
			PollInterval:          time.Hour,
			RecreateReuseDuration: time.Minute,
			ReconcileDelay:        2 * time.Second,
		},
		Slack:        ms,
		BotUserID:    "U_BOT",
		Clock:        fc,
		PostsPath:    postsFile,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return &config.NotifyJSON{}, nil },
		GetDecision: func(_ context.Context, _, id string) (api.Decision, error) {
			lookupStatusMu.Lock()
			st := lookupStatus
			lookupStatusMu.Unlock()
			dec := makeDecision(id, api.DecisionOption{ID: "ok", Label: "OK"})
			dec.Status = st
			return dec, nil
		},
	})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := d.Start(ctx); err != nil {
		t.Fatal(err)
	}
	defer d.Stop()

	// Cancel -> identical question reuses original Slack TS.
	q1 := makeDecision("q1", api.DecisionOption{ID: "ok", Label: "OK"})
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "local"}, Decision: &q1})
	q1Cancel := q1
	q1Cancel.Status = "cancelled"
	d.HandleWatchEvent(core.WatchEvent{Event: "resolved", Machine: core.Machine{ID: "local"}, Decision: &q1Cancel})
	q2 := makeDecision("q2", api.DecisionOption{ID: "ok", Label: "OK"})
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "local"}, Decision: &q2})

	if len(ms.order) != 1 {
		t.Fatalf("expected reused single post for q1->q2, got %d posts", len(ms.order))
	}

	// Same command_guard coalesces onto single post with RepeatCount == 2.
	g1 := api.Decision{
		DecisionID: "g1", Kind: "command_guard", Status: "pending", Title: "Approve?", CreatedUnixMS: 100,
		Origin:  &api.DecisionOrigin{PaneID: "p9", Cwd: "/repo", Command: "ls", Reason: "check"},
		Options: []api.DecisionOption{{ID: "allow", Label: "Allow"}},
	}
	g2 := g1
	g2.DecisionID = "g2"
	g2.CreatedUnixMS = 200
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "mini"}, Decision: &g1})
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "mini"}, Decision: &g2})
	if len(ms.order) != 2 {
		t.Fatalf("expected guard coalesced onto 1 new post (total 2), got %d", len(ms.order))
	}
	guardTS := ms.order[1]
	ms.mu.Lock()
	guardFallback := ms.posts[guardTS].Text
	ms.mu.Unlock()
	if guardFallback == "" {
		t.Fatal("expected guard post fallback text")
	}
	d.mu.Lock()
	repeat := d.entries[core.DecisionKey("mini", "g2")].RepeatCount
	d.mu.Unlock()
	if repeat != 2 {
		t.Fatalf("expected RepeatCount=2, got %d", repeat)
	}

	// machine_down deletes post; machine_up reconciles resolved.
	d.HandleWatchEvent(core.WatchEvent{Event: "machine_down", Machine: core.Machine{ID: "mini"}, Reason: "offline"})
	ms.mu.Lock()
	deleted := ms.posts[guardTS].Deleted
	ms.mu.Unlock()
	if !deleted {
		t.Fatal("expected machine_down to delete guard post")
	}

	lookupStatusMu.Lock()
	lookupStatus = "answered"
	lookupStatusMu.Unlock()
	d.HandleWatchEvent(core.WatchEvent{Event: "machine_up", Machine: core.Machine{ID: "mini"}})
	fc.Advance(3 * time.Second)
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		d.mu.Lock()
		n := len(d.entries)
		d.mu.Unlock()
		// Wait until mini g2 entry is removed by reconcile.
		d.mu.Lock()
		_, stillThere := d.entries[core.DecisionKey("mini", "g2")]
		d.mu.Unlock()
		if !stillThere || n == 0 {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	d.mu.Lock()
	_, stillThere := d.entries[core.DecisionKey("mini", "g2")]
	d.mu.Unlock()
	if stillThere {
		t.Fatal("expected reconciled answered entry to be deleted")
	}
}

func TestDeliverFileAndSaberaNotifyAndGateCheck(t *testing.T) {
	t.Parallel()

	// 1. Fake Slack HTTP server.
	var uploadedBytes []byte
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/chat.postMessage":
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "ts": "1700000999.000"})
		case "/files.getUploadURLExternal":
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "file_id": "F123", "upload_url": srv.URL + "/upload"})
		case "/upload":
			uploadedBytes, _ = io.ReadAll(r.Body)
			w.WriteHeader(http.StatusOK)
		case "/files.completeUploadExternal":
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "files": []map[string]any{{"id": "F123", "title": "notes.txt"}}})
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	// 2. Fake Sabera Unix WebSocket server in /tmp (short path for macOS sun_path limit).
	tmpSockDir, err := os.MkdirTemp("/tmp", "sabera-test-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(tmpSockDir)
	sockPath := filepath.Join(tmpSockDir, "sabera.sock")
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	notifiedCh := make(chan string, 1)
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go handleFakeSaberaConn(conn, notifiedCh)
		}
	}()

	srcFile := filepath.Join(t.TempDir(), "notes.txt")
	if err := os.WriteFile(srcFile, []byte("hello slack"), 0600); err != nil {
		t.Fatal(err)
	}

	cfg := Config{
		Enabled:      true,
		APIBase:      srv.URL,
		SaberaSocket: sockPath,
		NoKeychain:   true,
		NoPass:       true,
	}
	envFn := func(k string) string {
		switch k {
		case "SLACK_BOT_TOKEN":
			return "xoxb-fake-for-test"
		case "SLACK_CHANNEL":
			return "C_TEST"
		}
		return ""
	}
	res, err := DeliverFile(context.Background(), cfg, envFn, srcFile, "", "comment body")
	if err != nil {
		t.Fatalf("DeliverFile failed: %v", err)
	}
	if !res.OK || res.FileID != "F123" || res.MessageTS != "1700000999.000" || !res.Notified || string(uploadedBytes) != "hello slack" {
		t.Fatalf("unexpected DeliverFile result: %+v uploaded=%q", res, string(uploadedBytes))
	}
	select {
	case msg := <-notifiedCh:
		if !strings.Contains(msg, "notes.txt") {
			t.Fatalf("unexpected Sabera notify text: %q", msg)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for Sabera notify")
	}

	// GateCheck allowed_user enforcement.
	if ok, _ := GateCheck(Config{Enabled: true, AllowedUser: "other-user"}, "kazuph"); ok {
		t.Fatal("expected GateCheck false for mismatched user")
	}
	if ok, _ := GateCheck(Config{Enabled: true, AllowedUser: "kazuph"}, "kazuph"); !ok {
		t.Fatal("expected GateCheck true for matching user")
	}
}

func handleFakeSaberaConn(conn net.Conn, notifiedCh chan<- string) {
	defer conn.Close()
	br := bufio.NewReader(conn)
	var wsKey string
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			return
		}
		if strings.HasPrefix(strings.ToLower(line), "sec-websocket-key:") {
			wsKey = strings.TrimSpace(strings.SplitN(line, ":", 2)[1])
		}
		if line == "\r\n" || line == "\n" {
			break
		}
	}
	h := sha1.Sum([]byte(wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))
	accept := base64.StdEncoding.EncodeToString(h[:])
	_, _ = io.WriteString(conn, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: "+accept+"\r\n\r\n")

	for {
		txt, err := wsReadTextMessage(br)
		if err != nil {
			return
		}
		var msg map[string]any
		_ = json.Unmarshal([]byte(txt), &msg)
		switch msg["type"] {
		case "hello":
			_ = writeUnmaskedServerText(conn, `{"type":"link","glasses":"connected"}`)
		case "notify":
			if t, _ := msg["text"].(string); t != "" {
				notifiedCh <- t
			}
			_ = writeUnmaskedServerText(conn, `{"type":"queued"}`)
			return
		}
	}
}

func writeUnmaskedServerText(w io.Writer, text string) error {
	payload := []byte(text)
	var hdr [4]byte
	hdr[0] = 0x81
	if len(payload) < 126 {
		hdr[1] = byte(len(payload))
		_, err := w.Write(append(hdr[:2], payload...))
		return err
	}
	hdr[1] = 126
	binary.BigEndian.PutUint16(hdr[2:4], uint16(len(payload)))
	_, err := w.Write(append(hdr[:4], payload...))
	return err
}

type slackDeleteFailure struct {
	*mockSlack
	err error
}

func (s slackDeleteFailure) DeleteMessage(context.Context, string) error {
	return s.err
}

func TestDeletePostRecognizesWrappedSlackError(t *testing.T) {
	for _, tc := range []struct {
		code    string
		deleted bool
	}{
		{code: "message_not_found", deleted: true},
		{code: "cant_delete_message"},
	} {
		t.Run(tc.code, func(t *testing.T) {
			d := &Daemon{
				slack: slackDeleteFailure{
					mockSlack: newMockSlack("C1"),
					err:       fmt.Errorf("delete request: %w", &APIError{Code: tc.code}),
				},
				log: func(string) {},
			}
			if got := d.deletePostByTS(postRef{Channel: "C1", TS: "1.2"}, func() bool { return true }, nil); got != tc.deleted {
				t.Fatalf("delete result = %t, want %t", got, tc.deleted)
			}
		})
	}
}

func TestCrossDaemonDeduplicationWithRemoteStagger(t *testing.T) {
	t.Parallel()
	start := time.Unix(1_700_000_000, 0)
	fc := newFakeClock(start)
	ms := newMockSlack("C1")
	notifyCfg := &config.NotifyJSON{
		Enabled:        true,
		ReachTimeoutMS: 60_000,
		Channels: []config.NotifyChannelJSON{
			{ID: "slack", Send: "unanswered", AfterMS: 60_000, FallbackFor: []string{"mac-panel"}},
		},
	}

	origin := NewDaemon(DaemonOptions{
		Config: Config{
			StateDir:        t.TempDir(),
			PollInterval:    time.Hour,
			RemotePostDelay: 3 * time.Second,
		},
		Slack:        ms,
		BotUserID:    "U_BOT",
		Clock:        fc,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
	})
	watcher := NewDaemon(DaemonOptions{
		Config: Config{
			StateDir:        t.TempDir(),
			PollInterval:    time.Hour,
			RemotePostDelay: 3 * time.Second,
		},
		Slack:        ms,
		BotUserID:    "U_BOT",
		Clock:        fc,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
	})
	if err := origin.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer origin.Stop()
	if err := watcher.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer watcher.Stop()

	// Both origin (local) and watcher (remote m4-local) receive the same decision.
	dec := makeDecision("dec-shared-1", api.DecisionOption{ID: "1", Label: "Yes"})
	dec.CreatedUnixMS = start.UnixMilli()
	origin.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "local", Label: "m4"}, Decision: &dec})
	watcher.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "m4-local", Label: "m4"}, Decision: &dec})

	// At +60s, origin posts; watcher is still staggered by RemotePostDelay.
	fc.Advance(60 * time.Second)
	ms.mu.Lock()
	if len(ms.order) != 1 {
		ms.mu.Unlock()
		t.Fatalf("expected 1 post at +60s from origin, got %d", len(ms.order))
	}
	originTS := ms.order[0]
	ms.mu.Unlock()

	// At +65s, watcher wakes up, sees origin's post in channel history, and skips posting.
	fc.Advance(5 * time.Second)
	ms.mu.Lock()
	if len(ms.order) != 1 {
		ms.mu.Unlock()
		t.Fatalf("expected watcher to skip duplicate post, got %d posts", len(ms.order))
	}
	ms.mu.Unlock()

	// Resolving removes origin's post cleanly.
	resolved := dec
	resolved.Status = "answered"
	origin.HandleWatchEvent(core.WatchEvent{Event: "resolved", Machine: core.Machine{ID: "local", Label: "m4"}, Decision: &resolved})
	watcher.HandleWatchEvent(core.WatchEvent{Event: "resolved", Machine: core.Machine{ID: "m4-local", Label: "m4"}, Decision: &resolved})
	ms.mu.Lock()
	originPost := ms.posts[originTS]
	deleted := originPost != nil && originPost.Deleted
	ms.mu.Unlock()
	if !deleted {
		t.Fatal("expected origin post to be deleted on resolve")
	}

	// Headless remote host (only watcher runs): watcher still posts after RemotePostDelay.
	headless := makeDecision("dec-headless-1", api.DecisionOption{ID: "1", Label: "Yes"})
	headless.CreatedUnixMS = fc.Now().UnixMilli()
	watcher.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-bench", Label: "linux"}, Decision: &headless})

	fc.Advance(60 * time.Second)
	ms.mu.Lock()
	if len(ms.order) != 1 {
		ms.mu.Unlock()
		t.Fatalf("expected remote post staggered past +60s, got %d posts", len(ms.order))
	}
	ms.mu.Unlock()

	fc.Advance(3 * time.Second)
	ms.mu.Lock()
	if len(ms.order) != 2 {
		ms.mu.Unlock()
		t.Fatalf("expected watcher to post headless remote decision after stagger, got %d posts", len(ms.order))
	}
	ms.mu.Unlock()
}

func TestMessageMatchesDecisionLegacyPagedAndHumanFilter(t *testing.T) {
	t.Parallel()
	// Human message mentioning decision ID must not match.
	human := SlackMessage{
		TS:   "1700000001.000001",
		User: "U_HUMAN",
		Text: "dec-abc",
		Blocks: []map[string]any{
			{"type": "context", "elements": []any{map[string]any{"type": "mrkdwn", "text": "hint  |  ⏱️ 期限: 期限なし  |  dec-abc"}}},
		},
	}
	if messageMatchesDecision(human, "dec-abc", "U_BOT") {
		t.Fatal("human message must not match as bot decision post")
	}

	// Older daemon post without block_id (JSON-unmarshaled []any elements) must match.
	legacy := SlackMessage{
		TS:    "1700000002.000001",
		User:  "U_BOT",
		BotID: "B_BOT",
		Blocks: []map[string]any{
			{"type": "context", "elements": []any{map[string]any{"type": "mrkdwn", "text": "数字リアクションで選択  |  ⏱️ 期限: 期限なし  |  dec-legacy"}}},
		},
	}
	if !messageMatchesDecision(legacy, "dec-legacy", "U_BOT") {
		t.Fatal("legacy bot decision message without block_id must match")
	}

	// Paginated post (>50 blocks): footer is in thread reply, only page-0 header carries block_id.
	paged := SlackMessage{
		TS:    "1700000003.000001",
		User:  "U_BOT",
		BotID: "B_BOT",
		Blocks: []map[string]any{
			{"type": "context", "block_id": "ikesu:dec-paged", "elements": []any{map[string]any{"type": "mrkdwn", "text": "Mac | 【回答待ち】判断待ち"}}},
		},
	}
	if !messageMatchesDecision(paged, "dec-paged", "U_BOT") {
		t.Fatal("paginated bot decision message with block_id must match")
	}

	// Different decision ID must not match as a prefix/substring.
	if messageMatchesDecision(legacy, "dec-leg", "U_BOT") {
		t.Fatal("partial decision ID must not match")
	}
}

func TestSameDaemonDuplicateMachineProfilesDeduplicated(t *testing.T) {
	t.Parallel()
	fc := newFakeClock(time.Unix(1_700_000_000, 0))
	ms := newMockSlack("C1")
	d := NewDaemon(DaemonOptions{
		Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour},
		Slack:        ms,
		BotUserID:    "U_BOT",
		Clock:        fc,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return &config.NotifyJSON{}, nil },
	})
	if err := d.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer d.Stop()

	dec := makeDecision("dec-dual-route", api.DecisionOption{ID: "1", Label: "Yes"})
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "m4-local", Label: "m4-local"}, Decision: &dec})
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "m4-remote", Label: "m4-remote"}, Decision: &dec})

	ms.mu.Lock()
	defer ms.mu.Unlock()
	if len(ms.order) != 1 {
		t.Fatalf("expected 1 post when same decision arrives via two machine profiles, got %d", len(ms.order))
	}
}

func TestMachineDownStopsRouteTimerAndReconcileRespectsRouteTimer(t *testing.T) {
	t.Parallel()
	start := time.Unix(1_700_000_000, 0)
	fc := newFakeClock(start)
	ms := newMockSlack("C1")
	notifyCfg := &config.NotifyJSON{
		Enabled:        true,
		ReachTimeoutMS: 60_000,
		Channels: []config.NotifyChannelJSON{
			{ID: "slack", Send: "unanswered", AfterMS: 60_000, FallbackFor: []string{"mac-panel"}},
		},
	}

	dec := makeDecision("dec-flap", api.DecisionOption{ID: "1", Label: "Yes"})
	dec.CreatedUnixMS = start.UnixMilli()

	d := NewDaemon(DaemonOptions{
		Config: Config{
			StateDir:        t.TempDir(),
			PollInterval:    time.Hour,
			ReconcileDelay:  3 * time.Second,
			RemotePostDelay: 2 * time.Second,
		},
		Slack:        ms,
		BotUserID:    "U_BOT",
		Clock:        fc,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
		GetDecision: func(_ context.Context, _, _ string) (api.Decision, error) {
			return dec, nil
		},
	})
	if err := d.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer d.Stop()

	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "m4", Label: "m4"}, Decision: &dec})
	fc.Advance(10 * time.Second)
	d.HandleWatchEvent(core.WatchEvent{Event: "machine_down", Machine: core.Machine{ID: "m4", Label: "m4"}, Reason: "broken pipe"})
	fc.Advance(2 * time.Second)
	d.HandleWatchEvent(core.WatchEvent{Event: "machine_up", Machine: core.Machine{ID: "m4", Label: "m4"}})
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "m4", Label: "m4"}, Decision: &dec})

	// ReconcileDelay (3s) elapses while RouteTimer is still waiting for 60s+2s.
	fc.Advance(5 * time.Second)
	ms.mu.Lock()
	if len(ms.order) != 0 {
		ms.mu.Unlock()
		t.Fatalf("reconcileMachine must not bypass RouteTimer, got %d posts", len(ms.order))
	}
	ms.mu.Unlock()

	// RouteTimer fires at +62s; old timer from before machine_down must not fire a second post.
	fc.Advance(50 * time.Second)
	ms.mu.Lock()
	if len(ms.order) != 1 {
		ms.mu.Unlock()
		t.Fatalf("expected exactly 1 post after reconnect and timeout, got %d", len(ms.order))
	}
	ms.mu.Unlock()
}

func TestNoClientRemoteStaggerPostsOnceWithoutLoop(t *testing.T) {
	t.Parallel()
	start := time.Unix(1_700_000_000, 0)
	fc := newFakeClock(start)
	ms := newMockSlack("C1")
	notifyCfg := &config.NotifyJSON{
		Enabled:        true,
		ReachTimeoutMS: 60_000,
		Channels: []config.NotifyChannelJSON{
			{ID: "slack", Send: "unanswered", AfterMS: 60_000, FallbackFor: []string{"mac-panel"}},
		},
	}

	d := NewDaemon(DaemonOptions{
		Config: Config{
			StateDir:        t.TempDir(),
			PollInterval:    time.Hour,
			RemotePostDelay: 3 * time.Second,
		},
		Slack:        ms,
		BotUserID:    "U_BOT",
		Clock:        fc,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
	})
	if err := d.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer d.Stop()

	dec := makeDecision("dec-noclient", api.DecisionOption{ID: "1", Label: "Yes"})
	dec.CreatedUnixMS = start.UnixMilli()
	dec.Reach = map[string]api.DecisionReach{
		"mac-panel": {State: api.ReachNoClient, AtUnixMS: start.UnixMilli()},
	}
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "m4", Label: "m4"}, Decision: &dec})

	ms.mu.Lock()
	if len(ms.order) != 0 {
		ms.mu.Unlock()
		t.Fatalf("expected remote no_client to stagger, got %d posts", len(ms.order))
	}
	ms.mu.Unlock()

	fc.Advance(3 * time.Second)
	ms.mu.Lock()
	if len(ms.order) != 1 {
		ms.mu.Unlock()
		t.Fatalf("expected 1 post after remote stagger, got %d", len(ms.order))
	}
	ms.mu.Unlock()
}

func TestClientRecentMessagesDecodesBlocks(t *testing.T) {
	t.Parallel()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/conversations.history" || r.Method != http.MethodGet {
			t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		if r.URL.Query().Get("channel") != "C1" || r.URL.Query().Get("limit") != "30" {
			t.Errorf("unexpected query: %s", r.URL.RawQuery)
		}
		if err := json.NewEncoder(w).Encode(map[string]any{
			"ok": true,
			"messages": []map[string]any{
				{
					"ts":     "1700000100.000001",
					"user":   "U_BOT",
					"bot_id": "B1",
					"blocks": []map[string]any{
						{"type": "context", "block_id": "ikesu:dec-http-1", "elements": []map[string]any{{"type": "mrkdwn", "text": "Mac"}}},
					},
				},
			},
		}); err != nil {
			t.Error(err)
		}
	}))
	defer srv.Close()

	c := NewClient("xoxb-test", "", "C1", srv.URL)
	msgs, err := c.RecentMessages(context.Background(), RecentMessagesLimit)
	if err != nil {
		t.Fatalf("RecentMessages failed: %v", err)
	}
	if len(msgs) != 1 || !messageMatchesDecision(msgs[0], "dec-http-1", "U_BOT") {
		t.Fatalf("expected RecentMessages result to match dec-http-1, got %+v", msgs)
	}
}

type hookSlack struct {
	*mockSlack
	recentErr error
	onPost    func(text string, blocks []map[string]any)
	onReplies func(threadTS string)
	onMessage func(ts string, next func() (*SlackMessage, error)) (*SlackMessage, error)
}

func (h *hookSlack) Message(ctx context.Context, ts string) (*SlackMessage, error) {
	if h.onMessage != nil {
		return h.onMessage(ts, func() (*SlackMessage, error) {
			return h.mockSlack.Message(ctx, ts)
		})
	}
	return h.mockSlack.Message(ctx, ts)
}

func (h *hookSlack) RecentMessages(ctx context.Context, limit int) ([]SlackMessage, error) {
	if h.recentErr != nil {
		return nil, h.recentErr
	}
	return h.mockSlack.RecentMessages(ctx, limit)
}

func (h *hookSlack) PostMessage(ctx context.Context, text string, blocks []map[string]any) (string, error) {
	if h.onPost != nil {
		h.onPost(text, blocks)
	}
	return h.mockSlack.PostMessage(ctx, text, blocks)
}

func (h *hookSlack) Replies(ctx context.Context, threadTS string) ([]SlackMessage, error) {
	if h.onReplies != nil {
		h.onReplies(threadTS)
	}
	return h.mockSlack.Replies(ctx, threadTS)
}

func TestSameDaemonDuplicateMachineProfilesNoLogSpamAndFailover(t *testing.T) {
	t.Parallel()
	fc := newFakeClock(time.Unix(1_700_000_000, 0))
	ms := newMockSlack("C1")
	var logMu sync.Mutex
	var logs []string
	d := NewDaemon(DaemonOptions{
		Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour},
		Slack:        ms,
		BotUserID:    "U_BOT",
		Clock:        fc,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return &config.NotifyJSON{}, nil },
		Log: func(msg string) {
			logMu.Lock()
			logs = append(logs, msg)
			logMu.Unlock()
		},
	})
	if err := d.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer d.Stop()

	countSkipLogs := func(did string) int {
		logMu.Lock()
		defer logMu.Unlock()
		n := 0
		for _, line := range logs {
			if strings.Contains(line, "別マシン経路で Slack へ投稿済みのためスキップ: "+did) {
				n++
			}
		}
		return n
	}

	// Case 1: Repeated onUpdated and primary resolve must not spam logs or repost.
	dec1 := makeDecision("dec-dup-resolve", api.DecisionOption{ID: "1", Label: "Yes"})
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "m4-local", Label: "m4-local"}, Decision: &dec1})
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "m4-remote", Label: "m4-remote"}, Decision: &dec1})
	for i := 0; i < 5; i++ {
		updated := dec1
		updated.Title = fmt.Sprintf("updated %d", i)
		d.HandleWatchEvent(core.WatchEvent{Event: "updated", Machine: core.Machine{ID: "m4-remote", Label: "m4-remote"}, Decision: &updated})
	}
	if got := countSkipLogs("dec-dup-resolve"); got != 1 {
		t.Fatalf("expected exactly 1 skip log, got %d", got)
	}
	resolved := dec1
	resolved.Status = "answered"
	d.HandleWatchEvent(core.WatchEvent{Event: "resolved", Machine: core.Machine{ID: "m4-local", Label: "m4-local"}, Decision: &resolved})
	d.HandleWatchEvent(core.WatchEvent{Event: "updated", Machine: core.Machine{ID: "m4-remote", Label: "m4-remote"}, Decision: &dec1})
	ms.mu.Lock()
	postsAfterResolve := len(ms.order)
	ms.mu.Unlock()
	if postsAfterResolve != 1 {
		t.Fatalf("expected secondary profile not to repost after primary resolved, got %d posts", postsAfterResolve)
	}
	d.HandleWatchEvent(core.WatchEvent{Event: "resolved", Machine: core.Machine{ID: "m4-remote", Label: "m4-remote"}, Decision: &resolved})

	// Case 2: Primary machine_down deletes its post and fails over to secondary profile.
	dec2 := makeDecision("dec-dup-failover", api.DecisionOption{ID: "1", Label: "Yes"})
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "m4-local", Label: "m4-local"}, Decision: &dec2})
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "m4-remote", Label: "m4-remote"}, Decision: &dec2})
	ms.mu.Lock()
	if len(ms.order) != 2 {
		ms.mu.Unlock()
		t.Fatalf("expected 2 total posts before failover, got %d", len(ms.order))
	}
	primaryTS := ms.order[1]
	ms.mu.Unlock()

	d.HandleWatchEvent(core.WatchEvent{Event: "machine_down", Machine: core.Machine{ID: "m4-local", Label: "m4-local"}, Reason: "lost"})
	ms.mu.Lock()
	primaryPost := ms.posts[primaryTS]
	primaryDeleted := primaryPost != nil && primaryPost.Deleted
	postCountAfterFailover := len(ms.order)
	var failoverTS string
	if postCountAfterFailover == 3 {
		failoverTS = ms.order[2]
	}
	ms.mu.Unlock()
	if !primaryDeleted {
		t.Fatal("expected primary post to be deleted on machine_down")
	}
	if postCountAfterFailover != 3 {
		t.Fatalf("expected secondary profile to fail over and post once (3 total), got %d", postCountAfterFailover)
	}
	ms.mu.Lock()
	failoverPost := ms.posts[failoverTS]
	failoverDeleted := failoverPost == nil || failoverPost.Deleted
	ms.mu.Unlock()
	if failoverDeleted {
		t.Fatal("expected failover post to remain active")
	}
}

func TestInFlightPostMessageRaceWithMachineDownAndReconnect(t *testing.T) {
	t.Parallel()
	fc := newFakeClock(time.Unix(1_700_000_000, 0))
	ms := newMockSlack("C1")
	firstStarted := make(chan struct{}, 1)
	releaseFirst := make(chan struct{})
	var postCallMu sync.Mutex
	postCalls := 0
	hs := &hookSlack{
		mockSlack: ms,
		onPost: func(string, []map[string]any) {
			postCallMu.Lock()
			postCalls++
			call := postCalls
			postCallMu.Unlock()
			if call == 1 {
				firstStarted <- struct{}{}
				<-releaseFirst
			}
		},
	}

	d := NewDaemon(DaemonOptions{
		Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour},
		Slack:        hs,
		BotUserID:    "U_BOT",
		Clock:        fc,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return &config.NotifyJSON{}, nil },
	})
	if err := d.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer d.Stop()
	// Flush pending onMachineUp reconcile timer on fakeClock before Stop waits on d.wg.
	defer fc.Advance(5 * time.Second)

	dec := makeDecision("dec-inflight-down", api.DecisionOption{ID: "1", Label: "Yes"})
	doneFirst := make(chan struct{})
	go func() {
		defer close(doneFirst)
		d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "m4", Label: "m4"}, Decision: &dec})
	}()

	<-firstStarted
	d.HandleWatchEvent(core.WatchEvent{Event: "machine_down", Machine: core.Machine{ID: "m4", Label: "m4"}, Reason: "dropped"})
	d.HandleWatchEvent(core.WatchEvent{Event: "machine_up", Machine: core.Machine{ID: "m4", Label: "m4"}})

	doneSecond := make(chan struct{})
	go func() {
		defer close(doneSecond)
		d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "m4", Label: "m4"}, Decision: &dec})
	}()
	// Wait until eNew has replaced the evicted entry before releasing the in-flight PostMessage.
	key := core.DecisionKey("m4", dec.DecisionID)
	deadline := time.Now().Add(2 * time.Second)
	for {
		d.mu.Lock()
		replaced := d.entries[key] != nil
		d.mu.Unlock()
		if replaced {
			break
		}
		if time.Now().After(deadline) {
			close(releaseFirst)
			<-doneFirst
			<-doneSecond
			t.Fatal("timed out waiting for replacement entry to be registered")
		}
		time.Sleep(time.Millisecond)
	}
	close(releaseFirst)
	<-doneFirst
	<-doneSecond

	ms.mu.Lock()
	defer ms.mu.Unlock()
	if len(ms.order) != 2 {
		t.Fatalf("expected stale post + replacement post (2 total), got %d", len(ms.order))
	}
	staleTS, newTS := ms.order[0], ms.order[1]
	d.mu.Lock()
	stored := d.posts[core.DecisionKey("m4", dec.DecisionID)]
	d.mu.Unlock()
	if stored == nil || stored.TS != newTS {
		t.Fatalf("expected stored post to be replacement %s, got %+v", newTS, stored)
	}
	stalePost := ms.posts[staleTS]
	if stalePost == nil || !stalePost.Deleted {
		t.Fatalf("expected stale post %s to be deleted", staleTS)
	}
	newPost := ms.posts[newTS]
	if newPost == nil || newPost.Deleted {
		t.Fatalf("expected replacement post %s to stay active", newTS)
	}
}

func TestInFlightPostMessageRaceWithResolved(t *testing.T) {
	t.Parallel()
	for _, status := range []string{"answered", "cancelled"} {
		t.Run(status, func(t *testing.T) {
			t.Parallel()
			fc := newFakeClock(time.Unix(1_700_000_000, 0))
			ms := newMockSlack("C1")
			started := make(chan struct{}, 1)
			release := make(chan struct{})
			hs := &hookSlack{
				mockSlack: ms,
				onPost: func(string, []map[string]any) {
					started <- struct{}{}
					<-release
				},
			}
			d := NewDaemon(DaemonOptions{
				Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour},
				Slack:        hs,
				BotUserID:    "U_BOT",
				Clock:        fc,
				Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
				GlassesState: func(context.Context) string { return "" },
				NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return &config.NotifyJSON{}, nil },
			})
			if err := d.Start(context.Background()); err != nil {
				t.Fatal(err)
			}
			defer d.Stop()

			dec := makeDecision("dec-inflight-"+status, api.DecisionOption{ID: "1", Label: "Yes"})
			done := make(chan struct{})
			go func() {
				defer close(done)
				d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "m4", Label: "m4"}, Decision: &dec})
			}()

			<-started
			resolved := dec
			resolved.Status = status
			d.HandleWatchEvent(core.WatchEvent{Event: "resolved", Machine: core.Machine{ID: "m4", Label: "m4"}, Decision: &resolved})
			close(release)
			<-done

			ms.mu.Lock()
			if len(ms.order) != 1 || !ms.posts[ms.order[0]].Deleted {
				ms.mu.Unlock()
				t.Fatalf("expected in-flight post to be deleted on %s, order=%v", status, ms.order)
			}
			ms.mu.Unlock()

			d.mu.Lock()
			stored := d.posts[core.DecisionKey("m4", dec.DecisionID)]
			reusable := len(d.reusablePosts)
			d.mu.Unlock()
			if stored != nil {
				t.Fatalf("expected no stored post after %s race, got %+v", status, stored)
			}
			if reusable != 0 {
				t.Fatalf("expected no reusable post after %s race, got %d", status, reusable)
			}
		})
	}
}

func TestReusedAndCoalescedPostsDeduplicatedAcrossDaemons(t *testing.T) {
	t.Parallel()
	start := time.Unix(1_700_000_000, 0)
	fc := newFakeClock(start)
	ms := newMockSlack("C1")
	cancelDeleteEntered := make(chan struct{}, 1)
	releaseCancelDelete := make(chan struct{})
	var blockRepliesOnce sync.Once
	hs := &hookSlack{
		mockSlack: ms,
		onReplies: func(string) {
			blockRepliesOnce.Do(func() {
				cancelDeleteEntered <- struct{}{}
				<-releaseCancelDelete
			})
		},
	}
	notifyCfg := &config.NotifyJSON{
		Enabled:        true,
		ReachTimeoutMS: 60_000,
		Channels: []config.NotifyChannelJSON{
			{ID: "slack", Send: "unanswered", AfterMS: 60_000, FallbackFor: []string{"mac-panel"}},
		},
	}

	newTestDaemon := func() *Daemon {
		return NewDaemon(DaemonOptions{
			Config: Config{
				StateDir:              t.TempDir(),
				PollInterval:          time.Hour,
				RemotePostDelay:       3 * time.Second,
				RecreateReuseDuration: 120 * time.Second,
			},
			Slack:        hs,
			BotUserID:    "U_BOT",
			Clock:        fc,
			Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
			GlassesState: func(context.Context) string { return "" },
			NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
		})
	}
	origin := newTestDaemon()
	watcher := newTestDaemon()
	if err := origin.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer origin.Stop()
	if err := watcher.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer watcher.Stop()

	noClientReach := func(atMS int64) map[string]api.DecisionReach {
		return map[string]api.DecisionReach{
			"mac-panel": {State: api.ReachNoClient, AtUnixMS: atMS},
		}
	}

	// Scenario 1: Cancelled post reused for a new decision updates block_id so watcher skips.
	oldDec := makeDecision("dec-reuse-old", api.DecisionOption{ID: "1", Label: "Yes"})
	oldDec.CreatedUnixMS = fc.Now().UnixMilli()
	oldDec.Origin = &api.DecisionOrigin{PaneID: "pane-1"}
	oldDec.Reach = noClientReach(fc.Now().UnixMilli())
	origin.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "local", Label: "m4"}, Decision: &oldDec})

	cancelled := oldDec
	cancelled.Status = "cancelled"
	origin.HandleWatchEvent(core.WatchEvent{Event: "resolved", Machine: core.Machine{ID: "local", Label: "m4"}, Decision: &cancelled})
	<-cancelDeleteEntered

	// Create newDec on origin in a goroutine because takeReusablePost waits for CleanupDone.
	newDec := makeDecision("dec-reuse-new", api.DecisionOption{ID: "1", Label: "Yes"})
	newDec.CreatedUnixMS = fc.Now().UnixMilli()
	newDec.Origin = &api.DecisionOrigin{PaneID: "pane-1"}
	newDec.Reach = noClientReach(fc.Now().UnixMilli())
	reusedDone := make(chan struct{})
	go func() {
		defer close(reusedDone)
		origin.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "local", Label: "m4"}, Decision: &newDec})
	}()

	// Wait until takeReusablePost claims the reusable post before letting the cancel delete proceed.
	deadline := time.Now().Add(2 * time.Second)
	for {
		origin.mu.Lock()
		claimed := len(origin.reusablePosts) == 0
		origin.mu.Unlock()
		if claimed {
			break
		}
		if time.Now().After(deadline) {
			close(releaseCancelDelete)
			<-reusedDone
			t.Fatal("timed out waiting for reusable post to be claimed")
		}
		time.Sleep(time.Millisecond)
	}
	close(releaseCancelDelete)
	<-reusedDone

	watcher.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "m4-local", Label: "m4"}, Decision: &newDec})
	fc.Advance(5 * time.Second)
	ms.mu.Lock()
	if len(ms.order) != 1 {
		ms.mu.Unlock()
		t.Fatalf("expected reused post with updated block_id to prevent watcher duplicate, got %d posts", len(ms.order))
	}
	reusedPost := ms.posts[ms.order[0]]
	if reusedPost == nil || !messageMatchesDecision(SlackMessage{TS: ms.order[0], User: "U_BOT", BotID: "B_BOT", Blocks: reusedPost.Blocks}, "dec-reuse-new", "U_BOT") {
		ms.mu.Unlock()
		t.Fatal("expected reused post block_id to match dec-reuse-new")
	}
	ms.mu.Unlock()

	// Scenario 2: Coalesced command_guard updates block_id so watcher skips.
	makeGuard := func(id string, createdMS int64) api.Decision {
		d := makeDecision(id, api.DecisionOption{ID: "allow", Label: "Allow"})
		d.Kind = "command_guard"
		d.CreatedUnixMS = createdMS
		d.Reach = noClientReach(createdMS)
		d.Origin = &api.DecisionOrigin{
			PaneID:        "pane-guard",
			Cwd:           "/tmp",
			Command:       "rm -rf build",
			TargetCommand: "rm -rf build",
			Reason:        "dangerous",
		}
		return d
	}
	g1 := makeGuard("dec-guard-1", fc.Now().UnixMilli())
	origin.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "local", Label: "m4"}, Decision: &g1})

	g2 := makeGuard("dec-guard-2", fc.Now().UnixMilli())
	origin.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "local", Label: "m4"}, Decision: &g2})
	watcher.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "m4-local", Label: "m4"}, Decision: &g2})

	fc.Advance(5 * time.Second)
	ms.mu.Lock()
	defer ms.mu.Unlock()
	if len(ms.order) != 2 {
		t.Fatalf("expected coalesced guard post to prevent watcher duplicate (2 total), got %d posts", len(ms.order))
	}
	guardPost := ms.posts[ms.order[1]]
	if guardPost == nil || !messageMatchesDecision(SlackMessage{TS: ms.order[1], User: "U_BOT", BotID: "B_BOT", Blocks: guardPost.Blocks}, "dec-guard-2", "U_BOT") {
		t.Fatalf("expected coalesced guard post block_id to match dec-guard-2")
	}
}

func TestRecentMessagesFailOpenAndMessageMatchingEdgeCases(t *testing.T) {
	t.Parallel()
	// Fail-open when RecentMessages returns an error.
	ms := newMockSlack("C1")
	hs := &hookSlack{mockSlack: ms, recentErr: fmt.Errorf("slack temporarily unavailable")}
	d := NewDaemon(DaemonOptions{
		Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour},
		Slack:        hs,
		BotUserID:    "U_BOT",
		Clock:        newFakeClock(time.Unix(1_700_000_000, 0)),
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return &config.NotifyJSON{}, nil },
	})
	if err := d.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer d.Stop()

	dec := makeDecision("dec-failopen", api.DecisionOption{ID: "1", Label: "Yes"})
	d.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "local", Label: "m4"}, Decision: &dec})
	ms.mu.Lock()
	count := len(ms.order)
	ms.mu.Unlock()
	if count != 1 {
		t.Fatalf("expected fail-open post when RecentMessages fails, got %d posts", count)
	}

	// messageMatchesDecision edge cases: tombstones, deleted, thread replies, and thread parent.
	baseBlocks := []map[string]any{
		{"type": "context", "block_id": "ikesu:dec-edge", "elements": []any{map[string]any{"type": "mrkdwn", "text": "Mac"}}},
	}
	cases := []struct {
		name string
		msg  SlackMessage
		want bool
	}{
		{"tombstone", SlackMessage{TS: "1.1", User: "U_BOT", BotID: "B1", Subtype: "tombstone", Blocks: baseBlocks}, false},
		{"message_deleted", SlackMessage{TS: "1.2", User: "U_BOT", BotID: "B1", Subtype: "message_deleted", Blocks: baseBlocks}, false},
		{"thread_reply", SlackMessage{TS: "1.3", ThreadTS: "1.0", User: "U_BOT", BotID: "B1", Blocks: baseBlocks}, false},
		{"thread_parent", SlackMessage{TS: "1.4", ThreadTS: "1.4", User: "U_BOT", BotID: "B1", Blocks: baseBlocks}, true},
	}
	for _, tc := range cases {
		if got := messageMatchesDecision(tc.msg, "dec-edge", "U_BOT"); got != tc.want {
			t.Errorf("%s: got %t, want %t", tc.name, got, tc.want)
		}
	}

	// Client.RecentMessages handling of empty messages array vs missing messages key.
	var body string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		if _, err := io.WriteString(w, body); err != nil {
			t.Error(err)
		}
	}))
	defer srv.Close()
	c := NewClient("xoxb-test", "", "C1", srv.URL)

	body = `{"ok":true,"messages":[]}`
	msgs, err := c.RecentMessages(context.Background(), 10)
	if err != nil || len(msgs) != 0 {
		t.Fatalf("empty messages: got msgs=%+v err=%v, want empty nil", msgs, err)
	}

	body = `{"ok":true}`
	if _, err := c.RecentMessages(context.Background(), 10); err == nil {
		t.Fatal("missing messages key: expected error, got nil")
	}

	body = `{"ok":true,"messages":null}`
	if _, err := c.RecentMessages(context.Background(), 10); err == nil {
		t.Fatal("null messages key: expected error, got nil")
	}

	// Client.Message treats a mismatched older ts from conversations.history as ErrMessageNotFound,
	// and rejects missing/null messages as a generic error (not ErrMessageNotFound).
	body = `{"ok":true,"messages":[{"ts":"1700000099.000001","text":"older"}]}`
	if _, err := c.Message(context.Background(), "1700000100.000001"); !errors.Is(err, ErrMessageNotFound) {
		t.Fatalf("mismatched ts: got err=%v, want ErrMessageNotFound", err)
	}
	body = `{"ok":true}`
	if _, err := c.Message(context.Background(), "1700000100.000001"); err == nil || errors.Is(err, ErrMessageNotFound) {
		t.Fatalf("missing messages key: got err=%v, want non-not-found error", err)
	}
	body = `{"ok":true,"messages":null}`
	if _, err := c.Message(context.Background(), "1700000100.000001"); err == nil || errors.Is(err, ErrMessageNotFound) {
		t.Fatalf("null messages key: got err=%v, want non-not-found error", err)
	}
}

func TestExternalPostCheckFailoverOnMachineDown(t *testing.T) {
	t.Parallel()
	t.Run("deleted_post_failover", func(t *testing.T) {
		t.Parallel()
		start := time.Unix(1_700_000_000, 0)
		fc := newFakeClock(start)
		ms := newMockSlack("C1")
		notifyCfg := &config.NotifyJSON{
			Enabled:        true,
			ReachTimeoutMS: 60_000,
			Channels: []config.NotifyChannelJSON{
				{ID: "slack", Send: "unanswered", AfterMS: 60_000, FallbackFor: []string{"mac-panel"}},
			},
		}
		dec := makeDecision("dec-ext-failover", api.DecisionOption{ID: "1", Label: "Yes"})
		dec.CreatedUnixMS = start.UnixMilli()
		newWatcher := func(remoteDelay time.Duration) *Daemon {
			return NewDaemon(DaemonOptions{
				Config: Config{
					StateDir:        t.TempDir(),
					PollInterval:    time.Hour,
					RemotePostDelay: remoteDelay,
				},
				Slack:        ms,
				BotUserID:    "U_BOT",
				Clock:        fc,
				Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
				GetDecision:  func(context.Context, string, string) (api.Decision, error) { return dec, nil },
				GlassesState: func(context.Context) string { return "" },
				NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
			})
		}
		watcherA := newWatcher(2 * time.Second)
		watcherB := newWatcher(4 * time.Second)
		if err := watcherA.Start(context.Background()); err != nil {
			t.Fatal(err)
		}
		defer watcherA.Stop()
		if err := watcherB.Start(context.Background()); err != nil {
			t.Fatal(err)
		}
		defer watcherB.Stop()

		watcherA.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
		watcherB.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})

		// At +62s, watcherA posts. At +64s, watcherB sees watcherA's post and marks ExternallyPosted.
		fc.Advance(62 * time.Second)
		ms.mu.Lock()
		if len(ms.order) != 1 {
			ms.mu.Unlock()
			t.Fatalf("expected 1 post from watcherA at +62s, got %d", len(ms.order))
		}
		firstTS := ms.order[0]
		ms.mu.Unlock()

		fc.Advance(2 * time.Second)
		ms.mu.Lock()
		if len(ms.order) != 1 {
			ms.mu.Unlock()
			t.Fatalf("expected watcherB to skip duplicate at +64s, got %d", len(ms.order))
		}
		ms.mu.Unlock()

		// A second profile on watcherB inherits ExternallyPosted and its TS.
		watcherB.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1-alt", Label: "linux-alt"}, Decision: &dec})

		// Only watcherA loses connection and deletes its post.
		watcherA.HandleWatchEvent(core.WatchEvent{Event: "machine_down", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Reason: "lost"})
		ms.mu.Lock()
		firstDeleted := ms.posts[firstTS] != nil && ms.posts[firstTS].Deleted
		ms.mu.Unlock()
		if !firstDeleted {
			t.Fatal("expected watcherA post to be deleted on machine_down")
		}

		// After ExternalPostCheckInterval, watcherB detects deletion and reposts exactly once.
		fc.Advance(ExternalPostCheckInterval)
		ms.mu.Lock()
		defer ms.mu.Unlock()
		active := 0
		for _, ts := range ms.order {
			if p := ms.posts[ts]; p != nil && !p.Deleted {
				active++
			}
		}
		if len(ms.order) != 2 || active != 1 {
			t.Fatalf("expected 2 total posts and 1 active post after failover, got total=%d active=%d", len(ms.order), active)
		}
	})

	t.Run("inherited_profile_alone_recovers", func(t *testing.T) {
		t.Parallel()
		start := time.Unix(1_700_000_000, 0)
		fc := newFakeClock(start)
		ms := newMockSlack("C1")
		notifyCfg := &config.NotifyJSON{
			Enabled:        true,
			ReachTimeoutMS: 60_000,
			Channels: []config.NotifyChannelJSON{
				{ID: "slack", Send: "unanswered", AfterMS: 60_000, FallbackFor: []string{"mac-panel"}},
			},
		}
		dec := makeDecision("dec-ext-inherit-solo", api.DecisionOption{ID: "1", Label: "Yes"})
		dec.CreatedUnixMS = start.UnixMilli()
		newWatcher := func(remoteDelay time.Duration) *Daemon {
			return NewDaemon(DaemonOptions{
				Config: Config{
					StateDir:        t.TempDir(),
					PollInterval:    time.Hour,
					RemotePostDelay: remoteDelay,
				},
				Slack:        ms,
				BotUserID:    "U_BOT",
				Clock:        fc,
				Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
				GetDecision:  func(context.Context, string, string) (api.Decision, error) { return dec, nil },
				GlassesState: func(context.Context) string { return "" },
				NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
			})
		}
		watcherA := newWatcher(2 * time.Second)
		watcherB := newWatcher(4 * time.Second)
		if err := watcherA.Start(context.Background()); err != nil {
			t.Fatal(err)
		}
		defer watcherA.Stop()
		if err := watcherB.Start(context.Background()); err != nil {
			t.Fatal(err)
		}
		defer watcherB.Stop()

		watcherA.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
		watcherB.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
		fc.Advance(64 * time.Second)

		// Alternate profile inherits external ts; then watcherB's original profile goes down.
		watcherB.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1-alt", Label: "linux-alt"}, Decision: &dec})
		watcherB.HandleWatchEvent(core.WatchEvent{Event: "machine_down", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Reason: "lost"})
		watcherA.HandleWatchEvent(core.WatchEvent{Event: "machine_down", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Reason: "lost"})

		fc.Advance(ExternalPostCheckInterval)
		ms.mu.Lock()
		defer ms.mu.Unlock()
		active := 0
		for _, ts := range ms.order {
			if p := ms.posts[ts]; p != nil && !p.Deleted {
				active++
			}
		}
		if len(ms.order) != 2 || active != 1 {
			t.Fatalf("expected inherited profile alone to recover with 1 active post, got total=%d active=%d", len(ms.order), active)
		}
	})

	t.Run("tombstone_triggers_repost", func(t *testing.T) {
		t.Parallel()
		start := time.Unix(1_700_000_000, 0)
		fc := newFakeClock(start)
		ms := newMockSlack("C1")
		var mu sync.Mutex
		tombstoneTS := ""
		hs := &hookSlack{
			mockSlack: ms,
			onMessage: func(ts string, next func() (*SlackMessage, error)) (*SlackMessage, error) {
				mu.Lock()
				match := tombstoneTS != "" && ts == tombstoneTS
				mu.Unlock()
				if match {
					return &SlackMessage{TS: ts, Subtype: "tombstone"}, nil
				}
				return next()
			},
		}
		notifyCfg := &config.NotifyJSON{
			Enabled:        true,
			ReachTimeoutMS: 60_000,
			Channels: []config.NotifyChannelJSON{
				{ID: "slack", Send: "unanswered", AfterMS: 60_000, FallbackFor: []string{"mac-panel"}},
			},
		}
		dec := makeDecision("dec-ext-tombstone", api.DecisionOption{ID: "1", Label: "Yes"})
		dec.CreatedUnixMS = start.UnixMilli()
		watcherA := NewDaemon(DaemonOptions{
			Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour, RemotePostDelay: 2 * time.Second},
			Slack:        ms,
			BotUserID:    "U_BOT",
			Clock:        fc,
			Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
			GetDecision:  func(context.Context, string, string) (api.Decision, error) { return dec, nil },
			GlassesState: func(context.Context) string { return "" },
			NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
		})
		watcherB := NewDaemon(DaemonOptions{
			Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour, RemotePostDelay: 4 * time.Second},
			Slack:        hs,
			BotUserID:    "U_BOT",
			Clock:        fc,
			Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
			GetDecision:  func(context.Context, string, string) (api.Decision, error) { return dec, nil },
			GlassesState: func(context.Context) string { return "" },
			NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
		})
		if err := watcherA.Start(context.Background()); err != nil {
			t.Fatal(err)
		}
		defer watcherA.Stop()
		if err := watcherB.Start(context.Background()); err != nil {
			t.Fatal(err)
		}
		defer watcherB.Stop()

		watcherA.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
		watcherB.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
		fc.Advance(64 * time.Second)

		ms.mu.Lock()
		firstTS := ms.order[0]
		ms.posts[firstTS].Deleted = true
		ms.mu.Unlock()
		mu.Lock()
		tombstoneTS = firstTS
		mu.Unlock()

		fc.Advance(ExternalPostCheckInterval)
		ms.mu.Lock()
		defer ms.mu.Unlock()
		if len(ms.order) != 2 {
			t.Fatalf("expected repost after tombstone, got %d total posts", len(ms.order))
		}
	})
}

func TestExternalPostCheckAPIErrorDoesNotDuplicate(t *testing.T) {
	t.Parallel()
	start := time.Unix(1_700_000_000, 0)
	fc := newFakeClock(start)
	ms := newMockSlack("C1")
	var mu sync.Mutex
	var msgErr error = &APIError{Code: "ratelimited"}
	msgCalls := 0
	hs := &hookSlack{
		mockSlack: ms,
		onMessage: func(_ string, next func() (*SlackMessage, error)) (*SlackMessage, error) {
			mu.Lock()
			msgCalls++
			err := msgErr
			mu.Unlock()
			if err != nil {
				return nil, err
			}
			return next()
		},
	}
	notifyCfg := &config.NotifyJSON{
		Enabled:        true,
		ReachTimeoutMS: 60_000,
		Channels: []config.NotifyChannelJSON{
			{ID: "slack", Send: "unanswered", AfterMS: 60_000, FallbackFor: []string{"mac-panel"}},
		},
	}
	dec := makeDecision("dec-ext-apierr", api.DecisionOption{ID: "1", Label: "Yes"})
	dec.CreatedUnixMS = start.UnixMilli()
	watcherA := NewDaemon(DaemonOptions{
		Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour, RemotePostDelay: 2 * time.Second},
		Slack:        ms,
		BotUserID:    "U_BOT",
		Clock:        fc,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GetDecision:  func(context.Context, string, string) (api.Decision, error) { return dec, nil },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
	})
	watcherB := NewDaemon(DaemonOptions{
		Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour, RemotePostDelay: 4 * time.Second},
		Slack:        hs,
		BotUserID:    "U_BOT",
		Clock:        fc,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GetDecision:  func(context.Context, string, string) (api.Decision, error) { return dec, nil },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
	})
	if err := watcherA.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer watcherA.Stop()
	if err := watcherB.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer watcherB.Stop()

	watcherA.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
	watcherB.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})

	fc.Advance(64 * time.Second)
	// Two check intervals fail with API errors: watcherB must NOT post a duplicate.
	fc.Advance(ExternalPostCheckInterval)
	fc.Advance(ExternalPostCheckInterval)

	mu.Lock()
	calls := msgCalls
	mu.Unlock()
	if calls != 2 {
		t.Fatalf("expected 2 Message checks during API errors, got %d", calls)
	}
	ms.mu.Lock()
	if len(ms.order) != 1 {
		ms.mu.Unlock()
		t.Fatalf("expected no duplicate post on API error, got %d posts", len(ms.order))
	}
	ms.mu.Unlock()

	// Once API recovers and original post is actually deleted, the next 60s check reposts once.
	mu.Lock()
	msgErr = nil
	mu.Unlock()
	watcherA.HandleWatchEvent(core.WatchEvent{Event: "machine_down", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Reason: "lost"})
	fc.Advance(ExternalPostCheckInterval)

	ms.mu.Lock()
	defer ms.mu.Unlock()
	active := 0
	for _, ts := range ms.order {
		if p := ms.posts[ts]; p != nil && !p.Deleted {
			active++
		}
	}
	if len(ms.order) != 2 || active != 1 {
		t.Fatalf("expected failover post after API recovery, got total=%d active=%d", len(ms.order), active)
	}
}

func TestExternalPostCheckRecentErrorHoldsAndAdoptsReplacement(t *testing.T) {
	t.Parallel()
	start := time.Unix(1_700_000_000, 0)
	fc := newFakeClock(start)
	ms := newMockSlack("C1")
	var mu sync.Mutex
	var recentErr error
	hs := &hookSlack{mockSlack: ms}
	// Wrap RecentMessages error dynamically via custom wrapper.
	recentWrapper := &dynamicRecentSlack{
		hookSlack: hs,
		getErr: func() error {
			mu.Lock()
			defer mu.Unlock()
			return recentErr
		},
	}
	notifyCfg := &config.NotifyJSON{
		Enabled:        true,
		ReachTimeoutMS: 60_000,
		Channels: []config.NotifyChannelJSON{
			{ID: "slack", Send: "unanswered", AfterMS: 60_000, FallbackFor: []string{"mac-panel"}},
		},
	}
	dec := makeDecision("dec-ext-recent-err", api.DecisionOption{ID: "1", Label: "Yes"})
	dec.CreatedUnixMS = start.UnixMilli()
	watcherA := NewDaemon(DaemonOptions{
		Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour, RemotePostDelay: 2 * time.Second},
		Slack:        ms,
		BotUserID:    "U_BOT",
		Clock:        fc,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GetDecision:  func(context.Context, string, string) (api.Decision, error) { return dec, nil },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
	})
	watcherB := NewDaemon(DaemonOptions{
		Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour, RemotePostDelay: 4 * time.Second},
		Slack:        recentWrapper,
		BotUserID:    "U_BOT",
		Clock:        fc,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GetDecision:  func(context.Context, string, string) (api.Decision, error) { return dec, nil },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
	})
	if err := watcherA.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer watcherA.Stop()
	if err := watcherB.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer watcherB.Stop()

	watcherA.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
	watcherB.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
	fc.Advance(64 * time.Second)

	// A goes down (deletes T1), comes back up, and posts replacement T2.
	watcherA.HandleWatchEvent(core.WatchEvent{Event: "machine_down", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Reason: "lost"})
	watcherA.HandleWatchEvent(core.WatchEvent{Event: "machine_up", Machine: core.Machine{ID: "linux-1", Label: "linux"}})
	watcherA.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
	fc.Advance(5 * time.Second)

	ms.mu.Lock()
	if len(ms.order) != 2 {
		ms.mu.Unlock()
		t.Fatalf("expected T1 and replacement T2 before B checks, got %d", len(ms.order))
	}
	replacementTS := ms.order[1]
	ms.mu.Unlock()

	// RecentMessages fails with 429 during B's failover check: B must hold (no T3).
	mu.Lock()
	recentErr = &APIError{Code: "ratelimited"}
	mu.Unlock()
	fc.Advance(ExternalPostCheckInterval)
	ms.mu.Lock()
	if len(ms.order) != 2 {
		ms.mu.Unlock()
		t.Fatalf("expected B to hold during RecentMessages 429, got %d posts", len(ms.order))
	}
	ms.mu.Unlock()

	// Once RecentMessages recovers, B adopts T2 without posting T3.
	mu.Lock()
	recentErr = nil
	mu.Unlock()
	fc.Advance(ExternalPostCheckInterval)
	ms.mu.Lock()
	if len(ms.order) != 2 {
		ms.mu.Unlock()
		t.Fatalf("expected B to adopt replacement T2 without posting T3, got %d posts", len(ms.order))
	}
	ms.mu.Unlock()

	watcherB.mu.Lock()
	eB := watcherB.entries[core.DecisionKey("linux-1", dec.DecisionID)]
	gotTS := ""
	if eB != nil {
		gotTS = eB.ExternallyPostedTS
	}
	watcherB.mu.Unlock()
	if gotTS != replacementTS {
		t.Fatalf("expected watcherB to track replacement %s, got %q", replacementTS, gotTS)
	}
}

func TestExternalPostCheckRecentErrorDuringRepostHoldsAndAdoptsReplacement(t *testing.T) {
	t.Parallel()
	start := time.Unix(1_700_000_000, 0)
	fc := newFakeClock(start)
	ms := newMockSlack("C1")
	var mu sync.Mutex
	var recentErr error
	recentWrapper := &dynamicRecentSlack{
		hookSlack: &hookSlack{mockSlack: ms},
		getErr: func() error {
			mu.Lock()
			defer mu.Unlock()
			return recentErr
		},
	}
	dec := makeDecision("dec-ext-repost-recent-err", api.DecisionOption{ID: "1", Label: "Yes"})
	dec.CreatedUnixMS = start.UnixMilli()
	watcherA := NewDaemon(DaemonOptions{
		Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour, RemotePostDelay: 2 * time.Second},
		Slack:        ms,
		BotUserID:    "U_BOT",
		Clock:        fc,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GetDecision:  func(context.Context, string, string) (api.Decision, error) { return dec, nil },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return &config.NotifyJSON{}, nil },
	})
	watcherB := NewDaemon(DaemonOptions{
		Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour, RemotePostDelay: 4 * time.Second},
		Slack:        recentWrapper,
		BotUserID:    "U_BOT",
		Clock:        fc,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GetDecision:  func(context.Context, string, string) (api.Decision, error) { return dec, nil },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return &config.NotifyJSON{}, nil },
	})
	if err := watcherA.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer watcherA.Stop()
	if err := watcherB.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer watcherB.Stop()

	// Step 1: A posts T1 at +2s; B observes T1 at +4s and marks ExternallyPosted. A goes down and deletes T1.
	watcherA.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
	watcherB.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
	fc.Advance(4 * time.Second)
	watcherA.HandleWatchEvent(core.WatchEvent{Event: "machine_down", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Reason: "lost"})

	// Step 2: At +64s, B's external check sees T1 gone, decision pending, history empty, and arms 4s remote delay.
	fc.Advance(ExternalPostCheckInterval)

	// Step 3: 1s into B's 4s wait, A reconnects and posts replacement T2 (at +67s).
	fc.Advance(1 * time.Second)
	watcherA.HandleWatchEvent(core.WatchEvent{Event: "machine_up", Machine: core.Machine{ID: "linux-1", Label: "linux"}})
	watcherA.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
	fc.Advance(2 * time.Second)
	ms.mu.Lock()
	if len(ms.order) != 2 {
		ms.mu.Unlock()
		t.Fatalf("expected T1 and replacement T2 before B's repost timer fires, got %d", len(ms.order))
	}
	replacementTS := ms.order[1]
	ms.mu.Unlock()

	// Step 4: Right when B's 4s repost delay expires, RecentMessages returns 429. B must NOT post T3.
	mu.Lock()
	recentErr = &APIError{Code: "ratelimited"}
	mu.Unlock()
	fc.Advance(1 * time.Second)
	ms.mu.Lock()
	if len(ms.order) != 2 {
		ms.mu.Unlock()
		t.Fatalf("expected failover repost to hold on pre-post RecentMessages 429, got %d posts", len(ms.order))
	}
	ms.mu.Unlock()

	// Step 5: Once RecentMessages recovers, after 60s retry B adopts T2 with no duplicate T3.
	mu.Lock()
	recentErr = nil
	mu.Unlock()
	fc.Advance(ExternalPostCheckInterval)
	ms.mu.Lock()
	if len(ms.order) != 2 {
		ms.mu.Unlock()
		t.Fatalf("expected B to adopt replacement T2 after retry without posting T3, got %d posts", len(ms.order))
	}
	ms.mu.Unlock()

	watcherB.mu.Lock()
	eB := watcherB.entries[core.DecisionKey("linux-1", dec.DecisionID)]
	gotTS := ""
	gotFailover := false
	if eB != nil {
		gotTS = eB.ExternallyPostedTS
		gotFailover = eB.ExternalFailover
	}
	watcherB.mu.Unlock()
	if gotTS != replacementTS || gotFailover {
		t.Fatalf("expected watcherB to track replacement %s with ExternalFailover=false, got ts=%q failover=%t", replacementTS, gotTS, gotFailover)
	}
}

type dynamicRecentSlack struct {
	*hookSlack
	getErr func() error
}

func (d *dynamicRecentSlack) RecentMessages(ctx context.Context, limit int) ([]SlackMessage, error) {
	if err := d.getErr(); err != nil {
		return nil, err
	}
	return d.hookSlack.RecentMessages(ctx, limit)
}

func TestExternalPostCheckSkipsRepostWhenDecisionResolved(t *testing.T) {
	t.Parallel()
	start := time.Unix(1_700_000_000, 0)
	fc := newFakeClock(start)
	ms := newMockSlack("C1")
	var mu sync.Mutex
	msgCalls := 0
	hs := &hookSlack{
		mockSlack: ms,
		onMessage: func(_ string, next func() (*SlackMessage, error)) (*SlackMessage, error) {
			mu.Lock()
			msgCalls++
			mu.Unlock()
			return next()
		},
	}
	notifyCfg := &config.NotifyJSON{
		Enabled:        true,
		ReachTimeoutMS: 60_000,
		Channels: []config.NotifyChannelJSON{
			{ID: "slack", Send: "unanswered", AfterMS: 60_000, FallbackFor: []string{"mac-panel"}},
		},
	}
	dec := makeDecision("dec-ext-missed-resolve", api.DecisionOption{ID: "1", Label: "Yes"})
	dec.CreatedUnixMS = start.UnixMilli()
	answered := dec
	answered.Status = "answered"
	var stateMu sync.Mutex
	currentDec := dec

	watcherA := NewDaemon(DaemonOptions{
		Config:    Config{StateDir: t.TempDir(), PollInterval: time.Hour, RemotePostDelay: 2 * time.Second},
		Slack:     ms,
		BotUserID: "U_BOT",
		Clock:     fc,
		Watch:     func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GetDecision: func(context.Context, string, string) (api.Decision, error) {
			stateMu.Lock()
			defer stateMu.Unlock()
			return currentDec, nil
		},
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
	})
	watcherB := NewDaemon(DaemonOptions{
		Config:    Config{StateDir: t.TempDir(), PollInterval: time.Hour, RemotePostDelay: 4 * time.Second},
		Slack:     hs,
		BotUserID: "U_BOT",
		Clock:     fc,
		Watch:     func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GetDecision: func(context.Context, string, string) (api.Decision, error) {
			stateMu.Lock()
			defer stateMu.Unlock()
			return currentDec, nil
		},
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
	})
	if err := watcherA.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer watcherA.Stop()
	if err := watcherB.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer watcherB.Stop()

	watcherA.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
	watcherB.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
	fc.Advance(64 * time.Second)

	// Decision is answered on A (deleting its post), but B misses resolved and only gets machine_up.
	stateMu.Lock()
	currentDec = answered
	stateMu.Unlock()
	watcherA.HandleWatchEvent(core.WatchEvent{Event: "resolved", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &answered})
	watcherB.HandleWatchEvent(core.WatchEvent{Event: "machine_up", Machine: core.Machine{ID: "linux-1", Label: "linux"}})

	fc.Advance(ExternalPostCheckInterval)
	ms.mu.Lock()
	if len(ms.order) != 1 {
		ms.mu.Unlock()
		t.Fatalf("expected no repost for already-answered decision, got %d posts", len(ms.order))
	}
	ms.mu.Unlock()

	mu.Lock()
	callsAfterCheck := msgCalls
	mu.Unlock()
	fc.Advance(ExternalPostCheckInterval * 2)
	mu.Lock()
	callsLater := msgCalls
	mu.Unlock()
	if callsLater != callsAfterCheck {
		t.Fatalf("expected external check timer to stop after answered getDecision, calls grew %d -> %d", callsAfterCheck, callsLater)
	}
}

func TestExternalPostCheckCoalescedGuardDoesNotResurrect(t *testing.T) {
	t.Parallel()
	start := time.Unix(1_700_000_000, 0)
	fc := newFakeClock(start)
	ms := newMockSlack("C1")
	notifyCfg := &config.NotifyJSON{
		Enabled:        true,
		ReachTimeoutMS: 60_000,
		Channels: []config.NotifyChannelJSON{
			{ID: "slack", Send: "unanswered", AfterMS: 60_000, FallbackFor: []string{"mac-panel"}},
		},
	}
	makeGuard := func(id string, createdMS int64) api.Decision {
		d := makeDecision(id, api.DecisionOption{ID: "allow", Label: "Allow"})
		d.Kind = "command_guard"
		d.CreatedUnixMS = createdMS
		d.Reach = map[string]api.DecisionReach{
			"mac-panel": {State: api.ReachNoClient, AtUnixMS: createdMS},
		}
		d.Origin = &api.DecisionOrigin{
			PaneID:        "pane-guard-ext",
			Cwd:           "/tmp",
			Command:       "rm -rf dist",
			TargetCommand: "rm -rf dist",
			Reason:        "dangerous",
		}
		return d
	}
	g1 := makeGuard("dec-guard-ext-1", start.UnixMilli())
	g2 := makeGuard("dec-guard-ext-2", start.Add(10*time.Second).UnixMilli())
	byID := map[string]api.Decision{g1.DecisionID: g1, g2.DecisionID: g2}

	newWatcher := func(remoteDelay time.Duration) *Daemon {
		return NewDaemon(DaemonOptions{
			Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour, RemotePostDelay: remoteDelay},
			Slack:        ms,
			BotUserID:    "U_BOT",
			Clock:        fc,
			Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
			GetDecision:  func(_ context.Context, _, did string) (api.Decision, error) { return byID[did], nil },
			GlassesState: func(context.Context) string { return "" },
			NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
		})
	}
	watcherA := newWatcher(2 * time.Second)
	watcherB := newWatcher(4 * time.Second)
	if err := watcherA.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer watcherA.Stop()
	if err := watcherB.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer watcherB.Stop()

	// G1 posted by A, externally recorded by B.
	watcherA.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &g1})
	watcherB.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &g1})
	fc.Advance(5 * time.Second)

	// G2 arrives at +10s, coalesces onto A's post T, and B also records G2 on T (superseding G1).
	fc.Advance(5 * time.Second)
	watcherA.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &g2})
	watcherB.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &g2})
	fc.Advance(5 * time.Second)

	watcherB.mu.Lock()
	g1Entry := watcherB.entries[core.DecisionKey("linux-1", g1.DecisionID)]
	g1Superseded := g1Entry != nil && g1Entry.Superseded
	g1TimerCleared := g1Entry != nil && g1Entry.ExternalCheckTimer == nil
	watcherB.mu.Unlock()
	if !g1Superseded || !g1TimerCleared {
		t.Fatalf("expected G1 on watcherB to be superseded with timer cleared immediately, superseded=%t timerCleared=%t", g1Superseded, g1TimerCleared)
	}

	// A goes down and deletes T.
	watcherA.HandleWatchEvent(core.WatchEvent{Event: "machine_down", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Reason: "lost"})

	// Advance past both G1 and G2 check intervals: only G2 must be reposted.
	fc.Advance(ExternalPostCheckInterval * 2)
	ms.mu.Lock()
	defer ms.mu.Unlock()
	var active []*mockPost
	for _, ts := range ms.order {
		if p := ms.posts[ts]; p != nil && !p.Deleted {
			active = append(active, p)
		}
	}
	if len(active) != 1 {
		t.Fatalf("expected exactly 1 active repost (G2 only), got %d active (total %d)", len(active), len(ms.order))
	}
	if !messageMatchesDecision(SlackMessage{TS: active[0].TS, User: "U_BOT", BotID: "B_BOT", Blocks: active[0].Blocks}, g2.DecisionID, "U_BOT") {
		t.Fatalf("expected active repost to be G2 (%s), got blocks=%v", g2.DecisionID, active[0].Blocks)
	}
}

func TestExternalPostCheckConcurrentUpdateRace(t *testing.T) {
	t.Parallel()
	start := time.Unix(1_700_000_000, 0)
	fc := newFakeClock(start)
	ms := newMockSlack("C1")
	notifyCfg := &config.NotifyJSON{
		Enabled:        true,
		ReachTimeoutMS: 60_000,
		Channels: []config.NotifyChannelJSON{
			{ID: "slack", Send: "unanswered", AfterMS: 60_000, FallbackFor: []string{"mac-panel"}},
		},
	}
	dec := makeDecision("dec-ext-race", api.DecisionOption{ID: "1", Label: "Yes"})
	dec.CreatedUnixMS = start.UnixMilli()
	watcherA := NewDaemon(DaemonOptions{
		Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour, RemotePostDelay: 2 * time.Second},
		Slack:        ms,
		BotUserID:    "U_BOT",
		Clock:        fc,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GetDecision:  func(context.Context, string, string) (api.Decision, error) { return dec, nil },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
	})
	watcherB := NewDaemon(DaemonOptions{
		Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour, RemotePostDelay: 4 * time.Second},
		Slack:        ms,
		BotUserID:    "U_BOT",
		Clock:        fc,
		Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GetDecision:  func(context.Context, string, string) (api.Decision, error) { return dec, nil },
		GlassesState: func(context.Context) string { return "" },
		NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
	})
	if err := watcherA.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer watcherA.Stop()
	if err := watcherB.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	defer watcherB.Stop()

	watcherA.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
	watcherB.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
	fc.Advance(64 * time.Second)
	watcherA.HandleWatchEvent(core.WatchEvent{Event: "machine_down", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Reason: "lost"})

	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		for i := 0; i < 50; i++ {
			upd := dec
			upd.Title = fmt.Sprintf("updated-%d", i)
			watcherB.HandleWatchEvent(core.WatchEvent{Event: "updated", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &upd})
		}
	}()
	fc.Advance(ExternalPostCheckInterval)
	wg.Wait()

	ms.mu.Lock()
	defer ms.mu.Unlock()
	active := 0
	for _, ts := range ms.order {
		if p := ms.posts[ts]; p != nil && !p.Deleted {
			active++
		}
	}
	if active != 1 {
		t.Fatalf("expected 1 active post after concurrent updates, got %d", active)
	}
}

func TestExternalPostCheckStopsOnResolved(t *testing.T) {
	t.Parallel()
	for _, status := range []string{"answered", "cancelled"} {
		t.Run(status, func(t *testing.T) {
			t.Parallel()
			start := time.Unix(1_700_000_000, 0)
			fc := newFakeClock(start)
			ms := newMockSlack("C1")
			var mu sync.Mutex
			msgCalls := 0
			hs := &hookSlack{
				mockSlack: ms,
				onMessage: func(_ string, next func() (*SlackMessage, error)) (*SlackMessage, error) {
					mu.Lock()
					msgCalls++
					mu.Unlock()
					return next()
				},
			}
			notifyCfg := &config.NotifyJSON{
				Enabled:        true,
				ReachTimeoutMS: 60_000,
				Channels: []config.NotifyChannelJSON{
					{ID: "slack", Send: "unanswered", AfterMS: 60_000, FallbackFor: []string{"mac-panel"}},
				},
			}
			dec := makeDecision("dec-ext-stop-"+status, api.DecisionOption{ID: "1", Label: "Yes"})
			dec.CreatedUnixMS = start.UnixMilli()
			watcherA := NewDaemon(DaemonOptions{
				Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour, RemotePostDelay: 2 * time.Second},
				Slack:        ms,
				BotUserID:    "U_BOT",
				Clock:        fc,
				Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
				GetDecision:  func(context.Context, string, string) (api.Decision, error) { return dec, nil },
				GlassesState: func(context.Context) string { return "" },
				NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
			})
			watcherB := NewDaemon(DaemonOptions{
				Config:       Config{StateDir: t.TempDir(), PollInterval: time.Hour, RemotePostDelay: 4 * time.Second},
				Slack:        hs,
				BotUserID:    "U_BOT",
				Clock:        fc,
				Watch:        func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
				GetDecision:  func(context.Context, string, string) (api.Decision, error) { return dec, nil },
				GlassesState: func(context.Context) string { return "" },
				NotifyConfig: func(context.Context) (*config.NotifyJSON, error) { return notifyCfg, nil },
			})
			if err := watcherA.Start(context.Background()); err != nil {
				t.Fatal(err)
			}
			defer watcherA.Stop()
			if err := watcherB.Start(context.Background()); err != nil {
				t.Fatal(err)
			}
			defer watcherB.Stop()

			watcherA.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
			watcherB.HandleWatchEvent(core.WatchEvent{Event: "created", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &dec})
			fc.Advance(64 * time.Second)

			resolved := dec
			resolved.Status = status
			watcherA.HandleWatchEvent(core.WatchEvent{Event: "resolved", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &resolved})
			watcherB.HandleWatchEvent(core.WatchEvent{Event: "resolved", Machine: core.Machine{ID: "linux-1", Label: "linux"}, Decision: &resolved})

			fc.Advance(ExternalPostCheckInterval * 3)
			mu.Lock()
			calls := msgCalls
			mu.Unlock()
			if calls != 0 {
				t.Fatalf("expected external post check timer to stop on %s, got %d Message calls", status, calls)
			}
		})
	}
}
