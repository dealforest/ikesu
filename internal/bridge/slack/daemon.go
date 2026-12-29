package slack

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/bridge/core"
	"github.com/kazuph/ikesu/internal/config"
)

// Timer is a stoppable timer abstraction matching time.Timer.
type Timer interface {
	Stop() bool
}

// Clock abstracts wall-clock time and timers for deterministic testing.
type Clock interface {
	Now() time.Time
	AfterFunc(d time.Duration, fn func()) Timer
}

type realClock struct{}

func (realClock) Now() time.Time                             { return time.Now() }
func (realClock) AfterFunc(d time.Duration, fn func()) Timer { return time.AfterFunc(d, fn) }

// SlackAPI abstracts Slack Web API calls made by Daemon.
type SlackAPI interface {
	ChannelID() string
	MentionText() string
	PostMessage(ctx context.Context, text string, blocks []map[string]any) (string, error)
	UpdateMessage(ctx context.Context, ts, text string, blocks []map[string]any) error
	DeleteMessage(ctx context.Context, ts string) error
	PostThreadReply(ctx context.Context, threadTS, text string) (string, error)
	PostThreadBlocks(ctx context.Context, threadTS, text string, blocks []map[string]any) (string, error)
	AddReaction(ctx context.Context, ts, name string) error
	RemoveReaction(ctx context.Context, ts, name string) error
	MessageReactions(ctx context.Context, ts string) ([]SlackReaction, error)
	Message(ctx context.Context, ts string) (*SlackMessage, error)
	RecentMessages(ctx context.Context, limit int) ([]SlackMessage, error)
	Replies(ctx context.Context, threadTS string) ([]SlackMessage, error)
	UploadFileToThread(ctx context.Context, filePath, title, comment, threadTS string) (UploadResult, error)
	DeleteFile(ctx context.Context, fileID string) error
}

type clientAPIAdapter struct {
	c *Client
}

func (a clientAPIAdapter) ChannelID() string   { return a.c.Channel }
func (a clientAPIAdapter) MentionText() string { return a.c.Mention }
func (a clientAPIAdapter) PostMessage(ctx context.Context, text string, blocks []map[string]any) (string, error) {
	return a.c.PostMessage(ctx, text, blocks)
}
func (a clientAPIAdapter) UpdateMessage(ctx context.Context, ts, text string, blocks []map[string]any) error {
	return a.c.UpdateMessage(ctx, ts, text, blocks)
}
func (a clientAPIAdapter) DeleteMessage(ctx context.Context, ts string) error {
	return a.c.DeleteMessage(ctx, ts)
}
func (a clientAPIAdapter) PostThreadReply(ctx context.Context, threadTS, text string) (string, error) {
	return a.c.PostThreadReply(ctx, threadTS, text)
}
func (a clientAPIAdapter) PostThreadBlocks(ctx context.Context, threadTS, text string, blocks []map[string]any) (string, error) {
	return a.c.PostThreadBlocks(ctx, threadTS, text, blocks)
}
func (a clientAPIAdapter) AddReaction(ctx context.Context, ts, name string) error {
	return a.c.AddReaction(ctx, ts, name)
}
func (a clientAPIAdapter) RemoveReaction(ctx context.Context, ts, name string) error {
	return a.c.RemoveReaction(ctx, ts, name)
}
func (a clientAPIAdapter) MessageReactions(ctx context.Context, ts string) ([]SlackReaction, error) {
	return a.c.MessageReactions(ctx, ts)
}
func (a clientAPIAdapter) Message(ctx context.Context, ts string) (*SlackMessage, error) {
	return a.c.Message(ctx, ts)
}
func (a clientAPIAdapter) RecentMessages(ctx context.Context, limit int) ([]SlackMessage, error) {
	return a.c.RecentMessages(ctx, limit)
}
func (a clientAPIAdapter) Replies(ctx context.Context, threadTS string) ([]SlackMessage, error) {
	return a.c.Replies(ctx, threadTS)
}
func (a clientAPIAdapter) UploadFileToThread(ctx context.Context, filePath, title, comment, threadTS string) (UploadResult, error) {
	return a.c.UploadFileToThread(ctx, filePath, title, comment, threadTS)
}
func (a clientAPIAdapter) DeleteFile(ctx context.Context, fileID string) error {
	_, err := a.c.API(ctx, "files.delete", map[string]any{"file": fileID}, true)
	return err
}

// ClientViewSource checks whether a focused ikesu client already displays the decision's space.
type ClientViewSource interface {
	Start(changed func())
	Stop()
	Displayed(ctx context.Context, decision api.Decision, machineID string) (bool, error)
}

type coreClientViewSource struct {
	cv *core.ClientViews
}

func (a coreClientViewSource) Start(changed func()) { a.cv.Start(changed) }
func (a coreClientViewSource) Stop()                { a.cv.Stop() }
func (a coreClientViewSource) Displayed(ctx context.Context, decision api.Decision, machineID string) (bool, error) {
	views, err := a.cv.List(ctx)
	if err != nil {
		return false, err
	}
	return core.DisplayedByFocusedClient(decision, machineID, a.cv, views), nil
}

// NotifyPlanResult describes when a pending decision should be mirrored to Slack per [notify].
type NotifyPlanResult struct {
	At        time.Time
	Reason    string
	Immediate bool
}

// ComputeNotifyPlan computes Slack fallback timing from `ikesu config notify --json` and decision reach state.
func ComputeNotifyPlan(cfg *config.NotifyJSON, decision api.Decision, now time.Time) *NotifyPlanResult {
	if cfg == nil || !cfg.Enabled {
		return nil
	}
	var slackCh *config.NotifyChannelJSON
	for i := range cfg.Channels {
		if cfg.Channels[i].ID == "slack" {
			slackCh = &cfg.Channels[i]
			break
		}
	}
	if slackCh == nil || slackCh.Send != "unanswered" {
		return nil
	}
	reach := decision.Reach
	for _, id := range slackCh.FallbackFor {
		if r, ok := reach[id]; ok && r.State == api.ReachNoClient {
			return &NotifyPlanResult{At: now, Reason: "no_client（アプリに届かない）", Immediate: true}
		}
	}
	var minShown int64
	hasShown := false
	for _, id := range slackCh.FallbackFor {
		if r, ok := reach[id]; ok && r.State == api.ReachShown {
			if !hasShown || r.AtUnixMS < minShown {
				minShown = r.AtUnixMS
				hasShown = true
			}
		}
	}
	if hasShown {
		at := time.UnixMilli(minShown + slackCh.AfterMS)
		return &NotifyPlanResult{
			At:     at,
			Reason: fmt.Sprintf("shown+%d秒（アプリに届いて未回答）", slackCh.AfterMS/1000),
		}
	}
	created := decision.CreatedUnixMS
	if created <= 0 {
		created = now.UnixMilli()
	}
	return &NotifyPlanResult{
		At:     time.UnixMilli(created + cfg.ReachTimeoutMS),
		Reason: fmt.Sprintf("届かない（%d秒たっても届いた返事なし）", cfg.ReachTimeoutMS/1000),
	}
}

type postRef struct {
	Channel string
	TS      string
}

type storedPost struct {
	Channel             string   `json:"channel"`
	TS                  string   `json:"ts"`
	MachineID           string   `json:"machine_id"`
	DecisionID          string   `json:"decision_id"`
	AnswerAfter         float64  `json:"answer_after,omitempty"`
	AnswerReady         bool     `json:"answer_ready"`
	SeenReactions       []string `json:"seen_reactions,omitempty"`
	RepeatCount         int      `json:"repeat_count,omitempty"`
	Superseded          bool     `json:"superseded,omitempty"`
	Continuations       []string `json:"continuations,omitempty"`
	WaitingGuardRefresh bool     `json:"waiting_guard_refresh,omitempty"`
	SavedAt             int64    `json:"saved_at,omitempty"`
}

type storedGuardLast struct {
	Key   string `json:"key"`
	Order [2]any `json:"order"`
}

type reactionDraft struct {
	OptionIDs []string
	Text      string
	Via       string
	Deadline  time.Time
	AfterSec  float64
	Confirmed bool
	Checking  bool
	Closing   bool
}

type reusablePost struct {
	Channel         string
	TS              string
	At              time.Time
	MapKey          string
	Timer           Timer
	Claimed         bool
	DeletionStarted bool
	CleanupDone     chan struct{}
}

type slackEntry struct {
	Key                 string
	MachineID           string
	Machine             core.Machine
	Decision            api.Decision
	Post                *postRef
	MachineDown         bool
	AnswerPending       bool
	Resolved            bool
	Superseded          bool
	ExternallyPosted    bool
	ExternallyPostedTS  string
	ExternalFailover    bool
	DuplicateOfKey      string
	Posting             bool
	WaitingForView      bool
	NoClientSince       time.Time
	AnswerReady         bool
	AnswerAfter         float64
	RepeatCount         int
	Continuations       []string
	WaitingGuardRefresh bool
	PreviousGuardKey    string
	LastApprovalURL     string
	AnswerRetries       int
	PagesAttached       bool

	PostTimer          Timer
	RouteTimer         Timer
	RouteGen           uint64
	ExternalCheckTimer Timer
	ExternalCheckGen   uint64
	ReactionTimer      Timer
	AnswerRetryTimer   Timer

	SeenReplies    map[string]bool
	SeenEvents     map[string]bool
	SeenReactions  map[string]bool
	Selection      map[int]bool
	ReactionDraft  *reactionDraft
	HasLastNumber  bool
	LastNumberAt   time.Time
	LastNumberEvTS float64

	RenderMu     sync.Mutex
	BaselineOnce sync.Mutex
	DeliveryDone chan struct{}
	ResolveDone  chan struct{}
}

// DaemonOptions configures a SlackDaemon.
type DaemonOptions struct {
	Config       Config
	Slack        SlackAPI
	BotUserID    string
	ClientViews  ClientViewSource
	Clock        Clock
	Watch        func(ctx context.Context, onEvent func(core.WatchEvent))
	RunAnswer    func(ctx context.Context, args []string) core.CommandResult
	GetDecision  func(ctx context.Context, machineID, decisionID string) (api.Decision, error)
	GlassesState func(ctx context.Context) string
	NotifyConfig func(ctx context.Context) (*config.NotifyJSON, error)
	SocketLoop   func(ctx context.Context, onPayload func(map[string]any))
	PostsPath    string
	Log          func(string)
}

// Daemon mirrors pending ikesu decisions to Slack and converts reactions/replies to answers.
type Daemon struct {
	cfg          Config
	slack        SlackAPI
	botUserID    string
	clientViews  ClientViewSource
	clock        Clock
	watch        func(ctx context.Context, onEvent func(core.WatchEvent))
	runAnswer    func(ctx context.Context, args []string) core.CommandResult
	getDecision  func(ctx context.Context, machineID, decisionID string) (api.Decision, error)
	glassesState func(ctx context.Context) string
	notifyConfig func(ctx context.Context) (*config.NotifyJSON, error)
	socketLoop   func(ctx context.Context, onPayload func(map[string]any))
	postsPath    string
	log          func(string)

	recreateReuse time.Duration

	mu                 sync.Mutex
	notify             *config.NotifyJSON
	notifyKey          string
	entries            map[string]*slackEntry
	machinesDown       map[string]bool
	machineDownReasons map[string]string
	posts              map[string]*storedPost
	lastGuardByPane    map[string]storedGuardLast
	reusablePosts      map[string]*reusablePost
	postingDecisions   map[string]chan struct{}
	guardChains        map[string]chan struct{}
	reactionJobs       map[postRef]*postReactionJob
	stopped            bool
	pollTimer          Timer
	notifyTimer        Timer
	runCtx             context.Context
	runCancel          context.CancelFunc
	wg                 sync.WaitGroup
	visibilityMu       sync.Mutex
}

// NewDaemon constructs a SlackDaemon.
func NewDaemon(opts DaemonOptions) *Daemon {
	if opts.Clock == nil {
		opts.Clock = realClock{}
	}
	if opts.Log == nil {
		opts.Log = func(string) {}
	}
	if opts.Watch == nil {
		opts.Watch = func(ctx context.Context, onEvent func(core.WatchEvent)) {
			core.WatchStream(ctx, opts.Config.IkesuBin, opts.Log, onEvent)
		}
	}
	if opts.RunAnswer == nil {
		opts.RunAnswer = func(ctx context.Context, args []string) core.CommandResult {
			return core.RunIkesu(ctx, opts.Config.IkesuBin, args...)
		}
	}
	if opts.GetDecision == nil {
		opts.GetDecision = func(ctx context.Context, machineID, decisionID string) (api.Decision, error) {
			return core.GetDecision(ctx, opts.Config.IkesuBin, machineID, decisionID)
		}
	}
	if opts.GlassesState == nil {
		opts.GlassesState = func(context.Context) string {
			return SaberaGlassesState(opts.Config.SaberaSocket, SaberaTimeout)
		}
	}
	if opts.NotifyConfig == nil {
		opts.NotifyConfig = func(ctx context.Context) (*config.NotifyJSON, error) {
			res := core.RunIkesu(ctx, opts.Config.IkesuBin, "config", "notify", "--json")
			if res.Code != 0 {
				return nil, fmt.Errorf("ikesu config notify --json failed (code %d): %s", res.Code, strings.TrimSpace(res.Stderr))
			}
			var parsed config.NotifyJSON
			if err := json.Unmarshal([]byte(res.Stdout), &parsed); err != nil {
				return nil, err
			}
			return &parsed, nil
		}
	}

	reuse := opts.Config.RecreateReuseDuration
	if reuse <= 0 {
		postDelay := opts.Config.PostDelay
		if postDelay <= 0 {
			postDelay = DefaultPostDelay
		}
		reuse = max(RecreateReuseMin, postDelay+RecreateReuseMargin)
	}

	return &Daemon{
		cfg:                opts.Config,
		slack:              opts.Slack,
		botUserID:          opts.BotUserID,
		clientViews:        opts.ClientViews,
		clock:              opts.Clock,
		watch:              opts.Watch,
		runAnswer:          opts.RunAnswer,
		getDecision:        opts.GetDecision,
		glassesState:       opts.GlassesState,
		notifyConfig:       opts.NotifyConfig,
		socketLoop:         opts.SocketLoop,
		postsPath:          opts.PostsPath,
		log:                opts.Log,
		recreateReuse:      reuse,
		entries:            make(map[string]*slackEntry),
		machinesDown:       make(map[string]bool),
		machineDownReasons: make(map[string]string),
		posts:              make(map[string]*storedPost),
		lastGuardByPane:    make(map[string]storedGuardLast),
		reusablePosts:      make(map[string]*reusablePost),
		postingDecisions:   make(map[string]chan struct{}),
		guardChains:        make(map[string]chan struct{}),
		reactionJobs:       make(map[postRef]*postReactionJob),
	}
}

