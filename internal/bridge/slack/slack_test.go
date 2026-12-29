package slack

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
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
		Reactions: reactions,
	}, nil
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