func (d *Daemon) loadPostsFile() {
	if d.postsPath == "" {
		return
	}
	raw, err := os.ReadFile(d.postsPath)
	if err != nil {
		return
	}
	var doc map[string]json.RawMessage
	if json.Unmarshal(raw, &doc) != nil {
		return
	}
	nowMS := d.clock.Now().UnixMilli()
	maxAgeMS := StalePostMaxAge.Milliseconds()

	if gRaw, ok := doc["__guard_last__"]; ok {
		var guards map[string]storedGuardLast
		if json.Unmarshal(gRaw, &guards) == nil {
			for k, v := range guards {
				if ts, ok := asInt64(v.Order[0]); ok && nowMS-ts <= maxAgeMS {
					d.lastGuardByPane[k] = v
				}
			}
		}
	}
	restored := 0
	for k, valRaw := range doc {
		if k == "__guard_last__" {
			continue
		}
		// Match JS behavior: answer_ready defaults to true when absent in JSON.
		var check struct {
			AnswerReady *bool `json:"answer_ready"`
		}
		_ = json.Unmarshal(valRaw, &check)
		var sp storedPost
		if json.Unmarshal(valRaw, &sp) != nil || sp.TS == "" {
			continue
		}
		if nowMS-sp.SavedAt > maxAgeMS {
			continue
		}
		sp.AnswerReady = check.AnswerReady == nil || *check.AnswerReady
		if sp.RepeatCount <= 0 {
			sp.RepeatCount = 1
		}
		d.posts[k] = &sp
		restored++
	}
	if restored > 0 {
		d.log(fmt.Sprintf("Slack 投稿記録を復元: %d 件", restored))
	}
}

func (d *Daemon) savePostsFileLocked() {
	if d.postsPath == "" {
		return
	}
	out := make(map[string]any, len(d.posts)+1)
	if len(d.lastGuardByPane) > 0 {
		out["__guard_last__"] = d.lastGuardByPane
	}
	nowMS := d.clock.Now().UnixMilli()
	for k, v := range d.posts {
		copyPost := *v
		copyPost.SavedAt = nowMS
		out[k] = copyPost
	}
	if err := core.WriteAtomicJSON(d.postsPath, out); err != nil {
		d.log(fmt.Sprintf("posts ファイルの保存に失敗: %v", err))
	}
}

// Start initializes posts state, notify routing reload, decision watch, polling, and Socket Mode.
func (d *Daemon) Start(ctx context.Context) error {
	d.mu.Lock()
	d.runCtx, d.runCancel = context.WithCancel(ctx)
	runCtx := d.runCtx
	d.loadPostsFile()
	d.mu.Unlock()

	if d.clientViews != nil {
		d.clientViews.Start(func() { d.RefreshVisibleDecisions() })
	}
	d.ReloadNotify()
	d.scheduleNotifyReload()

	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		d.watch(runCtx, func(ev core.WatchEvent) {
			d.HandleWatchEvent(ev)
		})
	}()

	d.schedulePoll()
	if d.cfg.SocketMode && d.socketLoop != nil {
		d.wg.Add(1)
		go func() {
			defer d.wg.Done()
			d.socketLoop(runCtx, func(payload map[string]any) {
				d.HandleSocketPayload(payload)
			})
		}()
	}
	return nil
}

// Stop cancels timers, watch, and Socket Mode loops cleanly and waits for goroutines to exit.
func (d *Daemon) Stop() {
	d.mu.Lock()
	if d.stopped {
		d.mu.Unlock()
		return
	}
	d.stopped = true
	for _, job := range d.reactionJobs {
		job.cancel()
	}
	if d.pollTimer != nil {
		d.pollTimer.Stop()
		d.pollTimer = nil
	}
	if d.notifyTimer != nil {
		d.notifyTimer.Stop()
		d.notifyTimer = nil
	}
	for _, e := range d.entries {
		d.stopEntryTimersLocked(e)
		if e.AnswerRetryTimer != nil {
			e.AnswerRetryTimer.Stop()
			e.AnswerRetryTimer = nil
		}
		d.clearReactionLocked(e)
	}
	for _, r := range d.reusablePosts {
		if r.Timer != nil {
			r.Timer.Stop()
		}
	}
	clear(d.reusablePosts)
	if d.runCancel != nil {
		d.runCancel()
	}
	d.mu.Unlock()

	if d.clientViews != nil {
		d.clientViews.Stop()
	}
	d.wg.Wait()
}

func (d *Daemon) scheduleNotifyReload() {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.stopped || d.notifyConfig == nil {
		return
	}
	d.notifyTimer = d.clock.AfterFunc(NotifyReloadInterval, func() {
		d.ReloadNotify()
		d.scheduleNotifyReload()
	})
}

// ReloadNotify refreshes [notify] routing configuration and recalculates pending timers.
func (d *Daemon) ReloadNotify() {
	if d.notifyConfig == nil {
		return
	}
	d.mu.Lock()
	ctx := d.runCtx
	if ctx == nil {
		ctx = context.Background()
	}
	d.mu.Unlock()

	next, err := d.notifyConfig(ctx)
	d.mu.Lock()
	if err != nil {
		if d.notifyKey != "error" {
			d.log(fmt.Sprintf("通知の設定を読めません（今の動きに戻します）: %v", err))
		}
		d.notifyKey = "error"
		d.notify = nil
		d.mu.Unlock()
		d.rerouteAll()
		return
	}
	rawKey, _ := json.Marshal(next)
	key := string(rawKey)
	if key == d.notifyKey {
		d.mu.Unlock()
		return
	}
	d.notifyKey = key
	d.notify = next
	d.mu.Unlock()

	if next != nil {
		for _, w := range next.Warnings {
			d.log("通知の設定: " + w)
		}
		if next.Enabled {
			d.log("通知の振り分けを有効にしました")
		} else {
			d.log("通知の振り分けは無効（今の動き）")
		}
	}
	d.rerouteAll()
}

func (d *Daemon) rerouteAll() {
	d.mu.Lock()
	entries := make([]*slackEntry, 0, len(d.entries))
	for _, e := range d.entries {
		entries = append(entries, e)
	}
	d.mu.Unlock()

	for _, e := range entries {
		d.mu.Lock()
		can := d.canRouteLocked(e)
		d.mu.Unlock()
		if can {
			d.routeOrLegacy(e)
		}
	}
}

func (d *Daemon) canRouteLocked(e *slackEntry) bool {
	return !e.Resolved && !e.Superseded && !e.ExternallyPosted && e.DuplicateOfKey == "" &&
		e.Post == nil && !e.Posting &&
		!d.stopped && !e.MachineDown && !d.machinesDown[e.MachineID] &&
		d.entries[e.Key] == e &&
		(e.Decision.Status == "" || e.Decision.Status == "pending")
}

func (d *Daemon) stopEntryTimersLocked(e *slackEntry) {
	if e.PostTimer != nil {
		e.PostTimer.Stop()
		e.PostTimer = nil
	}
	if e.RouteTimer != nil {
		e.RouteTimer.Stop()
		e.RouteTimer = nil
	}
	e.RouteGen++
	if e.ExternalCheckTimer != nil {
		e.ExternalCheckTimer.Stop()
		e.ExternalCheckTimer = nil
	}
	e.ExternalCheckGen++
}

func (d *Daemon) canCheckExternalPostLocked(e *slackEntry) bool {
	return e.ExternallyPosted && e.ExternallyPostedTS != "" &&
		!e.Resolved && !e.Superseded && e.Post == nil && !e.MachineDown &&
		!d.stopped && !d.machinesDown[e.MachineID] && d.entries[e.Key] == e &&
		(e.Decision.Status == "" || e.Decision.Status == "pending")
}

func (d *Daemon) markExternallyPostedLocked(e *slackEntry, ts string) {
	e.ExternallyPosted = true
	e.ExternalFailover = false
	if ts != "" {
		e.ExternallyPostedTS = ts
	}
	d.stopEntryTimersLocked(e)
	d.supersedePriorExternalGuardsLocked(e)
	d.scheduleExternalPostCheckLocked(e)
}

func (d *Daemon) supersedePriorExternalGuardsLocked(e *slackEntry) {
	if e.ExternallyPostedTS == "" || e.PreviousGuardKey == "" {
		return
	}
	gkey := guardRequestKey(e.MachineID, e.Decision)
	if gkey == "" {
		return
	}
	visited := map[string]bool{e.Key: true}
	for curKey := e.PreviousGuardKey; curKey != "" && !visited[curKey]; {
		visited[curKey] = true
		prior := d.entries[curKey]
		if prior == nil {
			break
		}
		nextKey := prior.PreviousGuardKey
		if !prior.Resolved && !prior.Superseded &&
			prior.ExternallyPosted && prior.ExternallyPostedTS == e.ExternallyPostedTS &&
			prior.MachineID == e.MachineID &&
			guardRequestKey(prior.MachineID, prior.Decision) == gkey {
			prior.Superseded = true
			prior.ExternallyPosted = false
			prior.ExternallyPostedTS = ""
			d.stopEntryTimersLocked(prior)
		}
		curKey = nextKey
	}
}

func (d *Daemon) scheduleExternalPostCheckLocked(e *slackEntry) {
	if !d.canCheckExternalPostLocked(e) {
		return
	}
	if e.ExternalCheckTimer != nil {
		e.ExternalCheckTimer.Stop()
		e.ExternalCheckTimer = nil
	}
	e.ExternalCheckGen++
	gen := e.ExternalCheckGen
	ts := e.ExternallyPostedTS
	e.ExternalCheckTimer = d.clock.AfterFunc(ExternalPostCheckInterval, func() {
		d.checkExternalPost(e, gen, ts)
	})
}

func isExternalPostMissing(ts string, msg *SlackMessage, err error) bool {
	if err != nil {
		if errors.Is(err, ErrMessageNotFound) {
			return true
		}
		var apiErr *APIError
		return errors.As(err, &apiErr) && apiErr.Code == "message_not_found"
	}
	if msg == nil {
		return true
	}
	if msg.TS != "" && msg.TS != ts {
		return true
	}
	return msg.Subtype == "tombstone" || msg.Subtype == "message_deleted"
}

func (d *Daemon) checkExternalPost(e *slackEntry, gen uint64, ts string) {
	d.mu.Lock()
	if e.ExternalCheckGen != gen {
		d.mu.Unlock()
		return
	}
	e.ExternalCheckTimer = nil
	if e.ExternallyPostedTS != ts || !d.canCheckExternalPostLocked(e) {
		d.mu.Unlock()
		return
	}
	ctx := d.ctxOrBgLocked()
	mid := e.MachineID
	did := e.Decision.DecisionID
	getDec := d.getDecision
	d.mu.Unlock()

	msg, err := d.slack.Message(ctx, ts)
	missing := isExternalPostMissing(ts, msg, err)
	if !missing {
		d.mu.Lock()
		if e.ExternalCheckGen == gen && e.ExternallyPostedTS == ts && d.canCheckExternalPostLocked(e) {
			if err != nil {
				d.log(fmt.Sprintf("外部投稿の確認に失敗 (%s/%s): %v", did, ts, err))
			}
			d.scheduleExternalPostCheckLocked(e)
		}
		d.mu.Unlock()
		return
	}

	if getDec != nil {
		cur, decErr := getDec(ctx, mid, did)
		if decErr != nil || (cur.DecisionID != "" && cur.DecisionID != did) || cur.Status == "" {
			d.mu.Lock()
			if e.ExternalCheckGen == gen && e.ExternallyPostedTS == ts && d.canCheckExternalPostLocked(e) {
				if decErr != nil {
					d.log(fmt.Sprintf("外部投稿の切替前に判断状態を確認できず保留 (%s/%s): %v", mid, did, decErr))
				} else {
					d.log(fmt.Sprintf("外部投稿の切替前に判断状態が不正のため保留 (%s/%s): id=%q status=%q", mid, did, cur.DecisionID, cur.Status))
				}
				d.scheduleExternalPostCheckLocked(e)
			}
			d.mu.Unlock()
			return
		}
		if cur.Status != "pending" {
			if cur.DecisionID == "" {
				cur.DecisionID = did
			}
			d.mu.Lock()
			if e.ExternalCheckGen != gen || e.ExternallyPostedTS != ts || !d.canCheckExternalPostLocked(e) {
				d.mu.Unlock()
				return
			}
			mids := []string{mid}
			for _, other := range d.entries {
				if other == e || other.Decision.DecisionID != did {
					continue
				}
				if other.ExternallyPosted && other.ExternallyPostedTS == ts && !other.Resolved {
					mids = append(mids, other.MachineID)
				}
			}
			d.mu.Unlock()
			for _, m := range mids {
				d.onResolved(m, cur)
			}
			return
		}
	}

	altTS, exists, histErr := d.findExistingSlackPost(ctx, did)
	if histErr != nil {
		d.mu.Lock()
		if e.ExternalCheckGen == gen && e.ExternallyPostedTS == ts && d.canCheckExternalPostLocked(e) {
			d.scheduleExternalPostCheckLocked(e)
		}
		d.mu.Unlock()
		return
	}

	d.mu.Lock()
	if e.ExternalCheckGen != gen || e.ExternallyPostedTS != ts || !d.canCheckExternalPostLocked(e) {
		d.mu.Unlock()
		return
	}
	if exists && altTS != "" && altTS != ts {
		d.markExternallyPostedLocked(e, altTS)
		for _, other := range d.entries {
			if other == e || other.Decision.DecisionID != did {
				continue
			}
			if other.ExternallyPosted && other.ExternallyPostedTS == ts {
				d.markExternallyPostedLocked(other, altTS)
			}
		}
		d.mu.Unlock()
		d.log(fmt.Sprintf("別の代替投稿を確認したため引き継ぎます: %s (%s -> %s)", did, ts, altTS))
		return
	}
	e.ExternallyPosted = false
	e.ExternallyPostedTS = ""
	e.ExternalFailover = true
	e.ExternalCheckGen++
	var peers []*slackEntry
	for _, other := range d.entries {
		if other == e || other.Decision.DecisionID != did {
			continue
		}
		if other.ExternallyPosted && other.ExternallyPostedTS == ts {
			other.ExternallyPosted = false
			other.ExternallyPostedTS = ""
			other.ExternalFailover = true
			d.stopEntryTimersLocked(other)
			if d.canRouteLocked(other) {
				peers = append(peers, other)
			}
		}
	}
	d.mu.Unlock()

	d.log(fmt.Sprintf("外部投稿が消えたため通常経路へ戻します: %s (%s)", did, ts))
	if !d.routeEntry(e) {
		d.armLegacy(e)
	}
	for _, other := range peers {
		if !d.routeEntry(other) {
			d.armLegacy(other)
		}
	}
}

func (d *Daemon) remotePostDelayFor(e *slackEntry) time.Duration {
	if e.MachineID == "" || e.MachineID == "local" || d.cfg.RemotePostDelay <= 0 {
		return 0
	}
	return d.cfg.RemotePostDelay
}

func (d *Daemon) routeOrLegacy(e *slackEntry) {
	d.mu.Lock()
	wasRouting := e.RouteTimer != nil
	d.mu.Unlock()
	if d.routeEntry(e) {
		return
	}
	d.mu.Lock()
	can := wasRouting && d.canRouteLocked(e)
	d.mu.Unlock()
	if can {
		d.armLegacy(e)
	}
}

func (d *Daemon) routeEntry(e *slackEntry) bool {
	d.mu.Lock()
	if d.canRouteLocked(e) && d.markDuplicateIfActiveLocked(e) {
		d.mu.Unlock()
		return true
	}
	now := d.clock.Now()
	plan := ComputeNotifyPlan(d.notify, e.Decision, now)
	if plan == nil {
		if e.RouteTimer != nil {
			e.RouteTimer.Stop()
			e.RouteTimer = nil
			e.RouteGen++
		}
		d.mu.Unlock()
		return false
	}
	if !d.canRouteLocked(e) {
		d.mu.Unlock()
		return true
	}
	d.stopEntryTimersLocked(e)
	target := plan.At
	if rd := d.remotePostDelayFor(e); rd > 0 {
		if plan.Immediate {
			if e.NoClientSince.IsZero() {
				e.NoClientSince = now
			}
			target = e.NoClientSince.Add(rd)
		} else {
			target = plan.At.Add(rd)
		}
	}
	wait := target.Sub(now)
	if wait <= 0 {
		did := e.Decision.DecisionID
		d.mu.Unlock()
		d.log(fmt.Sprintf("通知の振り分け: %s を投稿します（%s）", did, plan.Reason))
		d.postDecision(e)
		return true
	}
	gen := e.RouteGen
	e.RouteTimer = d.clock.AfterFunc(wait, func() {
		d.mu.Lock()
		if e.RouteGen != gen {
			d.mu.Unlock()
			return
		}
		e.RouteTimer = nil
		d.mu.Unlock()
		d.routeEntry(e)
	})
	d.mu.Unlock()
	return true
}

func (d *Daemon) armLegacy(e *slackEntry) {
	d.mu.Lock()
	if e.PostTimer != nil || d.stopped {
		d.mu.Unlock()
		return
	}
	if d.canRouteLocked(e) && d.markDuplicateIfActiveLocked(e) {
		d.mu.Unlock()
		return
	}
	ctx := d.runCtx
	if ctx == nil {
		ctx = context.Background()
	}
	d.mu.Unlock()

	glasses := d.glassesState(ctx)

	d.mu.Lock()
	if !d.canRouteLocked(e) || e.PostTimer != nil || d.markDuplicateIfActiveLocked(e) {
		d.mu.Unlock()
		return
	}
	did := e.Decision.DecisionID
	remoteDelay := d.remotePostDelayFor(e)
	if glasses == "connected" {
		delay := d.cfg.PostDelay
		if delay < 0 {
			delay = DefaultPostDelay
		}
		delay += remoteDelay
		d.log(fmt.Sprintf("グラス接続中: %s は %d秒たっても未回答なら投稿", did, int(delay.Seconds())))
		e.PostTimer = d.clock.AfterFunc(delay, func() {
			d.mu.Lock()
			e.PostTimer = nil
			d.mu.Unlock()
			d.postDecision(e)
		})
		d.mu.Unlock()
		return
	}
	if remoteDelay > 0 {
		e.PostTimer = d.clock.AfterFunc(remoteDelay, func() {
			d.mu.Lock()
			e.PostTimer = nil
			d.mu.Unlock()
			d.postDecision(e)
		})
		d.mu.Unlock()
		return
	}
	d.mu.Unlock()

	d.log(fmt.Sprintf("グラス未接続: %s をすぐ投稿します", did))
	d.postDecision(e)
}

// HandleWatchEvent dispatches a single decision watch event synchronously.
func (d *Daemon) HandleWatchEvent(ev core.WatchEvent) {
	mid := ev.Machine.ID
	if mid == "" {
		mid = "local"
	}
	switch ev.Event {
	case "machine_up":
		d.onMachineUp(mid)
	case "machine_down":
		d.onMachineDown(mid, ev.Reason)
	case "created":
		if ev.Decision != nil && ev.Decision.DecisionID != "" {
			d.onCreated(mid, ev.Machine, *ev.Decision)
		}
	case "updated":
		if ev.Decision != nil && ev.Decision.DecisionID != "" {
			d.onUpdated(mid, ev.Machine, *ev.Decision)
		}
	case "resolved":
		if ev.Decision != nil && ev.Decision.DecisionID != "" {
			d.onResolved(mid, *ev.Decision)
		}
	}
}

func (d *Daemon) onCreated(mid string, machine core.Machine, decision api.Decision) {
	key := core.DecisionKey(mid, decision.DecisionID)
	d.mu.Lock()
	if existing := d.entries[key]; existing != nil {
		if existing.Resolved || (decision.Status != "" && decision.Status != "pending") {
			d.mu.Unlock()
			return
		}
		existing.Decision = decision
		existing.Machine = machine
		wasDown := existing.MachineDown
		hasPost := existing.Post != nil
		if wasDown {
			existing.MachineDown = false
			hasDraft := existing.ReactionDraft != nil
			d.mu.Unlock()
			if hasPost {
				d.renderPending(existing)
			} else if !d.routeEntry(existing) {
				d.armLegacy(existing)
			}
			if hasDraft {
				d.mu.Lock()
				d.armReactionLocked(existing)
				d.mu.Unlock()
			}
			return
		}
		d.mu.Unlock()
		if hasPost {
			d.renderPending(existing)
		}
		return
	}
	if decision.Status != "" && decision.Status != "pending" {
		d.mu.Unlock()
		return
	}

	sp := d.posts[key]
	var ref *postRef
	answerReady := true
	var answerAfter float64
	repeatCount := 1
	superseded := false
	var continuations []string
	waitingGuard := false
	seenReactions := make(map[string]bool)
	if sp != nil {
		answerReady = sp.AnswerReady
		answerAfter = sp.AnswerAfter
		if sp.RepeatCount > 0 {
			repeatCount = sp.RepeatCount
		}
		superseded = sp.Superseded
		continuations = append([]string(nil), sp.Continuations...)
		waitingGuard = sp.WaitingGuardRefresh
		for _, r := range sp.SeenReactions {
			seenReactions[r] = true
		}
		if !sp.Superseded {
			ref = &postRef{Channel: sp.Channel, TS: sp.TS}
		}
	}

	e := &slackEntry{
		Key:                 key,
		MachineID:           mid,
		Machine:             machine,
		Decision:            decision,
		Post:                ref,
		AnswerReady:         answerReady,
		AnswerAfter:         answerAfter,
		RepeatCount:         repeatCount,
		Superseded:          superseded,
		Continuations:       continuations,
		WaitingGuardRefresh: waitingGuard,
		SeenReplies:         make(map[string]bool),
		SeenEvents:          make(map[string]bool),
		SeenReactions:       seenReactions,
		Selection:           make(map[int]bool),
	}
	if decision.Kind == "command_guard" && decision.Origin != nil && decision.Origin.PaneID != "" {
		scopeBytes, _ := json.Marshal([]string{mid, decision.Origin.PaneID})
		scope := string(scopeBytes)
		last, hasLast := d.lastGuardByPane[scope]
		lastMS, _ := asInt64(last.Order[0])
		lastID, _ := last.Order[1].(string)
		if !hasLast || decision.CreatedUnixMS > lastMS ||
			(decision.CreatedUnixMS == lastMS && d.posts[key] == nil && key != last.Key) {
			if hasLast {
				e.PreviousGuardKey = last.Key
			}
			_ = lastID
			d.lastGuardByPane[scope] = storedGuardLast{
				Key:   key,
				Order: [2]any{decision.CreatedUnixMS, decision.DecisionID},
			}
			d.savePostsFileLocked()
		}
	}
	d.entries[key] = e
	if e.Superseded {
		d.mu.Unlock()
		return
	}
	if e.Post != nil {
		d.mu.Unlock()
		d.log(fmt.Sprintf("再起動後に追跡を再開: %s", decision.DecisionID))
		d.renderPending(e)
		return
	}
	if d.machinesDown[mid] {
		d.mu.Unlock()
		d.log(fmt.Sprintf("%s は切断中: %s は投稿しません", mid, decision.DecisionID))
		return
	}
	d.mu.Unlock()

	if d.routeEntry(e) {
		return
	}
	d.armLegacy(e)
}

func (d *Daemon) onUpdated(mid string, machine core.Machine, decision api.Decision) {
	key := core.DecisionKey(mid, decision.DecisionID)
	d.mu.Lock()
	e := d.entries[key]
	if e == nil {
		d.mu.Unlock()
		return
	}
	resolved := e.Resolved
	delivDone := e.DeliveryDone
	d.mu.Unlock()

	if resolved && decision.Delivery != nil {
		if delivDone != nil {
			<-delivDone
		}
		d.mu.Lock()
		e.Decision = decision
		e.Machine = machine
		d.mu.Unlock()

		switch decision.Delivery.Status {
		case "delivered":
			d.mu.Lock()
			e.ResolveDone = nil
			d.mu.Unlock()
			d.finishResolvedPost(e)
			d.mu.Lock()
			delete(d.entries, key)
			d.mu.Unlock()
		case "failed":
			if d.updatePostStatus(e, "answered", decision) {
				d.mu.Lock()
				delete(d.posts, key)
				d.savePostsFileLocked()
				delete(d.entries, key)
				d.mu.Unlock()
			}
		case "pending":
			d.updatePostStatus(e, "answered", decision)
		}
		return
	}

	d.mu.Lock()
	if e.Resolved || (decision.Status != "" && decision.Status != "pending") {
		d.mu.Unlock()
		return
	}
	e.Decision = decision
	e.Machine = machine
	hasPost := e.Post != nil
	canRoute := d.canRouteLocked(e)
	d.mu.Unlock()

	if hasPost {
		d.renderPending(e)
	} else if canRoute {
		d.routeOrLegacy(e)
	}
}

// RefreshVisibleDecisions posts waiting decisions when they are no longer displayed on a focused client.
func (d *Daemon) RefreshVisibleDecisions() {
	d.visibilityMu.Lock()
	defer d.visibilityMu.Unlock()

	d.mu.Lock()
	if d.stopped {
		d.mu.Unlock()
		return
	}
	var waiting []*slackEntry
	for _, e := range d.entries {
		if e.WaitingForView {
			waiting = append(waiting, e)
		}
	}
	d.mu.Unlock()

	for _, e := range waiting {
		d.postDecision(e)
	}
}

func (d *Daemon) postDecision(e *slackEntry) {
	d.mu.Lock()
	if !d.canRouteLocked(e) {
		d.mu.Unlock()
		return
	}
	e.Posting = true
	ctx := d.runCtx
	if ctx == nil {
		ctx = context.Background()
	}
	dec := e.Decision
	mid := e.MachineID
	d.mu.Unlock()

	defer func() {
		d.mu.Lock()
		e.Posting = false
		d.mu.Unlock()
	}()

	if d.clientViews != nil {
		displayed, err := d.clientViews.Displayed(ctx, dec, mid)
		if err != nil {
			displayed = false
		}
		d.mu.Lock()
		e.WaitingForView = displayed
		d.mu.Unlock()
		if displayed {
			return
		}
	}

	did := dec.DecisionID
	if did != "" {
		d.mu.Lock()
		if e.Resolved || e.Superseded || e.ExternallyPosted || e.DuplicateOfKey != "" || e.MachineDown || d.stopped || d.machinesDown[e.MachineID] || d.entries[e.Key] != e {
			d.mu.Unlock()
			return
		}
		prevDec := d.postingDecisions[did]
		decDone := make(chan struct{})
		d.postingDecisions[did] = decDone
		d.mu.Unlock()

		defer func() {
			d.mu.Lock()
			if d.postingDecisions[did] == decDone {
				delete(d.postingDecisions, did)
			}
			d.mu.Unlock()
			close(decDone)
		}()
		if prevDec != nil {
			<-prevDec
		}
	}

	d.mu.Lock()
	if e.Resolved || e.Superseded || e.ExternallyPosted || e.DuplicateOfKey != "" || e.MachineDown || d.stopped || d.machinesDown[e.MachineID] || d.entries[e.Key] != e {
		d.mu.Unlock()
		return
	}
	gkey := guardRequestKey(e.MachineID, e.Decision)
	if gkey == "" {
		d.mu.Unlock()
		d.postUnseenDecision(e)
		return
	}
	prev := d.guardChains[gkey]
	done := make(chan struct{})
	d.guardChains[gkey] = done
	d.mu.Unlock()

	if prev != nil {
		<-prev
	}
	d.postUnseenDecision(e)

	close(done)
	d.mu.Lock()
	if d.guardChains[gkey] == done {
		delete(d.guardChains, gkey)
	}
	d.mu.Unlock()
}

func (d *Daemon) hasActiveDecisionPostLocked(e *slackEntry) (*slackEntry, string, bool, bool) {
	did := e.Decision.DecisionID
	if did == "" {
		return nil, "", false, false
	}
	var externalMatch *slackEntry
	for _, other := range d.entries {
		if other == e || other.Decision.DecisionID != did {
			continue
		}
		if other.Resolved || other.Superseded || other.MachineDown || d.machinesDown[other.MachineID] {
			continue
		}
		if other.Post != nil {
			return other, other.Post.TS, false, true
		}
		if other.ExternallyPosted && externalMatch == nil {
			externalMatch = other
		}
	}
	if externalMatch != nil {
		return externalMatch, externalMatch.ExternallyPostedTS, true, true
	}
	return nil, "", false, false
}

func (d *Daemon) markDuplicateIfActiveLocked(e *slackEntry) bool {
	if e.Resolved || e.Superseded || e.ExternallyPosted || e.Post != nil {
		return false
	}
	other, existingTS, external, dup := d.hasActiveDecisionPostLocked(e)
	if !dup || other == nil {
		return false
	}
	changed := false
	if external {
		if !e.ExternallyPosted {
			changed = true
		}
		d.markExternallyPostedLocked(e, existingTS)
	} else {
		if e.DuplicateOfKey != other.Key {
			e.DuplicateOfKey = other.Key
			changed = true
		}
		d.stopEntryTimersLocked(e)
	}
	if changed {
		did := e.Decision.DecisionID
		if external {
			d.log(fmt.Sprintf("別マシン経路で外部投稿済みと確認済みのためスキップ: %s", did))
		} else {
			d.log(fmt.Sprintf("別マシン経路で Slack へ投稿済みのためスキップ: %s (%s)", did, existingTS))
		}
	}
	return true
}

func (d *Daemon) findExistingSlackPost(ctx context.Context, decisionID string) (string, bool, error) {
	if decisionID == "" {
		return "", false, nil
	}
	msgs, err := d.slack.RecentMessages(ctx, RecentMessagesLimit)
	if err != nil {
		d.log(fmt.Sprintf("Slack 履歴の重複確認に失敗 (%s): %v", decisionID, err))
		return "", false, err
	}
	for _, msg := range msgs {
		if messageMatchesDecision(msg, decisionID, d.botUserID) {
			return msg.TS, true, nil
		}
	}
	return "", false, nil
}

func (d *Daemon) postUnseenDecision(e *slackEntry) {
	d.mu.Lock()
	if e.Resolved || e.Superseded || e.ExternallyPosted || e.DuplicateOfKey != "" || e.MachineDown ||
		d.stopped || d.machinesDown[e.MachineID] || d.entries[e.Key] != e ||
		(e.Decision.Status != "" && e.Decision.Status != "pending") {
		d.mu.Unlock()
		return
	}
	if d.markDuplicateIfActiveLocked(e) {
		d.mu.Unlock()
		return
	}
	dec := e.Decision
	machine := e.Machine
	gkey := guardRequestKey(e.MachineID, dec)
	var prior *slackEntry
	if gkey != "" && e.PreviousGuardKey != "" {
		prior = d.entries[e.PreviousGuardKey]
	}
	canCoalesce := prior != nil && !prior.Resolved && !prior.Superseded &&
		prior.Post != nil && d.ownsPostLocked(prior.Key, prior.Post) &&
		guardRequestKey(prior.MachineID, prior.Decision) == gkey
	d.mu.Unlock()

	if canCoalesce {
		// Barrier: wait until an in-flight render of the prior post ends.
		prior.RenderMu.Lock()
		prior.RenderMu.Unlock() //nolint:staticcheck // SA2001: intentional barrier

		d.mu.Lock()
		if e.Resolved || prior.Resolved || !d.ownsPostLocked(prior.Key, prior.Post) {
			d.mu.Unlock()
			d.postUnseenDecision(e)
			return
		}
		post := *prior.Post
		prior.Superseded = true
		d.stopEntryTimersLocked(prior)
		d.cancelPostReactionsLocked(prior)
		prior.Post = nil
		d.clearReactionLocked(prior)

		e.Post = &postRef{Channel: post.Channel, TS: post.TS}
		e.ExternalFailover = false
		e.Continuations = append([]string(nil), prior.Continuations...)
		e.RepeatCount = prior.RepeatCount + 1
		e.AnswerReady = false
		e.WaitingGuardRefresh = true
		e.AnswerAfter = 0
		d.posts[prior.Key] = &storedPost{
			Channel:     post.Channel,
			TS:          post.TS,
			MachineID:   prior.MachineID,
			DecisionID:  prior.Decision.DecisionID,
			Superseded:  true,
			AnswerReady: true,
		}
		d.posts[e.Key] = &storedPost{
			Channel:             post.Channel,
			TS:                  post.TS,
			MachineID:           e.MachineID,
			DecisionID:          dec.DecisionID,
			RepeatCount:         e.RepeatCount,
			AnswerAfter:         0,
			AnswerReady:         false,
			WaitingGuardRefresh: true,
			Continuations:       append([]string(nil), e.Continuations...),
		}
		d.savePostsFileLocked()
		d.mu.Unlock()

		d.renderPending(e)
		d.mu.Lock()
		res := e.Resolved
		d.mu.Unlock()
		if res {
			d.finishResolvedPost(e)
		} else {
			d.schedulePostReactions(e)
		}
		return
	}

	if reuse := d.takeReusablePost(e, dec); reuse != nil {
		d.mu.Lock()
		if e.Resolved || e.Superseded || e.ExternallyPosted || e.DuplicateOfKey != "" || e.MachineDown ||
			d.stopped || d.machinesDown[e.MachineID] || d.entries[e.Key] != e ||
			(e.Decision.Status != "" && e.Decision.Status != "pending") {
			reusePost := postRef{Channel: reuse.Channel, TS: reuse.TS}
			reuseMapKey := reuse.MapKey
			d.mu.Unlock()
			stillOwned := func() bool {
				d.mu.Lock()
				defer d.mu.Unlock()
				return d.ownsPostLocked(reuseMapKey, &reusePost)
			}
			if reuseMapKey != "" && d.deletePostByTS(reusePost, stillOwned, nil) && stillOwned() {
				d.mu.Lock()
				delete(d.posts, reuseMapKey)
				d.savePostsFileLocked()
				d.mu.Unlock()
			}
			return
		}
		e.AnswerReady = false
		nowMS := d.clock.Now().UnixMilli()
		createdMS := dec.CreatedUnixMS
		afterSec := float64(max(nowMS, createdMS)) / 1000.0
		e.AnswerAfter = afterSec
		e.Post = &postRef{Channel: reuse.Channel, TS: reuse.TS}
		e.ExternalFailover = false
		if reuse.MapKey != "" {
			if prevStored := d.posts[reuse.MapKey]; prevStored != nil {
				e.Continuations = append([]string(nil), prevStored.Continuations...)
			}
			delete(d.posts, reuse.MapKey)
		}
		d.posts[e.Key] = &storedPost{
			Channel:       reuse.Channel,
			TS:            reuse.TS,
			MachineID:     e.MachineID,
			DecisionID:    dec.DecisionID,
			AnswerAfter:   afterSec,
			AnswerReady:   false,
			Continuations: append([]string(nil), e.Continuations...),
		}
		d.savePostsFileLocked()
		d.mu.Unlock()

		d.establishAnswerBaseline(e)
		d.mu.Lock()
		resolved := e.Resolved
		d.mu.Unlock()
		if resolved {
			d.finishResolvedPost(e)
			return
		}
		d.renderPending(e)
		d.mu.Lock()
		resolved = e.Resolved
		d.mu.Unlock()
		if resolved {
			d.finishResolvedPost(e)
			return
		}
		d.schedulePostReactions(e)
		d.log(fmt.Sprintf("Slack 投稿を使い回し: %s (%s)", dec.DecisionID, reuse.TS))
		return
	}

	if existingTS, exists, histErr := d.findExistingSlackPost(d.ctxOrBg(), dec.DecisionID); exists {
		d.mu.Lock()
		if d.entries[e.Key] == e && !e.Resolved && !e.Superseded && !e.MachineDown && !d.machinesDown[e.MachineID] && !d.stopped {
			d.markExternallyPostedLocked(e, existingTS)
		}
		d.mu.Unlock()
		d.log(fmt.Sprintf("ほかのデーモンが Slack へ投稿済みのためスキップ: %s (%s)", dec.DecisionID, existingTS))
		return
	} else if histErr != nil {
		d.mu.Lock()
		holdFailover := e.ExternalFailover &&
			d.entries[e.Key] == e && !e.Resolved && !e.Superseded && !e.ExternallyPosted &&
			e.DuplicateOfKey == "" && !e.MachineDown && !d.machinesDown[e.MachineID] && !d.stopped &&
			(e.Decision.Status == "" || e.Decision.Status == "pending")
		if holdFailover {
			e.PostTimer = d.clock.AfterFunc(ExternalPostCheckInterval, func() {
				d.mu.Lock()
				e.PostTimer = nil
				d.mu.Unlock()
				d.postDecision(e)
			})
		}
		d.mu.Unlock()
		if holdFailover {
			d.log(fmt.Sprintf("外部投稿からの切替中に履歴確認が失敗したため60秒後に再確認します: %s", dec.DecisionID))
			return
		}
	}

	d.mu.Lock()
	if e.Resolved || e.Superseded || e.ExternallyPosted || e.DuplicateOfKey != "" || e.MachineDown ||
		d.stopped || d.machinesDown[e.MachineID] || d.entries[e.Key] != e ||
		(e.Decision.Status != "" && e.Decision.Status != "pending") ||
		d.markDuplicateIfActiveLocked(e) {
		d.mu.Unlock()
		return
	}
	d.mu.Unlock()

	blocks := BuildDecisionBlocks(BlockOptions{
		Decision: dec,
		Machine:  machine,
		Status:   "pending",
		Mention:  d.slack.MentionText(),
		Now:      d.clock.Now(),
	})
	pages := BlockPages(blocks)
	fallback := FallbackText(dec, machine)
	if len(pages) > 1 {
		fallback = PageFallback(pages[0])
	}
	var firstBlocks []map[string]any
	if len(pages) > 0 {
		firstBlocks = pages[0]
	}

	ts, err := d.slack.PostMessage(d.ctxOrBg(), fallback, firstBlocks)
	if err != nil {
		d.log(fmt.Sprintf("Slack 投稿に失敗 (%s): %v", dec.DecisionID, err))
		d.mu.Lock()
		if !e.Resolved && !e.Superseded && !e.ExternallyPosted && e.DuplicateOfKey == "" && !e.MachineDown && !d.machinesDown[e.MachineID] && !d.stopped && d.entries[e.Key] == e {
			retryInterval := d.cfg.PostRetryInterval
			if retryInterval <= 0 {
				retryInterval = PostRetryInterval
			}
			e.PostTimer = d.clock.AfterFunc(retryInterval, func() {
				d.mu.Lock()
				e.PostTimer = nil
				d.mu.Unlock()
				d.postDecision(e)
			})
		}
		d.mu.Unlock()
		return
	}

	d.mu.Lock()
	evictedOrInvalid := e.Superseded || e.ExternallyPosted || e.MachineDown || d.machinesDown[e.MachineID] || d.entries[e.Key] != e || d.stopped
	if e.Resolved {
		hasPendingDelivery := e.Decision.Delivery != nil && (e.Decision.Delivery.Status == "pending" || e.Decision.Delivery.Status == "failed")
		if !hasPendingDelivery || evictedOrInvalid {
			d.mu.Unlock()
			d.deletePostByTS(postRef{Channel: d.slack.ChannelID(), TS: ts}, func() bool { return true }, nil)
			return
		}
	} else if evictedOrInvalid {
		d.mu.Unlock()
		d.deletePostByTS(postRef{Channel: d.slack.ChannelID(), TS: ts}, func() bool { return true }, nil)
		return
	}
	e.Post = &postRef{Channel: d.slack.ChannelID(), TS: ts}
	e.ExternalFailover = false
	e.Continuations = nil
	d.posts[e.Key] = &storedPost{
		Channel:       d.slack.ChannelID(),
		TS:            ts,
		MachineID:     e.MachineID,
		DecisionID:    dec.DecisionID,
		AnswerReady:   e.AnswerReady,
		Continuations: []string{},
	}
	d.savePostsFileLocked()
	resolved := e.Resolved
	decChanged := e.Decision.DecisionID != dec.DecisionID || len(e.Decision.Options) != len(dec.Options)
	d.mu.Unlock()

	if resolved {
		d.finishResolvedPost(e)
		return
	}
	if decChanged || len(pages) > 1 {
		d.renderPending(e)
	}
	d.schedulePostReactions(e)
	d.log(fmt.Sprintf("Slack へ投稿: %s (%s)", dec.DecisionID, ts))
	if e.MachineID == "local" && len(dec.Attachments) > 0 {
		go d.attachExplicit(e)
	} else if d.cfg.AttachLocalMedia {
		go d.attachPages(e, false)
	}
}

// attachExplicit uploads files explicitly whitelisted via `ikesu decision ask --attach`.
func (d *Daemon) attachExplicit(e *slackEntry) {
	d.mu.Lock()
	if e.PagesAttached || e.MachineID != "local" || e.Post == nil || len(e.Decision.Attachments) == 0 {
		d.mu.Unlock()
		return
	}
	e.PagesAttached = true
	post := e.Post
	paths := append([]string(nil), e.Decision.Attachments...)
	d.mu.Unlock()

	for _, file := range FilterAttachableFiles(paths) {
		d.mu.Lock()
		stop := e.Resolved || d.stopped || e.Post != post
		d.mu.Unlock()
		if stop {
			return
		}
		if _, err := d.slack.UploadFileToThread(d.ctxOrBg(), file, "", "", post.TS); err != nil {
			d.log(fmt.Sprintf("明示添付ファイルの送信に失敗 (%s): %v", filepath.Base(file), err))
		} else {
			d.log(fmt.Sprintf("Slack のスレッドへ明示添付ファイルを送信: %s (%s)", filepath.Base(file), post.TS))
		}
	}
}

// attachPages attaches local HTML pages and videos named in the decision body
// to the decision's Slack thread, once. When force is false, AttachLocalMedia
// must be enabled; when force is true (human :outbox_tray: reaction), it runs
// even when auto-upload is disabled.
func (d *Daemon) attachPages(e *slackEntry, force bool) {
	d.mu.Lock()
	if (!force && !d.cfg.AttachLocalMedia) || e.PagesAttached || e.MachineID != "local" || e.Post == nil {
		d.mu.Unlock()
		return
	}
	e.PagesAttached = true
	post := e.Post
	body := ""
	if e.Decision.Body != nil {
		body = *e.Decision.Body
	}
	d.mu.Unlock()

	for _, file := range AttachableMedia(body) {
		d.mu.Lock()
		stop := e.Resolved || d.stopped || e.Post != post
		d.mu.Unlock()
		if stop {
			return
		}
		if _, err := d.slack.UploadFileToThread(d.ctxOrBg(), file, "", "", post.TS); err != nil {
			d.log(fmt.Sprintf("ファイルの添付に失敗 (%s): %v", filepath.Base(file), err))
		} else {
			d.log(fmt.Sprintf("Slack のスレッドにファイルを添付: %s (%s)", filepath.Base(file), post.TS))
		}
	}
}

func (d *Daemon) establishAnswerBaseline(e *slackEntry) bool {
	e.BaselineOnce.Lock()
	defer e.BaselineOnce.Unlock()

	d.mu.Lock()
	if e.WaitingGuardRefresh {
		d.mu.Unlock()
		return false
	}
	if e.AnswerReady {
		d.mu.Unlock()
		return true
	}
	if e.Post == nil {
		d.mu.Unlock()
		return false
	}
	postTS := e.Post.TS
	postCopy := *e.Post
	d.mu.Unlock()

	ctx := d.ctxOrBg()
	msg, err1 := d.slack.Message(ctx, postTS)
	replies, err2 := d.slack.Replies(ctx, postTS)
	if err1 != nil && !errors.Is(err1, ErrMessageNotFound) || err2 != nil {
		err := err1
		if err == nil || errors.Is(err, ErrMessageNotFound) {
			err = err2
		}
		d.log(fmt.Sprintf("使い回す投稿の既読化に失敗: %v", err))
		return false
	}

	d.mu.Lock()
	defer d.mu.Unlock()
	if e.Resolved || !d.ownsPostLocked(e.Key, &postCopy) {
		return false
	}
	if msg != nil {
		for _, r := range msg.Reactions {
			for _, u := range r.Users {
				if u != d.botUserID {
					e.SeenReactions[r.Name+":"+u] = true
				}
			}
		}
	}
	for _, rep := range replies {
		if rep.TS != "" {
			e.SeenReplies[rep.TS] = true
		}
	}
	e.AnswerReady = true
	if sp := d.posts[e.Key]; sp != nil {
		sp.AnswerAfter = e.AnswerAfter
		sp.AnswerReady = true
		sp.SeenReactions = mapKeys(e.SeenReactions)
		d.savePostsFileLocked()
	}
	return true
}

func (d *Daemon) eventIsCurrentLocked(e *slackEntry, tsStr string) bool {
	if !e.AnswerReady {
		return false
	}
	if e.AnswerAfter <= 0 {
		return true
	}
	v, err := strconv.ParseFloat(tsStr, 64)
	if err != nil {
		return false
	}
	return v > e.AnswerAfter
}

func (d *Daemon) renderPending(e *slackEntry) {
	e.RenderMu.Lock()
	defer e.RenderMu.Unlock()

	rendered := d.renderPendingNow(e)
	d.mu.Lock()
	if rendered && e.WaitingGuardRefresh && !e.Resolved && d.ownsPostLocked(e.Key, e.Post) {
		e.AnswerAfter = float64(d.clock.Now().UnixMilli()) / 1000.0
		e.WaitingGuardRefresh = false
		if sp := d.posts[e.Key]; sp != nil {
			sp.AnswerAfter = e.AnswerAfter
			sp.WaitingGuardRefresh = false
			d.savePostsFileLocked()
		}
		d.mu.Unlock()
		d.establishAnswerBaseline(e)
		return
	}
	d.mu.Unlock()
}

func (d *Daemon) renderPendingNow(e *slackEntry) bool {
	d.mu.Lock()
	if e.Post == nil || e.Resolved {
		d.mu.Unlock()
		return false
	}
	post := *e.Post
	dec := e.Decision
	machine := e.Machine
	repeat := e.RepeatCount
	d.mu.Unlock()

	blocks := BuildDecisionBlocks(BlockOptions{
		Decision:    dec,
		Machine:     machine,
		Status:      "pending",
		Mention:     d.slack.MentionText(),
		Now:         d.clock.Now(),
		RepeatCount: repeat,
	})
	pages := BlockPages(blocks)
	fallback := FallbackText(dec, machine)
	if len(pages) > 1 {
		fallback = PageFallback(pages[0])
	}
	var firstBlocks []map[string]any
	if len(pages) > 0 {
		firstBlocks = pages[0]
	}

	stillOwned := func() bool {
		d.mu.Lock()
		defer d.mu.Unlock()
		return !e.Resolved && d.ownsPostLocked(e.Key, &post)
	}
	if err := d.retryPostMutation(func() error {
		if !stillOwned() {
			return nil
		}
		return d.slack.UpdateMessage(d.ctxOrBg(), post.TS, fallback, firstBlocks)
	}, stillOwned); err != nil {
		d.log(fmt.Sprintf("投稿の再表示に失敗 (%s): %v", dec.DecisionID, err))
		d.mu.Lock()
		if !e.Resolved && !d.stopped && e.PostTimer == nil {
			retryInterval := d.cfg.PostRetryInterval
			if retryInterval <= 0 {
				retryInterval = PostRetryInterval
			}
			e.PostTimer = d.clock.AfterFunc(retryInterval, func() {
				d.mu.Lock()
				e.PostTimer = nil
				d.mu.Unlock()
				d.renderPending(e)
			})
		}
		d.mu.Unlock()
		return false
	}
	if len(pages) > 1 {
		d.renderContinuations(e, &post, pages[1:])
	} else {
		d.renderContinuations(e, &post, nil)
	}
	return true
}

func (d *Daemon) renderContinuations(e *slackEntry, post *postRef, chunks [][]map[string]any) {
	stillOwned := func() bool {
		d.mu.Lock()
		defer d.mu.Unlock()
		return !e.Resolved && d.ownsPostLocked(e.Key, post)
	}
	for i, chunk := range chunks {
		if !stillOwned() {
			return
		}
		d.mu.Lock()
		var existingTS string
		if i < len(e.Continuations) {
			existingTS = e.Continuations[i]
		}
		d.mu.Unlock()
		fb := PageFallback(chunk)
		if existingTS != "" {
			if err := d.retryPostMutation(func() error {
				return d.slack.UpdateMessage(d.ctxOrBg(), existingTS, fb, chunk)
			}, stillOwned); err != nil {
				return
			}
		} else {
			var createdTS string
			if err := d.retryPostMutation(func() error {
				var perr error
				createdTS, perr = d.slack.PostThreadBlocks(d.ctxOrBg(), post.TS, fb, chunk)
				return perr
			}, stillOwned); err != nil || createdTS == "" {
				return
			}
			d.mu.Lock()
			e.Continuations = append(e.Continuations, createdTS)
			if sp := d.posts[e.Key]; sp != nil {
				sp.Continuations = append([]string(nil), e.Continuations...)
				d.savePostsFileLocked()
			}
			d.mu.Unlock()
		}
	}
	for stillOwned() {
		d.mu.Lock()
		if len(e.Continuations) <= len(chunks) {
			d.mu.Unlock()
			break
		}
		lastTS := e.Continuations[len(e.Continuations)-1]
		d.mu.Unlock()
		if err := d.retryPostMutation(func() error {
			return d.slack.DeleteMessage(d.ctxOrBg(), lastTS)
		}, stillOwned); err != nil {
			break
		}
		d.mu.Lock()
		if len(e.Continuations) > len(chunks) {
			e.Continuations = e.Continuations[:len(e.Continuations)-1]
			if sp := d.posts[e.Key]; sp != nil {
				sp.Continuations = append([]string(nil), e.Continuations...)
				d.savePostsFileLocked()
			}
		}
		d.mu.Unlock()
	}
}

func (d *Daemon) updatePostStatus(e *slackEntry, status string, decision api.Decision) bool {
	d.mu.Lock()
	post := e.Post
	if !d.ownsPostLocked(e.Key, post) {
		d.mu.Unlock()
		return false
	}
	postCopy := *post
	machine := e.Machine
	d.mu.Unlock()

	var text string
	if decision.Delivery != nil && decision.Delivery.Status == "pending" {
		text = "配達待ち：Codex が入力を待つ状態になったら、会話で届けます\n" + decision.Delivery.Text
	} else if decision.Delivery != nil && decision.Delivery.Status == "failed" {
		reason := decision.Delivery.Reason
		if reason == "" {
			reason = "理由不明"
		}
		text = "届けられなかった：" + reason + "\n" + decision.Delivery.Text
	} else {
		name := decision.Title
		if name == "" {
			name = decision.DecisionID
		}
		text = cleanStatusPlain(status) + ": " + name
	}

	blocks := BuildDecisionBlocks(BlockOptions{
		Decision: decision,
		Machine:  machine,
		Status:   status,
		Mention:  d.slack.MentionText(),
		Now:      d.clock.Now(),
	})
	stillOwned := func() bool {
		d.mu.Lock()
		defer d.mu.Unlock()
		return d.ownsPostLocked(e.Key, &postCopy)
	}
	if err := d.retryPostMutation(func() error {
		return d.slack.UpdateMessage(d.ctxOrBg(), postCopy.TS, text, blocks)
	}, stillOwned); err != nil {
		d.log(fmt.Sprintf("投稿の更新に失敗 (%s): %v", decision.DecisionID, err))
		return false
	}
	return true
}

func (d *Daemon) onResolved(mid string, decision api.Decision) {
	key := core.DecisionKey(mid, decision.DecisionID)
	d.mu.Lock()
	e := d.entries[key]
	if e == nil {
		var ref *postRef
		if sp := d.posts[key]; sp != nil {
			ref = &postRef{Channel: sp.Channel, TS: sp.TS}
		}
		e = &slackEntry{
			Key:       key,
			MachineID: mid,
			Machine:   core.Machine{ID: mid, Label: mid},
			Decision:  decision,
			Post:      ref,
		}
	}
	e.Resolved = true
	d.cancelPostReactionsLocked(e)
	d.clearReactionLocked(e)
	e.Decision = decision
	if e.AnswerRetryTimer != nil {
		e.AnswerRetryTimer.Stop()
		e.AnswerRetryTimer = nil
	}
	d.stopEntryTimersLocked(e)
	if e.Superseded {
		delete(d.posts, key)
		d.savePostsFileLocked()
	}
	delivDone := make(chan struct{})
	e.DeliveryDone = delivDone
	d.mu.Unlock()

	// Barrier: wait until an in-flight render of this post ends.
	e.RenderMu.Lock()
	e.RenderMu.Unlock() //nolint:staticcheck // SA2001: intentional barrier
	finished := d.finishResolvedPost(e)
	close(delivDone)

	if decision.Delivery != nil && decision.Delivery.Status == "pending" {
		return
	}
	d.mu.Lock()
	if decision.Delivery != nil && decision.Delivery.Status == "failed" {
		if !finished {
			d.mu.Unlock()
			return
		}
		delete(d.posts, key)
		d.savePostsFileLocked()
	}
	delete(d.entries, key)
	d.mu.Unlock()
	d.log(fmt.Sprintf("決定済み: %s (%s)", decision.DecisionID, decision.Status))
}

func (d *Daemon) ownsPostLocked(key string, post *postRef) bool {
	if post == nil {
		return false
	}
	owner := d.posts[key]
	return owner != nil && !owner.Superseded && owner.TS == post.TS && owner.Channel == post.Channel
}

func (d *Daemon) finishResolvedPost(e *slackEntry) bool {
	d.mu.Lock()
	if !d.ownsPostLocked(e.Key, e.Post) {
		d.mu.Unlock()
		return false
	}
	dec := e.Decision
	post := *e.Post
	mid := e.MachineID
	existingDone := e.ResolveDone
	if dec.Delivery != nil && (dec.Delivery.Status == "pending" || dec.Delivery.Status == "failed") {
		d.mu.Unlock()
		return d.updatePostStatus(e, "answered", dec)
	}
	if existingDone != nil {
		d.mu.Unlock()
		<-existingDone
		return true
	}
	done := make(chan struct{})
	e.ResolveDone = done
	d.mu.Unlock()

	defer close(done)

	status := dec.Status
	if status == "" {
		status = "answered"
	}
	if status == "cancelled" {
		rec := d.rememberReusablePost(mid, dec, post, e.Key)
		if rec != nil {
			d.wg.Add(1)
			go func() {
				defer d.wg.Done()
				defer close(rec.CleanupDone)
				canDelete := func() bool {
					d.mu.Lock()
					defer d.mu.Unlock()
					return d.ownsPostLocked(e.Key, &post) && (!rec.Claimed || rec.DeletionStarted)
				}
				deleted := d.deletePostByTS(post, canDelete, func() {
					d.mu.Lock()
					rec.DeletionStarted = true
					d.mu.Unlock()
				})
				d.mu.Lock()
				if deleted && d.ownsPostLocked(e.Key, &post) {
					delete(d.posts, e.Key)
					d.savePostsFileLocked()
					qkey := questionKey(mid, dec)
					if d.reusablePosts[qkey] == rec {
						if rec.Timer != nil {
							rec.Timer.Stop()
						}
						delete(d.reusablePosts, qkey)
					}
				}
				d.mu.Unlock()
			}()
		}
		return true
	}
	d.deletePost(e)
	return true
}

func (d *Daemon) retryPostMutation(op func() error, stillOwned func() bool) error {
	attempts := d.cfg.PostMutationAttempts
	if attempts <= 0 {
		attempts = PostMutationAttempts
	}
	retryWait := d.cfg.PostMutationRetry
	if retryWait <= 0 {
		retryWait = PostRetryInterval
	}
	for attempt := 1; ; attempt++ {
		if stillOwned != nil && !stillOwned() {
			return nil
		}
		err := op()
		if err == nil {
			return nil
		}
		d.mu.Lock()
		stopped := d.stopped
		d.mu.Unlock()
		if !IsTransportError(err) || attempt >= attempts || stopped {
			return err
		}
		timer := time.NewTimer(retryWait)
		select {
		case <-timer.C:
		case <-d.ctxOrBg().Done():
			timer.Stop()
			return err
		}
	}
}

func (d *Daemon) deletePost(e *slackEntry) {
	d.mu.Lock()
	if e.Post == nil {
		d.mu.Unlock()
		return
	}
	post := *e.Post
	stillOwned := func() bool {
		d.mu.Lock()
		defer d.mu.Unlock()
		return d.ownsPostLocked(e.Key, &post)
	}
	if !d.ownsPostLocked(e.Key, &post) {
		d.mu.Unlock()
		return
	}
	d.cancelPostReactionsLocked(e)
	d.mu.Unlock()

	if d.deletePostByTS(post, stillOwned, nil) {
		d.mu.Lock()
		if d.ownsPostLocked(e.Key, &post) {
			e.Post = nil
			delete(d.posts, e.Key)
			d.savePostsFileLocked()
		}
		d.mu.Unlock()
	}
}

func (d *Daemon) deletePostByTS(post postRef, stillOwned func() bool, onDeleteStart func()) bool {
	if !stillOwned() {
		return false
	}
	replies, err := d.slack.Replies(d.ctxOrBg(), post.TS)
	if err != nil {
		d.log(fmt.Sprintf("スレッド返信の取得に失敗 (%s): %v", post.TS, err))
	} else {
		for _, rep := range replies {
			if rep.TS == post.TS {
				continue
			}
			if rep.BotID == "" && rep.User != d.botUserID {
				continue
			}
			for _, f := range rep.Files {
				if f.ID == "" {
					continue
				}
				if err := d.slack.DeleteFile(d.ctxOrBg(), f.ID); err != nil {
					d.log(fmt.Sprintf("添付ファイルの削除に失敗 (%s): %v", f.ID, err))
				}
			}
			_ = d.retryPostMutation(func() error {
				return d.slack.DeleteMessage(d.ctxOrBg(), rep.TS)
			}, stillOwned)
		}
	}
	err = d.retryPostMutation(func() error {
		if onDeleteStart != nil {
			onDeleteStart()
		}
		return d.slack.DeleteMessage(d.ctxOrBg(), post.TS)
	}, stillOwned)
	if err != nil {
		var apiErr *APIError
		if errors.As(err, &apiErr) && apiErr.Code == "message_not_found" {
			return true
		}
		d.log(fmt.Sprintf("Slack 投稿の削除に失敗 (%s): %v", post.TS, err))
		return false
	}
	if !stillOwned() {
		return false
	}
	d.log(fmt.Sprintf("Slack 投稿を削除: %s", post.TS))
	return true
}

func (d *Daemon) rememberReusablePost(mid string, decision api.Decision, post postRef, mapKey string) *reusablePost {
	d.mu.Lock()
	defer d.mu.Unlock()
	if !d.ownsPostLocked(mapKey, &post) {
		return nil
	}
	now := d.clock.Now()
	for k, rec := range d.reusablePosts {
		if now.Sub(rec.At) > d.recreateReuse {
			delete(d.reusablePosts, k)
		}
	}
	qkey := questionKey(mid, decision)
	if prev := d.reusablePosts[qkey]; prev != nil && prev.Timer != nil {
		prev.Timer.Stop()
	}
	rec := &reusablePost{
		Channel:     post.Channel,
		TS:          post.TS,
		At:          now,
		MapKey:      mapKey,
		CleanupDone: make(chan struct{}),
	}
	rec.Timer = d.clock.AfterFunc(d.recreateReuse, func() {
		d.mu.Lock()
		if d.reusablePosts[qkey] != rec {
			d.mu.Unlock()
			return
		}
		delete(d.reusablePosts, qkey)
		d.mu.Unlock()

		stillOwned := func() bool {
			d.mu.Lock()
			defer d.mu.Unlock()
			return d.ownsPostLocked(mapKey, &postRef{Channel: rec.Channel, TS: rec.TS})
		}
		if d.deletePostByTS(postRef{Channel: rec.Channel, TS: rec.TS}, stillOwned, nil) && stillOwned() {
			d.mu.Lock()
			delete(d.posts, mapKey)
			d.savePostsFileLocked()
			d.mu.Unlock()
		}
	})
	d.reusablePosts[qkey] = rec
	return rec
}

func (d *Daemon) takeReusablePost(e *slackEntry, dec api.Decision) *reusablePost {
	qkey := questionKey(e.MachineID, dec)
	d.mu.Lock()
	rec := d.reusablePosts[qkey]
	if rec == nil {
		d.mu.Unlock()
		return nil
	}
	delete(d.reusablePosts, qkey)
	rec.Claimed = true
	if rec.Timer != nil {
		rec.Timer.Stop()
	}
	cleanupDone := rec.CleanupDone
	d.mu.Unlock()

	if cleanupDone != nil {
		<-cleanupDone
	}

	d.mu.Lock()
	defer d.mu.Unlock()
	if d.clock.Now().Sub(rec.At) > d.recreateReuse ||
		!d.ownsPostLocked(rec.MapKey, &postRef{Channel: rec.Channel, TS: rec.TS}) {
		return nil
	}
	return rec
}

func (d *Daemon) onMachineDown(mid, reason string) {
	d.mu.Lock()
	logDown := !d.machinesDown[mid] || d.machineDownReasons[mid] != reason
	d.machinesDown[mid] = true
	d.machineDownReasons[mid] = reason
	handled := make(map[string]bool)
	downedKeys := make(map[string]bool)
	var toDelete []*slackEntry
	for _, e := range d.entries {
		if e.MachineID != mid {
			continue
		}
		downedKeys[e.Key] = true
		d.stopEntryTimersLocked(e)
		if e.AnswerRetryTimer != nil {
			e.AnswerRetryTimer.Stop()
			e.AnswerRetryTimer = nil
		}
		e.MachineDown = true
		if e.Post == nil {
			d.clearReactionLocked(e)
			delete(d.entries, e.Key)
			continue
		}
		d.cancelPostReactionsLocked(e)
		if e.ReactionTimer != nil {
			e.ReactionTimer.Stop()
		}
		handled[e.Key] = true
		if e.Decision.Delivery != nil && e.Decision.Delivery.Status == "pending" {
			continue
		}
		toDelete = append(toDelete, e)
	}
	var failover []*slackEntry
	if len(downedKeys) > 0 {
		for _, other := range d.entries {
			if other.DuplicateOfKey == "" || !downedKeys[other.DuplicateOfKey] {
				continue
			}
			other.DuplicateOfKey = ""
			if other.Post == nil && !other.Resolved && !other.Superseded && !other.ExternallyPosted && !other.MachineDown && !d.machinesDown[other.MachineID] {
				failover = append(failover, other)
			}
		}
	}
	type orphanItem struct {
		key  string
		post postRef
	}
	var orphans []orphanItem
	for k, sp := range d.posts {
		if sp.MachineID != mid || handled[k] {
			continue
		}
		orphans = append(orphans, orphanItem{key: k, post: postRef{Channel: sp.Channel, TS: sp.TS}})
	}
	d.mu.Unlock()

	for _, e := range toDelete {
		d.deletePost(e)
	}
	removedOrphans := false
	for _, o := range orphans {
		stillOwned := func() bool {
			d.mu.Lock()
			defer d.mu.Unlock()
			return d.ownsPostLocked(o.key, &o.post)
		}
		if d.deletePostByTS(o.post, stillOwned, nil) && stillOwned() {
			d.mu.Lock()
			delete(d.posts, o.key)
			removedOrphans = true
			d.mu.Unlock()
		}
	}
	if removedOrphans {
		d.mu.Lock()
		d.savePostsFileLocked()
		d.mu.Unlock()
	}
	for _, other := range failover {
		if !d.routeEntry(other) {
			d.armLegacy(other)
		}
	}
	if logDown {
		d.log(fmt.Sprintf("マシン切断: %s (%s)", mid, reason))
	}
}

func (d *Daemon) onMachineUp(mid string) {
	d.mu.Lock()
	wasDown := d.machinesDown[mid]
	delete(d.machinesDown, mid)
	delete(d.machineDownReasons, mid)
	delay := d.cfg.ReconcileDelay
	if delay <= 0 {
		delay = 3 * time.Second
	}
	d.mu.Unlock()
	if wasDown {
		d.log("マシン復帰: " + mid)
	}
	d.wg.Add(1)
	d.clock.AfterFunc(delay, func() {
		defer d.wg.Done()
		d.reconcileMachine(mid)
	})
}

func (d *Daemon) reconcileMachine(mid string) {
	d.mu.Lock()
	var stale []*slackEntry
	for _, e := range d.entries {
		if e.MachineID != mid || e.Resolved || e.Superseded || e.ExternallyPosted || e.DuplicateOfKey != "" {
			continue
		}
		if e.MachineDown || (e.Post == nil && !e.Posting && e.PostTimer == nil && e.RouteTimer == nil && !e.WaitingForView) {
			stale = append(stale, e)
		}
	}
	for k, sp := range d.posts {
		if sp.MachineID == mid && d.entries[k] == nil {
			stale = append(stale, &slackEntry{
				Key:         k,
				MachineID:   mid,
				Machine:     core.Machine{ID: mid, Label: mid},
				Decision:    api.Decision{DecisionID: sp.DecisionID},
				Post:        &postRef{Channel: sp.Channel, TS: sp.TS},
				Superseded:  sp.Superseded,
				AnswerReady: true,
			})
		}
	}
	ctx := d.ctxOrBgLocked()
	d.mu.Unlock()

	for _, e := range stale {
		did := e.Decision.DecisionID
		if did == "" {
			continue
		}
		cur, err := d.getDecision(ctx, mid, did)
		if err != nil {
			d.log(fmt.Sprintf("decision get に失敗 (%s/%s): %v", mid, did, err))
			continue
		}
		if e.Decision.Delivery != nil && e.Decision.Delivery.Status == "pending" {
			deliv := cur.Delivery
			if deliv == nil || !slices.Contains([]string{"pending", "delivered", "failed"}, deliv.Status) {
				deliv = &api.DecisionDelivery{
					Status: "failed",
					Text:   e.Decision.Delivery.Text,
					Reason: "サーバーの再起動",
				}
			}
			cur.Delivery = deliv
			d.mu.Lock()
			e.MachineDown = false
			d.mu.Unlock()
			d.onUpdated(mid, e.Machine, cur)
			continue
		}
		if cur.Status != "pending" {
			d.onResolved(mid, cur)
			continue
		}
		d.mu.Lock()
		if d.stopped || d.machinesDown[mid] || e.Resolved || e.Superseded || e.ExternallyPosted || e.DuplicateOfKey != "" {
			d.mu.Unlock()
			continue
		}
		if existing := d.entries[e.Key]; existing != nil && existing != e {
			d.mu.Unlock()
			continue
		}
		e.MachineDown = false
		e.Decision = cur
		if d.entries[e.Key] == nil {
			d.entries[e.Key] = e
		}
		hasPost := e.Post != nil
		d.mu.Unlock()

		if hasPost {
			d.renderPending(e)
		} else if !d.routeEntry(e) {
			d.armLegacy(e)
		}
		d.mu.Lock()
		if e.ReactionDraft != nil {
			d.armReactionLocked(e)
		}
		d.mu.Unlock()
	}
}

// ---- Answering, reaction grace & thread replies ----

func (d *Daemon) pendingEntryByTSLocked(ts string) *slackEntry {
	for _, e := range d.entries {
		if e.Post != nil && e.Post.TS == ts && !e.Resolved && e.AnswerReady {
			return e
		}
	}
	return nil
}

type answerParams struct {
	OptionIDs []string
	Text      string
	Via       string
}

func (d *Daemon) submitAnswer(e *slackEntry, p answerParams) {
	d.mu.Lock()
	if e.Resolved || e.AnswerPending || !e.AnswerReady {
		d.mu.Unlock()
		return
	}
	d.clearReactionLocked(e)
	e.AnswerPending = true
	did := e.Decision.DecisionID
	mid := e.MachineID
	machine := e.Machine
	ctx := d.ctxOrBgLocked()
	d.mu.Unlock()

	args := []string{"decision", "answer", did}
	args = append(args, p.OptionIDs...)
	args = append(args, "--responder", Responder, "--machine", mid)
	if p.Text != "" {
		args = append(args, "--text", p.Text)
	}
	optSummary := "-"
	if len(p.OptionIDs) > 0 {
		optSummary = strings.Join(p.OptionIDs, ",")
	}
	d.log(fmt.Sprintf("回答を送信: %s option=%s via=%s", did, optSummary, p.Via))

	res := d.runAnswer(ctx, args)
	if res.Code == 0 {
		return
	}

	d.mu.Lock()
	e.AnswerPending = false
	d.mu.Unlock()

	combined := res.Stdout + "\n" + res.Stderr
	if strings.Contains(combined, "decision_already_resolved") {
		d.postThreadNote(e, "ほかの窓口で決定済みでした。")
		return
	}

	if approvalURL := matchTailscaleURL(combined); approvalURL != "" {
		d.mu.Lock()
		if e.Resolved {
			d.mu.Unlock()
			return
		}
		e.AnswerRetries++
		retries := e.AnswerRetries
		firstTime := e.LastApprovalURL != approvalURL
		if firstTime {
			e.LastApprovalURL = approvalURL
		}
		d.mu.Unlock()

		d.log(fmt.Sprintf("回答を送れません (%s): Tailscale の承認待ち %s（%d回目）", did, approvalURL, retries))
		if firstTime {
			mLabel := machine.Label
			if mLabel == "" {
				mLabel = mid
			}
			d.postThreadNote(e, fmt.Sprintf("回答はまだ %s に届いていません。%s への接続に Tailscale の承認が必要です: %s\n承認すると、この回答を自動で送り直します。", mLabel, mLabel, approvalURL))
		}
		if retries < AnswerRetryLimit {
			interval := d.cfg.AnswerRetryInterval
			if interval <= 0 {
				interval = AnswerRetryInterval
			}
			d.mu.Lock()
			if e.AnswerRetryTimer != nil {
				e.AnswerRetryTimer.Stop()
			}
			e.AnswerRetryTimer = d.clock.AfterFunc(interval, func() {
				d.mu.Lock()
				resolved := e.Resolved
				d.mu.Unlock()
				if !resolved {
					d.submitAnswer(e, answerParams{
						OptionIDs: p.OptionIDs,
						Text:      p.Text,
						Via:       p.Via + " (resend)",
					})
				}
			})
			d.mu.Unlock()
		}
		return
	}

	lines := strings.Split(strings.TrimSpace(combined), "\n")
	detail := "unknown"
	if len(lines) > 0 && lines[len(lines)-1] != "" {
		detail = lines[len(lines)-1]
		if len(detail) > 300 {
			detail = detail[:300]
		}
	}
	d.log(fmt.Sprintf("回答の送信に失敗 (%s): %s", did, detail))
	d.postThreadNote(e, "回答を送れませんでした: "+detail)
}

func (d *Daemon) postThreadNote(e *slackEntry, text string) {
	d.mu.Lock()
	if e.Post == nil {
		d.mu.Unlock()
		return
	}
	ts := e.Post.TS
	d.mu.Unlock()
	if _, err := d.slack.PostThreadReply(d.ctxOrBg(), ts, text); err != nil {
		d.log(fmt.Sprintf("スレッドへの書き込みに失敗: %v", err))
	}
}

func (d *Daemon) clearReactionLocked(e *slackEntry) {
	if e.ReactionTimer != nil {
		e.ReactionTimer.Stop()
		e.ReactionTimer = nil
	}
	e.ReactionDraft = nil
}

func (d *Daemon) armReactionLocked(e *slackEntry) {
	if e.ReactionTimer != nil {
		e.ReactionTimer.Stop()
		e.ReactionTimer = nil
	}
	draft := e.ReactionDraft
	if draft == nil || e.Resolved || e.MachineDown || d.stopped {
		return
	}
	wait := max(0, draft.Deadline.Sub(d.clock.Now()))
	e.ReactionTimer = d.clock.AfterFunc(wait, func() {
		d.finishReaction(e, draft, nil)
	})
}

func (d *Daemon) stageReactionLocked(e *slackEntry, optionIDs []string, text, via string, deadline time.Time, afterSec float64, confirmed bool) {
	if e.Resolved || e.AnswerPending || (e.ReactionDraft != nil && e.ReactionDraft.Closing) {
		return
	}
	if text == "" && e.ReactionDraft != nil {
		text = e.ReactionDraft.Text
	}
	e.ReactionDraft = &reactionDraft{
		OptionIDs: append([]string(nil), optionIDs...),
		Text:      text,
		Via:       via,
		Deadline:  deadline,
		AfterSec:  afterSec,
		Confirmed: confirmed,
	}
	d.armReactionLocked(e)
}

type entryHistory struct {
	Message *SlackMessage
	Replies []SlackMessage
}

func (d *Daemon) readEntryHistory(e *slackEntry) (*entryHistory, error) {
	d.mu.Lock()
	if e.Post == nil {
		d.mu.Unlock()
		return nil, fmt.Errorf("Slack の最新の番号・返信を確認できません")
	}
	postTS := e.Post.TS
	d.mu.Unlock()

	ctx := d.ctxOrBg()
	msg, err1 := d.slack.Message(ctx, postTS)
	replies, err2 := d.slack.Replies(ctx, postTS)
	if err1 != nil || err2 != nil || msg == nil || msg.TS != postTS {
		return nil, fmt.Errorf("Slack の最新の番号・返信を確認できません")
	}
	return &entryHistory{Message: msg, Replies: replies}, nil
}

func (d *Daemon) applyEntryHistory(e *slackEntry, h *entryHistory, before time.Time) {
	d.pollEntryReactions(e, h.Message)
	d.mu.Lock()
	stillPending := !e.Resolved && !e.AnswerPending
	var after float64
	if e.ReactionDraft != nil {
		after = e.ReactionDraft.AfterSec
	}
	d.mu.Unlock()
	if stillPending {
		d.pollEntryReplies(e, after, before, h.Replies)
	}
}

func (d *Daemon) finishReaction(e *slackEntry, draft *reactionDraft, history *entryHistory) {
	d.mu.Lock()
	if e.ReactionDraft != draft || draft.Checking || e.Resolved || e.AnswerPending || e.MachineDown || d.stopped {
		d.mu.Unlock()
		return
	}
	draft.Checking = true
	d.mu.Unlock()

	defer func() {
		d.mu.Lock()
		draft.Checking = false
		d.mu.Unlock()
	}()

	latest := history
	if latest == nil {
		var err error
		latest, err = d.readEntryHistory(e)
		if err != nil {
			d.log(fmt.Sprintf("番号の確定を保留（最新履歴を確認できません）: %v", err))
			return
		}
	}

	d.mu.Lock()
	if e.ReactionDraft != draft || e.Resolved || e.AnswerPending || e.MachineDown || d.stopped {
		d.mu.Unlock()
		return
	}
	deadline := draft.Deadline
	d.mu.Unlock()

	d.applyEntryHistory(e, latest, deadline)

	d.mu.Lock()
	if e.ReactionDraft != draft || draft.Deadline.After(d.clock.Now()) || e.Resolved || e.AnswerPending || e.MachineDown || d.stopped {
		d.mu.Unlock()
		return
	}
	draft.Closing = true
	optIDs := append([]string(nil), draft.OptionIDs...)
	txt := draft.Text
	via := draft.Via
	d.clearReactionLocked(e)
	d.mu.Unlock()

	if len(optIDs) > 0 || txt != "" {
		d.submitAnswer(e, answerParams{
			OptionIDs: optIDs,
			Text:      txt,
			Via:       via,
		})
	}
}

func (d *Daemon) removeNumberReaction(e *slackEntry, reactionName, user string) {
	d.mu.Lock()
	delete(e.SeenReactions, reactionName+":"+user)
	if reactionName == "white_check_mark" && e.Decision.MultiSelect {
		d.mu.Unlock()
		return
	}
	idx := slices.Index(NumberEmojis, reactionName)
	if idx < 0 || idx >= len(e.Decision.Options) {
		d.mu.Unlock()
		return
	}
	id := e.Decision.Options[idx].ID
	if id == "" || (e.ReactionDraft != nil && e.ReactionDraft.Closing) || e.AnswerPending || e.Resolved {
		d.mu.Unlock()
		return
	}
	delete(e.Selection, idx)
	now := d.clock.Now()
	e.HasLastNumber = true
	e.LastNumberAt = now
	draft := e.ReactionDraft
	if draft == nil {
		d.mu.Unlock()
		return
	}
	var kept []string
	for _, v := range draft.OptionIDs {
		if v != id {
			kept = append(kept, v)
		}
	}
	if len(kept) == 0 && draft.Text == "" {
		d.clearReactionLocked(e)
		d.mu.Unlock()
		return
	}
	d.stageReactionLocked(e, kept, draft.Text, draft.Via, now.Add(ReactionGrace), draft.AfterSec, draft.Confirmed)
	d.mu.Unlock()
}

// normalizeReplyText mirrors String.prototype.normalize("NFKC") for full-width digits/separators/spaces.
func normalizeReplyText(raw string) string {
	var b strings.Builder
	for _, r := range raw {
		switch {
		case r >= '０' && r <= '９':
			b.WriteRune('0' + (r - '０'))
		case r == '\u3000':
			b.WriteByte(' ')
		case r == '，':
			b.WriteByte(',')
		case r == '、':
			b.WriteRune('、')
		case unicode.IsSpace(r):
			b.WriteByte(' ')
		default:
			b.WriteRune(r)
		}
	}
	return strings.TrimSpace(b.String())
}

var replyNumberListRe = regexp.MustCompile(`^\d[\d\s,、]*$`)
var replySepRe = regexp.MustCompile(`[\s,、]+`)

func (d *Daemon) handleThreadReply(e *slackEntry, text, user string, ts time.Time) {
	trimmed := normalizeReplyText(text)
	if trimmed == "" {
		return
	}
	who := user
	if who == "" {
		who = "?"
	}
	via := "slack reply by " + who

	d.mu.Lock()
	options := e.Decision.Options
	acceptsMany := e.Decision.MultiSelect
	allowText := e.Decision.AllowText
	d.mu.Unlock()

	if replyNumberListRe.MatchString(trimmed) {
		tokens := replySepRe.Split(trimmed, -1)
		seenIdx := make(map[int]bool)
		var pickedIDs []string
		var pickedIndices []int
		for _, tok := range tokens {
			if tok == "" {
				continue
			}
			n, err := strconv.Atoi(tok)
			if err != nil {
				continue
			}
			idx := n - 1
			if idx >= 0 && idx < len(options) && !seenIdx[idx] {
				seenIdx[idx] = true
				pickedIDs = append(pickedIDs, options[idx].ID)
				pickedIndices = append(pickedIndices, idx)
			}
		}
		if !acceptsMany && len(pickedIDs) > 1 {
			pickedIDs = pickedIDs[:1]
			pickedIndices = pickedIndices[:1]
		}
		if len(pickedIDs) > 0 {
			d.mu.Lock()
			if acceptsMany {
				clear(e.Selection)
				for _, idx := range pickedIndices {
					e.Selection[idx] = true
				}
			}
			if e.ReactionDraft != nil {
				d.stageReactionLocked(e, pickedIDs, e.ReactionDraft.Text, via, d.clock.Now().Add(ReactionGrace), e.ReactionDraft.AfterSec, true)
				d.mu.Unlock()
				return
			}
			d.mu.Unlock()
			d.submitAnswer(e, answerParams{OptionIDs: pickedIDs, Via: via})
			return
		}
	}

	if allowText {
		d.mu.Lock()
		draft := e.ReactionDraft
		var deadline time.Time
		hasDeadline := false
		if draft != nil {
			deadline = draft.Deadline
			hasDeadline = true
		} else if e.HasLastNumber {
			deadline = e.LastNumberAt.Add(ReactionGrace)
			hasDeadline = true
		}
		if draft != nil || (hasDeadline && d.clock.Now().Before(deadline)) {
			if ts.After(deadline) {
				d.mu.Unlock()
				return
			}
			clear(e.Selection)
			if draft != nil && draft.Closing {
				draft.OptionIDs = nil
				draft.Text = trimmed
				draft.Via = via
				draft.Confirmed = false
			} else {
				var after float64
				if draft != nil {
					after = draft.AfterSec
				}
				d.stageReactionLocked(e, nil, trimmed, via, deadline, after, false)
			}
			d.mu.Unlock()
			return
		}
		d.mu.Unlock()
		d.submitAnswer(e, answerParams{Text: trimmed, Via: via})
		return
	}

	d.postThreadNote(e, "この判断待ちは自由記述を受け付けていません。数字のリアクションか、番号の返信で選んでください。")
}

func (d *Daemon) handleReaction(e *slackEntry, reactionName, user string, tsSec float64) {
	who := user
	if who == "" {
		who = "?"
	}
	via := fmt.Sprintf("slack reaction :%s: by %s", reactionName, who)

	d.mu.Lock()
	if e.Resolved {
		d.mu.Unlock()
		return
	}
	if reactionName == AttachLocalMediaEmoji {
		d.mu.Unlock()
		go d.attachPages(e, true)
		return
	}
	if e.AnswerPending || (e.ReactionDraft != nil && e.ReactionDraft.Closing) {
		d.mu.Unlock()
		return
	}
	options := e.Decision.Options
	multiSelect := e.Decision.MultiSelect
	if multiSelect && reactionName == "white_check_mark" {
		d.mu.Unlock()
		return
	}
	idx := slices.Index(NumberEmojis, reactionName)
	if idx < 0 || idx >= len(options) {
		d.mu.Unlock()
		return
	}
	now := d.clock.Now()
	e.HasLastNumber = true
	e.LastNumberAt = now
	e.LastNumberEvTS = tsSec
	if multiSelect {
		e.Selection[idx] = true
		var sorted []int
		for i := range e.Selection {
			sorted = append(sorted, i)
		}
		slices.Sort(sorted)
		var ids, emojiTags []string
		for _, i := range sorted {
			ids = append(ids, options[i].ID)
			emojiTags = append(emojiTags, ":"+NumberEmojis[i]+":")
		}
		after := tsSec
		if e.ReactionDraft != nil && e.ReactionDraft.AfterSec > 0 {
			after = e.ReactionDraft.AfterSec
		}
		text := ""
		if e.ReactionDraft != nil {
			text = e.ReactionDraft.Text
		}
		d.stageReactionLocked(e, ids, text, via, now.Add(ReactionGrace), after, true)
		d.mu.Unlock()
		d.postThreadNote(e, fmt.Sprintf("選択中: %s — 最後の番号操作から%d秒たつと、まとめて送ります。", strings.Join(emojiTags, " "), int(ReactionGrace.Seconds())))
		return
	}

	text := ""
	if e.ReactionDraft != nil {
		text = e.ReactionDraft.Text
	}
	d.stageReactionLocked(e, []string{options[idx].ID}, text, via, now.Add(ReactionGrace), tsSec, true)
	d.mu.Unlock()
}

// HandleSocketPayload processes one Slack Socket Mode event payload.
func (d *Daemon) HandleSocketPayload(payload map[string]any) {
	ev := payload
	if typ, _ := payload["type"].(string); typ == "event_callback" {
		if inner, ok := payload["event"].(map[string]any); ok {
			ev = inner
		}
	}
	evType, _ := ev["type"].(string)
	switch evType {
	case "reaction_removed":
		user, _ := ev["user"].(string)
		if d.botUserID != "" && user == d.botUserID {
			return
		}
		item, _ := ev["item"].(map[string]any)
		itemTS, _ := item["ts"].(string)
		evTS, _ := ev["event_ts"].(string)
		reaction, _ := ev["reaction"].(string)

		d.mu.Lock()
		e := d.pendingEntryByTSLocked(itemTS)
		ok := e != nil && d.eventIsCurrentLocked(e, evTS)
		d.mu.Unlock()
		if ok {
			d.removeNumberReaction(e, reaction, user)
		}

	case "reaction_added":
		user, _ := ev["user"].(string)
		if d.botUserID != "" && user == d.botUserID {
			return
		}
		item, _ := ev["item"].(map[string]any)
		itemType, _ := item["type"].(string)
		itemTS, _ := item["ts"].(string)
		if itemType != "message" || itemTS == "" {
			return
		}
		evTS, _ := ev["event_ts"].(string)
		reaction, _ := ev["reaction"].(string)
		marker := reaction + ":" + user
		evKey := marker + ":" + evTS

		d.mu.Lock()
		e := d.pendingEntryByTSLocked(itemTS)
		if e == nil || !d.eventIsCurrentLocked(e, evTS) || e.SeenEvents[evKey] {
			d.mu.Unlock()
			return
		}
		if e.AnswerAfter == 0 && e.SeenReactions[marker] {
			d.mu.Unlock()
			return
		}
		e.SeenEvents[evKey] = true
		e.SeenReactions[marker] = true
		d.mu.Unlock()

		tsNum, _ := strconv.ParseFloat(evTS, 64)
		d.handleReaction(e, reaction, user, tsNum)
		d.mu.Lock()
		shouldPoll := !e.Resolved && !e.AnswerPending
		d.mu.Unlock()
		if shouldPoll {
			d.pollEntryReplies(e, tsNum, time.Time{}, nil)
		}

	case "message":
		subtype, _ := ev["subtype"].(string)
		if subtype == "message_deleted" {
			channel, _ := ev["channel"].(string)
			ts, _ := ev["deleted_ts"].(string)
			d.mu.Lock()
			if job := d.reactionJobs[postRef{Channel: channel, TS: ts}]; job != nil {
				job.cancel()
			}
			d.mu.Unlock()
			return
		}
		if subtype != "" && subtype != "file_share" {
			return
		}
		botID, _ := ev["bot_id"].(string)
		user, _ := ev["user"].(string)
		if botID != "" || (d.botUserID != "" && user == d.botUserID) {
			return
		}
		threadTS, _ := ev["thread_ts"].(string)
		if threadTS == "" {
			return
		}
		evTS, _ := ev["ts"].(string)
		text, _ := ev["text"].(string)

		d.mu.Lock()
		e := d.pendingEntryByTSLocked(threadTS)
		if e == nil || (evTS != "" && e.Post != nil && evTS == e.Post.TS) || !d.eventIsCurrentLocked(e, evTS) || e.SeenReplies[evTS] {
			d.mu.Unlock()
			return
		}
		if evTS != "" {
			e.SeenReplies[evTS] = true
		}
		d.mu.Unlock()

		tsSec, _ := strconv.ParseFloat(evTS, 64)
		d.handleThreadReply(e, text, user, time.UnixMilli(int64(tsSec*1000)))
	}
}

func (d *Daemon) schedulePoll() {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.stopped {
		return
	}
	interval := d.cfg.PollInterval
	if interval <= 0 {
		interval = DefaultPollInterval
	}
	d.pollTimer = d.clock.AfterFunc(interval, func() {
		d.PollOnce()
		d.schedulePoll()
	})
}

// PollOnce checks Slack history for missed reactions/replies on active posts.
func (d *Daemon) PollOnce() {
	d.mu.Lock()
	var targets []*slackEntry
	for _, e := range d.entries {
		if e.Post == nil || e.Resolved || e.AnswerPending || e.MachineDown {
			continue
		}
		targets = append(targets, e)
	}
	d.mu.Unlock()

	for _, e := range targets {
		d.mu.Lock()
		ready := e.AnswerReady
		d.mu.Unlock()
		if !ready && !d.establishAnswerBaseline(e) {
			continue
		}
		d.mu.Lock()
		draft := e.ReactionDraft
		d.mu.Unlock()

		hist, err := d.readEntryHistory(e)
		if err != nil {
			d.log(fmt.Sprintf("履歴の確認を保留: %v", err))
			continue
		}
		d.mu.Lock()
		changed := e.ReactionDraft != draft || e.Resolved || e.AnswerPending || e.MachineDown || d.stopped
		d.mu.Unlock()
		if changed {
			continue
		}
		d.applyEntryHistory(e, hist, time.Time{})
		d.mu.Lock()
		pending := e.ReactionDraft
		due := pending != nil && !pending.Deadline.After(d.clock.Now())
		d.mu.Unlock()
		if due {
			d.finishReaction(e, pending, hist)
		}
	}
}

func (d *Daemon) pollEntryReactions(e *slackEntry, msg *SlackMessage) {
	d.mu.Lock()
	if !e.AnswerReady || e.Post == nil {
		d.mu.Unlock()
		return
	}
	postTS := e.Post.TS
	d.mu.Unlock()

	if msg == nil {
		var err error
		msg, err = d.slack.Message(d.ctxOrBg(), postTS)
		if err != nil || msg == nil {
			return
		}
	}

	present := make(map[string]bool)
	for _, r := range msg.Reactions {
		for _, u := range r.Users {
			if u != d.botUserID {
				present[r.Name+":"+u] = true
			}
		}
	}
	d.mu.Lock()
	var removed []string
	for m := range e.SeenReactions {
		if !present[m] {
			removed = append(removed, m)
		}
	}
	multiSelect := e.Decision.MultiSelect
	options := e.Decision.Options
	d.mu.Unlock()

	for _, m := range removed {
		name, user, _ := strings.Cut(m, ":")
		d.removeNumberReaction(e, name, user)
	}

	for _, r := range msg.Reactions {
		var firstUser string
		for _, u := range r.Users {
			if u != d.botUserID {
				firstUser = u
				break
			}
		}
		if firstUser == "" {
			continue
		}
		marker := r.Name + ":" + firstUser
		d.mu.Lock()
		seen := e.SeenReactions[marker]
		if seen {
			d.mu.Unlock()
			continue
		}
		if multiSelect && r.Name == "white_check_mark" {
			e.SeenReactions[marker] = true
			d.mu.Unlock()
			continue
		}
		if r.Name == AttachLocalMediaEmoji {
			e.SeenReactions[marker] = true
			d.mu.Unlock()
			d.handleReaction(e, r.Name, firstUser, 0)
			continue
		}
		idx := slices.Index(NumberEmojis, r.Name)
		if idx < 0 || idx >= len(options) {
			d.mu.Unlock()
			continue
		}
		e.SeenReactions[marker] = true
		d.mu.Unlock()

		d.handleReaction(e, r.Name, firstUser, 0)
		if !multiSelect {
			return
		}
	}
}

func (d *Daemon) pollEntryReplies(e *slackEntry, afterSec float64, before time.Time, messages []SlackMessage) {
	d.mu.Lock()
	if !e.AnswerReady || e.Post == nil {
		d.mu.Unlock()
		return
	}
	postTS := e.Post.TS
	d.mu.Unlock()

	if messages == nil {
		var err error
		messages, err = d.slack.Replies(d.ctxOrBg(), postTS)
		if err != nil {
			return
		}
	}

	postNum, _ := strconv.ParseFloat(postTS, 64)
	cutoff := max(postNum, afterSec)

	d.mu.Lock()
	editing := e.ReactionDraft != nil || (e.HasLastNumber && d.clock.Now().Before(e.LastNumberAt.Add(ReactionGrace)))
	type replyMsg struct {
		msg SlackMessage
		ts  float64
	}
	var fresh []replyMsg
	for _, m := range messages {
		if m.TS == "" {
			continue
		}
		tsVal, err := strconv.ParseFloat(m.TS, 64)
		if err != nil || tsVal <= cutoff {
			continue
		}
		if !before.IsZero() && tsVal*1000 > float64(before.UnixMilli()) {
			continue
		}
		if !d.eventIsCurrentLocked(e, m.TS) || e.SeenReplies[m.TS] {
			continue
		}
		if m.User == d.botUserID || m.BotID != "" || m.Subtype == "bot_message" ||
			(m.Subtype != "" && m.Subtype != "file_share") {
			continue
		}
		fresh = append(fresh, replyMsg{msg: m, ts: tsVal})
	}
	d.mu.Unlock()

	slices.SortFunc(fresh, func(a, b replyMsg) int {
		if editing {
			if a.ts < b.ts {
				return -1
			}
			if a.ts > b.ts {
				return 1
			}
			return 0
		}
		if a.ts > b.ts {
			return -1
		}
		if a.ts < b.ts {
			return 1
		}
		return 0
	})

	for _, item := range fresh {
		d.mu.Lock()
		e.SeenReplies[item.msg.TS] = true
		d.mu.Unlock()

		d.handleThreadReply(e, item.msg.Text, item.msg.User, time.UnixMilli(int64(item.ts*1000)))

		d.mu.Lock()
		done := e.AnswerPending || e.Resolved
		d.mu.Unlock()
		if done {
			return
		}
	}
}

func (d *Daemon) ctxOrBgLocked() context.Context {
	if d.runCtx != nil {
		return d.runCtx
	}
	return context.Background()
}

func (d *Daemon) ctxOrBg() context.Context {
	d.mu.Lock()
	ctx := d.ctxOrBgLocked()
	d.mu.Unlock()
	return ctx
}

func questionKey(machineID string, decision api.Decision) string {
	var optParts []string
	for _, opt := range decision.Options {
		desc := ""
		if opt.Description != nil {
			desc = *opt.Description
		}
		optParts = append(optParts, opt.ID+"\x00"+opt.Label+"\x00"+desc)
	}
	paneID := ""
	if decision.Origin != nil {
		paneID = decision.Origin.PaneID
	}
	qLabel := ""
	if decision.QuestionLabel != nil {
		qLabel = *decision.QuestionLabel
	}
	body := ""
	if decision.Body != nil {
		body = *decision.Body
	}
	raw, _ := json.Marshal([]any{
		machineID,
		paneID,
		decision.Kind,
		decision.Title,
		qLabel,
		body,
		strings.Join(optParts, " "),
		decision.AllowText,
		decision.MultiSelect,
	})
	return string(raw)
}

func guardRequestKey(machineID string, decision api.Decision) string {
	if decision.Kind != "command_guard" || decision.Origin == nil {
		return ""
	}
	o := decision.Origin
	if o.PaneID == "" || o.Cwd == "" || o.Command == "" || o.Reason == "" {
		return ""
	}
	for _, s := range []string{o.Command, o.TargetCommand, o.Reason} {
		if strings.Contains(s, "***") {
			return ""
		}
	}
	var opts [][]any
	for _, opt := range decision.Options {
		opts = append(opts, []any{opt.ID, opt.Label, opt.Role, optionDescription(opt), optionPreview(opt), opt.PreviewUnavailable})
	}
	raw, _ := json.Marshal([]any{machineID, o.PaneID, o.Cwd, o.Command, o.TargetCommand, o.Reason, opts})
	return string(raw)
}

var tailscaleURLRe = regexp.MustCompile(`https://login\.tailscale\.com/\S+`)

func matchTailscaleURL(text string) string {
	return tailscaleURLRe.FindString(text)
}

func mapKeys(m map[string]bool) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	slices.Sort(out)
	return out
}

func asInt64(v any) (int64, bool) {
	switch x := v.(type) {
	case int64:
		return x, true
	case float64:
		return int64(x), true
	case int:
		return int64(x), true
	default:
		return 0, false
	}
}
