package android

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/bridge/core"
)

const (
	retryIntervalMS = 15 * time.Second
	maxRetryAttempt = 120
	retryWindow     = 30 * time.Minute
)

var (
	tailscaleAuthRe  = regexp.MustCompile(`https://login\.tailscale\.com/[^\s]+`)
	alreadyResolveRe = regexp.MustCompile(`decision_already_resolved`)
)

// MediaCatalogItem describes one lazily fetched media asset on a decision.
type MediaCatalogItem struct {
	Key    string `json:"key"`
	Kind   string `json:"kind"`
	Mime   string `json:"-"`
	Name   string `json:"name"`
	Source string `json:"-"`
	Size   *int64 `json:"size,omitempty"`
}

// AnswerWork represents one idempotent submission work item across Tailscale SSH retries.
type AnswerWork struct {
	Message   AnswerMessage
	HasImages bool
	SavedText *string
}

// AnswerSubmission tracks idempotency and authoritative resolution status for one sequence ID.
type AnswerSubmission struct {
	Fingerprint string
	MachineID   string
	DecisionID  string

	mu     sync.Mutex
	done   chan struct{}
	result map[string]any
	err    error
	output *answerExecOutput
}

type answerExecOutput struct {
	Code            int
	AlreadyResolved bool
	Failure         string
}

type retryState struct {
	Submission *AnswerSubmission
	Work       *AnswerWork
	URL        string
	Attempts   int
	Deadline   time.Time
}

type decisionEntry struct {
	Key          string
	MachineID    string
	Machine      core.Machine
	Decision     api.Decision
	PublicID     string
	Resolved     bool
	MachineDown  bool
	AnswerPend   bool
	Dismissed    bool
	Reached      string
	Reaching     string
	MediaCatalog []MediaCatalogItem
	MediaErrors  []string
	MediaCancel  context.CancelFunc
	SnoozeTimer  *time.Timer
	RetryTimer   *time.Timer
	Retry        *retryState
	RetryError   string
}

// DecisionRegistry tracks pending decisions across all machines and builds Android notice/snapshot views.
type DecisionRegistry struct {
	IkesuBin   string
	LaterDur   time.Duration
	Rich       *core.RichService
	ClientView *core.ClientViews
	Log        func(string)
	OnSnapshot func()
	HasClients func() bool

	// Overridable test hooks (nil -> default CLI calls).
	RunAnswerFn   func(ctx context.Context, args ...string) core.CommandResult
	GetDecisionFn func(ctx context.Context, machineID, decisionID string) (api.Decision, error)

	mu           sync.Mutex
	entries      map[string]*decisionEntry
	publicIDs    map[string]string // publicID -> key
	resolvedKeys map[string]bool
	machinesDown map[string]string
	submissions  map[string]*AnswerSubmission
	stopped      bool
	cancel       context.CancelFunc
	wg           sync.WaitGroup
}

// NewDecisionRegistry constructs a DecisionRegistry wired to core services.
func NewDecisionRegistry(ikesuBin string, laterDur time.Duration, rich *core.RichService, cv *core.ClientViews, logFn func(string)) *DecisionRegistry {
	if laterDur <= 0 {
		laterDur = core.DefaultLaterDuration
	}
	if logFn == nil {
		logFn = func(msg string) { fmt.Fprintln(os.Stderr, "[android-decisions] "+msg) }
	}
	r := &DecisionRegistry{
		IkesuBin:     ikesuBin,
		LaterDur:     laterDur,
		Rich:         rich,
		ClientView:   cv,
		Log:          logFn,
		HasClients:   func() bool { return false },
		entries:      make(map[string]*decisionEntry),
		publicIDs:    make(map[string]string),
		resolvedKeys: make(map[string]bool),
		machinesDown: make(map[string]string),
		submissions:  make(map[string]*AnswerSubmission),
	}
	return r
}

// Start launches client view subscription, rich cleanup, and decision watch stream.
func (r *DecisionRegistry) Start(ctx context.Context) error {
	cctx, cancel := context.WithCancel(ctx)
	r.mu.Lock()
	r.stopped = false
	r.cancel = cancel
	r.mu.Unlock()

	if r.ClientView != nil {
		r.ClientView.Start(func() { r.notifySnapshot() })
	}
	if r.Rich != nil {
		_ = r.Rich.Start(cctx)
	}
	r.wg.Add(1)
	go func() {
		defer r.wg.Done()
		core.WatchStream(cctx, r.IkesuBin, r.Log, func(ev core.WatchEvent) {
			r.OnWatchEvent(cctx, ev)
		})
	}()
	return nil
}

// Stop stops watching, client views, timers, and settles rich cleanup.
func (r *DecisionRegistry) Stop() {
	r.mu.Lock()
	r.stopped = true
	cancel := r.cancel
	r.cancel = nil
	for _, e := range r.entries {
		if e.MediaCancel != nil {
			e.MediaCancel()
		}
		if e.SnoozeTimer != nil {
			e.SnoozeTimer.Stop()
		}
		if e.RetryTimer != nil {
			e.RetryTimer.Stop()
		}
	}
	r.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if r.ClientView != nil {
		r.ClientView.Stop()
	}
	r.wg.Wait()
	if r.Rich != nil {
		r.Rich.SettleResolutions()
		r.Rich.Stop()
	}
}

func (r *DecisionRegistry) notifySnapshot() {
	if r.OnSnapshot != nil {
		r.OnSnapshot()
	}
}

func (r *DecisionRegistry) execAnswer(ctx context.Context, args ...string) core.CommandResult {
	if r.RunAnswerFn != nil {
		return r.RunAnswerFn(ctx, args...)
	}
	return core.RunIkesu(ctx, r.IkesuBin, args...)
}

func (r *DecisionRegistry) getDecision(ctx context.Context, machineID, decisionID string) (api.Decision, error) {
	if r.GetDecisionFn != nil {
		return r.GetDecisionFn(ctx, machineID, decisionID)
	}
	return core.GetDecision(ctx, r.IkesuBin, machineID, decisionID)
}

// OnWatchEvent processes one event line from decision watch --all-machines.
func (r *DecisionRegistry) OnWatchEvent(ctx context.Context, ev core.WatchEvent) {
	mid := ev.Machine.ID
	if mid == "" {
		mid = "local"
	}
	switch ev.Event {
	case "machine_up":
		r.mu.Lock()
		delete(r.machinesDown, mid)
		var reconcile []*decisionEntry
		for _, e := range r.entries {
			if e.MachineID == mid && e.MachineDown {
				reconcile = append(reconcile, e)
			}
		}
		r.mu.Unlock()
		if r.Rich != nil {
			go func() {
				if err := r.Rich.Cleanup(ctx, mid); err != nil {
					r.Log(fmt.Sprintf("添付の整理に失敗: %v", err))
				}
			}()
		}
		go r.reconcileMachine(ctx, mid, reconcile)
	case "machine_down":
		r.onMachineDown(mid, ev.Reason)
	case "created":
		if ev.Decision != nil && ev.Decision.DecisionID != "" {
			r.onCreated(ctx, mid, ev.Machine, *ev.Decision)
		}
	case "resolved":
		if ev.Decision != nil && ev.Decision.DecisionID != "" {
			r.onResolved(ctx, mid, *ev.Decision)
		}
	}
}

func (r *DecisionRegistry) onMachineDown(mid, reason string) {
	r.mu.Lock()
	prevReason, alreadyDown := r.machinesDown[mid]
	logDown := !alreadyDown || prevReason != reason
	r.machinesDown[mid] = reason
	for _, e := range r.entries {
		if e.MachineID == mid {
			e.MachineDown = true
		}
	}
	r.mu.Unlock()
	if logDown {
		r.Log(fmt.Sprintf("マシン切断: %s (%s)", mid, reason))
	}
	r.notifySnapshot()
}

func (r *DecisionRegistry) reconcileMachine(ctx context.Context, mid string, candidates []*decisionEntry) {
	for _, e := range candidates {
		r.mu.Lock()
		_, down := r.machinesDown[mid]
		stopped := r.stopped
		stillSame := r.entries[e.Key] == e
		r.mu.Unlock()
		if stopped || down || !stillSame {
			return
		}
		dec, err := r.getDecision(ctx, mid, e.Decision.DecisionID)
		if err != nil {
			r.Log(fmt.Sprintf("再接続時の判断待ち照合に失敗（保持します）: %s: %v", e.Decision.DecisionID, err))
			continue
		}
		if dec.DecisionID != e.Decision.DecisionID {
			r.Log(fmt.Sprintf("再接続時の判断待ち照合に失敗（保持します）: %s: unexpected id %s", e.Decision.DecisionID, dec.DecisionID))
			continue
		}
		switch dec.Status {
		case "answered", "cancelled", "expired":
			r.onResolved(ctx, mid, dec)
		case "pending":
			r.onCreated(ctx, mid, e.Machine, dec)
		}
	}
	r.notifySnapshot()
}

func buildMediaCatalog(spec core.DialogSpec, title, body string, options []api.DecisionOption) []MediaCatalogItem {
	found := core.DiscoverRichContent(title, body, options)
	entries := make([]MediaCatalogItem, 0, len(found.Images)+len(found.Videos)+len(found.Pages))
	appendKind := func(sources []string, fallbackKind string) {
		for _, src := range sources {
			key := fmt.Sprintf("m%d", len(entries))
			targetForExt := src
			if !strings.HasPrefix(src, "/") {
				if u, err := url.Parse(src); err == nil {
					targetForExt = u.Path
				}
			}
			detected, ok := MediaKindAndMime(targetForExt)
			kind := fallbackKind
			mime := "image/png"
			if kind == "html" {
				mime = "text/html"
			} else if kind == "video" {
				mime = "video/mp4"
			}
			name := ""
			if ok {
				kind = detected.Kind
				mime = detected.Mime
				name = detected.Name
			}
			fallbackName := fmt.Sprintf("%s.png", key)
			if kind == "html" {
				fallbackName = key + ".html"
			} else if kind == "video" {
				fallbackName = key + ".mp4"
			}
			name = SanitizeMediaName(firstNonEmptyStr(name, src), fallbackName)
			entries = append(entries, MediaCatalogItem{
				Key:    key,
				Kind:   kind,
				Mime:   mime,
				Name:   name,
				Source: src,
			})
		}
	}
	appendKind(found.Images, "image")
	appendKind(found.Videos, "video")
	appendKind(found.Pages, "html")
	_ = spec
	return entries
}

func firstNonEmptyStr(a, b string) string {
	if a != "" {
		return a
	}
	return b
}

func (r *DecisionRegistry) onCreated(ctx context.Context, mid string, machine core.Machine, decision api.Decision) {
	key := core.DecisionKey(mid, decision.DecisionID)
	r.mu.Lock()
	if r.resolvedKeys[key] {
		r.mu.Unlock()
		return
	}
	if existing := r.entries[key]; existing != nil {
		existing.MachineDown = false
		existing.Decision = decision
		r.mu.Unlock()
		r.notifySnapshot()
		return
	}
	if decision.Status != "" && decision.Status != "pending" {
		r.mu.Unlock()
		return
	}
	sum := sha256.Sum256([]byte(key))
	pubID := EncodeB64u(sum[:])
	spec := core.BuildDialogSpec(decision, machine, 0, r.LaterDur, time.Now())
	var bodyStr string
	if decision.Body != nil {
		bodyStr = *decision.Body
	}
	catalog := buildMediaCatalog(spec, decision.Title, bodyStr, decision.Options)

	_, mDown := r.machinesDown[mid]
	mctx, mcancel := context.WithCancel(ctx)
	entry := &decisionEntry{
		Key:          key,
		MachineID:    mid,
		Machine:      machine,
		Decision:     decision,
		PublicID:     pubID,
		MachineDown:  mDown,
		MediaCatalog: catalog,
		MediaCancel:  mcancel,
	}
	r.entries[key] = entry
	r.publicIDs[pubID] = key
	queueLen := len(r.entries)
	r.mu.Unlock()

	if !mDown {
		r.Log(fmt.Sprintf("判断待ちをキューに追加: %s (queue=%d)", decision.DecisionID, queueLen))
	} else {
		r.Log(fmt.Sprintf("%s は切断中: %s の画面更新のみ保持", mid, decision.DecisionID))
	}
	go r.populateLocalMediaSizes(mctx, entry)
	r.notifySnapshot()
	if r.HasClients != nil && !r.HasClients() {
		go r.reach(ctx, entry, api.ReachNoClient)
	}
}

func (r *DecisionRegistry) populateLocalMediaSizes(ctx context.Context, entry *decisionEntry) {
	if entry.MachineID != "local" || len(entry.MediaCatalog) == 0 {
		return
	}
	updated := false
	for i := range entry.MediaCatalog {
		if ctx.Err() != nil {
			return
		}
		src := entry.MediaCatalog[i].Source
		if !strings.HasPrefix(src, "/") {
			continue
		}
		st, err := os.Stat(src)
		if err == nil && st.Mode().IsRegular() {
			sz := st.Size()
			r.mu.Lock()
			if i < len(entry.MediaCatalog) {
				entry.MediaCatalog[i].Size = &sz
				updated = true
			}
			r.mu.Unlock()
		}
	}
	if updated && ctx.Err() == nil {
		r.notifySnapshot()
	}
}

func (r *DecisionRegistry) onResolved(ctx context.Context, mid string, decision api.Decision) {
	key := core.DecisionKey(mid, decision.DecisionID)
	r.mu.Lock()
	if r.resolvedKeys[key] {
		r.mu.Unlock()
		return
	}
	r.resolvedKeys[key] = true
	entry := r.entries[key]
	if entry != nil {
		entry.Resolved = true
		if entry.MediaCancel != nil {
			entry.MediaCancel()
		}
		if entry.SnoozeTimer != nil {
			entry.SnoozeTimer.Stop()
		}
		if entry.RetryTimer != nil {
			entry.RetryTimer.Stop()
		}
		entry.AnswerPend = false
		entry.Retry = nil
		delete(r.publicIDs, entry.PublicID)
		delete(r.entries, key)
	}
	r.mu.Unlock()

	if r.Rich != nil {
		resolvedAt := time.Now().UnixMilli()
		if decision.Answer != nil && decision.Answer.AnsweredUnixMS > 0 {
			resolvedAt = decision.Answer.AnsweredUnixMS
		} else if decision.Status == "expired" && decision.ExpiresUnixMS != nil && *decision.ExpiresUnixMS > 0 {
			resolvedAt = *decision.ExpiresUnixMS
		}
		go func() {
			if err := r.Rich.Resolve(ctx, mid, decision.DecisionID, decision.Status, resolvedAt); err != nil {
				r.Log(fmt.Sprintf("添付の整理に失敗: %v", err))
			}
		}()
	}
	r.Log(fmt.Sprintf("決定済み: %s (%s)", decision.DecisionID, decision.Status))
	r.notifySnapshot()
}

func (r *DecisionRegistry) reach(ctx context.Context, entry *decisionEntry, state string) {
	r.mu.Lock()
	if entry.Reached == api.ReachShown || entry.Reached == state || entry.Reaching == state {
		r.mu.Unlock()
		return
	}
	entry.Reaching = state
	did := entry.Decision.DecisionID
	mid := entry.MachineID
	r.mu.Unlock()

	args := []string{"decision", "reach", did, "--channel", "android", "--state", state}
	if mid != "" && mid != "local" {
		args = append(args, "--machine", mid)
	}
	res := r.execAnswer(ctx, args...)

	r.mu.Lock()
	entry.Reaching = ""
	if res.Code == 0 {
		if state == api.ReachShown || entry.Reached == "" {
			entry.Reached = state
		}
	}
	r.mu.Unlock()
	if res.Code != 0 {
		msg := strings.TrimSpace(res.Stderr + "\n" + res.Stdout)
		if len(msg) > 200 {
			msg = msg[:200]
		}
		r.Log(fmt.Sprintf("届いた記録(%s)に失敗: %s", state, msg))
	}
}

// Shown records that the Android app posted notifications for the given public decision IDs.
func (r *DecisionRegistry) Shown(ctx context.Context, ids []string) {
	seen := make(map[string]bool)
	for _, id := range ids {
		if seen[id] {
			continue
		}
		seen[id] = true
		entry := r.find(id)
		if entry != nil {
			r.reach(ctx, entry, api.ReachShown)
		}
	}
}

func (r *DecisionRegistry) find(publicID string) *decisionEntry {
	r.mu.Lock()
	defer r.mu.Unlock()
	key, ok := r.publicIDs[publicID]
	if !ok {
		return nil
	}
	return r.entries[key]
}

// CreatedOf returns created_unix_ms for a decision's public ID.
func (r *DecisionRegistry) CreatedOf(publicID string) int64 {
	e := r.find(publicID)
	if e == nil {
		return 0
	}
	return e.Decision.CreatedUnixMS
}

// Snapshot builds the list of decision snapshot objects sent to Android.
func (r *DecisionRegistry) Snapshot(ctx context.Context) []map[string]any {
	var views []api.ClientView
	if r.ClientView != nil {
		if v, err := r.ClientView.List(ctx); err == nil {
			views = v
		}
	}

	r.mu.Lock()
	entries := make([]*decisionEntry, 0, len(r.entries))
	for _, e := range r.entries {
		entries = append(entries, e)
	}
	r.mu.Unlock()

	now := time.Now()
	out := make([]map[string]any, 0, len(entries))
	queueRem := max(0, len(entries)-1)
	for _, e := range entries {
		if e.PublicID == "" {
			continue
		}
		spec := core.BuildDialogSpec(e.Decision, e.Machine, queueRem, r.LaterDur, now)
		specBytes, err := json.Marshal(spec)
		if err != nil {
			continue
		}
		var item map[string]any
		if err := json.Unmarshal(specBytes, &item); err != nil {
			continue
		}
		var rawBody, qLabel string
		if e.Decision.Body != nil {
			rawBody = *e.Decision.Body
		}
		if e.Decision.QuestionLabel != nil {
			qLabel = *e.Decision.QuestionLabel
		}
		r.mu.Lock()
		dismissed := e.Dismissed
		machineDown := e.MachineDown
		var reauthURL string
		if e.Retry != nil {
			reauthURL = e.Retry.URL
		}
		retryErr := e.RetryError
		catalog := make([]MediaCatalogItem, len(e.MediaCatalog))
		copy(catalog, e.MediaCatalog)
		mediaErrs := append([]string(nil), e.MediaErrors...)
		r.mu.Unlock()

		notify := !dismissed && !core.DisplayedByFocusedClient(e.Decision, e.MachineID, r.ClientView, views)

		item["raw_title"] = e.Decision.Title
		item["raw_body"] = rawBody
		item["question_label"] = qLabel
		item["id"] = e.PublicID
		item["machine_down"] = machineDown
		item["reauth_url"] = reauthURL
		item["retry_error"] = retryErr
		item["notify"] = notify
		item["images"] = []any{}
		item["cards"] = []any{}
		item["videos"] = []any{}
		item["media_items"] = catalog
		item["media_errors"] = mediaErrs
		out = append(out, item)
	}
	return out
}

// FetchDecisionMedia retrieves a decision's media item (image, video, HTML, HTTP URL, local/SSH) on demand.
func (r *DecisionRegistry) FetchDecisionMedia(ctx context.Context, publicID, mediaKey string) (*MediaPayload, error) {
	entry := r.find(publicID)
	if entry == nil {
		return nil, errors.New("判断待ちが見つかりません")
	}
	r.mu.Lock()
	var found *MediaCatalogItem
	for i := range entry.MediaCatalog {
		if entry.MediaCatalog[i].Key == mediaKey {
			c := entry.MediaCatalog[i]
			found = &c
			break
		}
	}
	machineID := entry.MachineID
	r.mu.Unlock()
	if found == nil {
		return nil, errors.New("指定されたメディアが見つかりません")
	}

	maxBytes := MediaLimitForKind(found.Kind)
	if strings.HasPrefix(found.Source, "http://") || strings.HasPrefix(found.Source, "https://") {
		resp, err := core.FetchPublic(ctx, found.Source, maxBytes)
		if err != nil {
			return nil, err
		}
		ct := strings.ToLower(strings.TrimSpace(strings.Split(resp.ContentType, ";")[0]))
		if strings.Contains(ct, "html") {
			ext := filepath.Ext(found.Name)
			base := strings.TrimSuffix(found.Name, ext)
			return &MediaPayload{
				Name:   base + ".html",
				Kind:   "html",
				Mime:   "text/html",
				Size:   int64(len(resp.Data)),
				Buffer: resp.Data,
			}, nil
		}
		mime := ct
		if mime == "" {
			mime = found.Mime
		}
		return &MediaPayload{
			Name:   found.Name,
			Kind:   found.Kind,
			Mime:   mime,
			Size:   int64(len(resp.Data)),
			Buffer: resp.Data,
		}, nil
	}
	if machineID == "local" {
		home, _ := os.UserHomeDir()
		return OpenLocalMedia(found.Source, home)
	}
	if r.Rich == nil {
		return nil, errors.New("リモートメディアを取得できません")
	}
	if found.Kind == "video" {
		cachedFile, err := r.Rich.CacheVideo(ctx, machineID, found.Source, maxBytes)
		if err != nil {
			return nil, err
		}
		st, err := os.Stat(cachedFile)
		if err != nil {
			_ = os.Remove(cachedFile)
			return nil, err
		}
		if st.Size() > maxBytes {
			_ = os.Remove(cachedFile)
			return nil, errors.New("動画サイズが上限を超えています")
		}
		home, _ := os.UserHomeDir()
		opened, err := OpenLocalMedia(cachedFile, home)
		if err != nil {
			_ = os.Remove(cachedFile)
			return nil, err
		}
		opened.Name = found.Name
		opened.Mime = found.Mime
		opened.Cleanup = func() { _ = os.Remove(cachedFile) }
		return opened, nil
	}
	data, err := r.Rich.ReadImage(ctx, machineID, found.Source, maxBytes)
	if err != nil {
		return nil, err
	}
	return &MediaPayload{
		Name:   found.Name,
		Kind:   found.Kind,
		Mime:   found.Mime,
		Size:   int64(len(data)),
		Buffer: data,
	}, nil
}

// Later snoozes a pending decision locally for LaterDur.
func (r *DecisionRegistry) Later(publicID string) error {
	entry := r.find(publicID)
	if entry == nil {
		return errors.New("判断待ちが見つかりません")
	}
	r.mu.Lock()
	entry.Dismissed = true
	if entry.SnoozeTimer != nil {
		entry.SnoozeTimer.Stop()
	}
	entry.SnoozeTimer = time.AfterFunc(r.LaterDur, func() {
		r.mu.Lock()
		if !r.stopped && !entry.Resolved && r.entries[entry.Key] == entry {
			entry.Dismissed = false
		}
		r.mu.Unlock()
		r.notifySnapshot()
	})
	r.mu.Unlock()
	r.notifySnapshot()
	return nil
}

// Answer submits (idempotently by sequence ID) a decision answer from Android.
func (r *DecisionRegistry) Answer(ctx context.Context, msg AnswerMessage) (map[string]any, error) {
	msgBytes, _ := json.Marshal(msg)
	sum := sha256.Sum256(msgBytes)
	fp := hex.EncodeToString(sum[:])

	r.mu.Lock()
	if prev := r.submissions[msg.Sequence]; prev != nil {
		if prev.Fingerprint != fp {
			r.mu.Unlock()
			return nil, errors.New("送信番号が別の回答に使われています")
		}
		r.mu.Unlock()
		<-prev.done
		prev.mu.Lock()
		defer prev.mu.Unlock()
		if prev.err != nil {
			return nil, prev.err
		}
		if prev.result["status"] == "unknown" && prev.output != nil {
			res := r.checkSubmission(ctx, prev)
			prev.result = res
		}
		return prev.result, nil
	}

	key, ok := r.publicIDs[msg.ID]
	entry := r.entries[key]
	if !ok || entry == nil {
		r.mu.Unlock()
		return nil, errors.New("判断待ちが見つかりません")
	}
	if entry.MachineDown {
		r.mu.Unlock()
		return nil, errors.New("出どころのマシンに接続できません")
	}
	if entry.Retry != nil {
		r.mu.Unlock()
		return nil, errors.New("SSH の再承認待ちです")
	}
	entry.RetryError = ""
	if entry.AnswerPend {
		r.mu.Unlock()
		return nil, errors.New("回答を送信中です")
	}

	allowed := make(map[string]bool)
	for _, o := range entry.Decision.Options {
		allowed[o.ID] = true
	}
	seenOpts := make(map[string]bool)
	for _, opt := range msg.Options {
		if seenOpts[opt] || !allowed[opt] {
			r.mu.Unlock()
			return nil, errors.New("選択肢が不正です")
		}
		seenOpts[opt] = true
	}
	if !entry.Decision.MultiSelect && len(msg.Options) > 1 {
		r.mu.Unlock()
		return nil, errors.New("複数選択できません")
	}
	if !entry.Decision.AllowText && (msg.Text != "" || len(msg.Images) > 0) {
		r.mu.Unlock()
		return nil, errors.New("文と画像を添付できません")
	}
	if len(msg.Options) == 0 && msg.Text == "" && len(msg.Images) == 0 {
		r.mu.Unlock()
		return nil, errors.New("回答が空です")
	}

	entry.AnswerPend = true
	sub := &AnswerSubmission{
		Fingerprint: fp,
		MachineID:   entry.MachineID,
		DecisionID:  entry.Decision.DecisionID,
		done:        make(chan struct{}),
	}
	work := &AnswerWork{
		Message:   msg,
		HasImages: len(msg.Images) > 0,
	}
	r.submissions[msg.Sequence] = sub
	r.mu.Unlock()

	res, err := r.submit(ctx, entry, work, sub)
	sub.mu.Lock()
	sub.result = res
	sub.err = err
	sub.mu.Unlock()
	close(sub.done)

	r.mu.Lock()
	entry.AnswerPend = false
	r.mu.Unlock()
	r.notifySnapshot()
	return res, err
}

func (r *DecisionRegistry) submit(ctx context.Context, entry *decisionEntry, work *AnswerWork, sub *AnswerSubmission) (map[string]any, error) {
	res, err := r.submitSteps(ctx, entry, work, sub)
	if err == nil {
		return res, nil
	}
	m := tailscaleAuthRe.FindString(err.Error())
	if m == "" {
		return nil, err
	}
	r.mu.Lock()
	firstRetry := entry.Retry == nil
	if entry.Retry == nil {
		entry.Retry = &retryState{
			Submission: sub,
			Work:       work,
			URL:        m,
			Deadline:   time.Now().Add(retryWindow),
		}
	}
	entry.Retry.URL = m
	r.mu.Unlock()
	if firstRetry {
		r.scheduleSSHRetry(ctx, entry)
	}
	r.notifySnapshot()
	return map[string]any{
		"status":  "reauth",
		"message": "SSH の再承認が必要です",
		"url":     m,
	}, nil
}

func (r *DecisionRegistry) submitSteps(ctx context.Context, entry *decisionEntry, work *AnswerWork, sub *AnswerSubmission) (map[string]any, error) {
	msg := work.Message
	id := entry.Decision.DecisionID
	args := []string{"decision", "answer", id}
	args = append(args, msg.Options...)
	args = append(args, "--machine", entry.MachineID, "--responder", "android")

	var text string
	if work.SavedText != nil {
		text = *work.SavedText
	} else {
		text = msg.Text
	}

	if work.HasImages && work.SavedText == nil {
		if r.Rich == nil {
			return nil, errors.New("画像の保存先を利用できません")
		}
		draft, err := r.Rich.Store.DraftDirectory(entry.MachineID, id)
		if err != nil {
			return nil, err
		}
		var draftFiles []string
		cleanupDraft := func() {
			for _, f := range draftFiles {
				_ = os.Remove(f)
			}
		}
		defer cleanupDraft()

		for _, enc := range msg.Images {
			raw, err := base64.StdEncoding.DecodeString(enc)
			if err != nil {
				return nil, errors.New("画像形式を確認できません")
			}
			if int64(len(raw)) > core.RichAttachmentBytes {
				return nil, errors.New("添付は1枚20MBまでです")
			}
			ext, err := core.ValidateImageBytes(raw)
			if err != nil {
				return nil, errors.New("画像形式を確認できません")
			}
			var rb [16]byte
			_, _ = rand.Read(rb[:])
			tmpFile := filepath.Join(draft, hex.EncodeToString(rb[:])+ext)
			if err := os.WriteFile(tmpFile, raw, 0600); err != nil {
				return nil, err
			}
			draftFiles = append(draftFiles, tmpFile)
		}
		saved, err := r.Rich.Save(ctx, entry.MachineID, id, draftFiles)
		if err != nil {
			return nil, err
		}
		parts := make([]string, 0, len(saved)+1)
		if text != "" {
			parts = append(parts, text)
		}
		for _, p := range saved {
			parts = append(parts, "添付画像: "+p)
		}
		joined := strings.Join(parts, "\n")
		text = joined
		work.SavedText = &joined
		work.Message.Images = nil
	}

	if text != "" {
		args = append(args, "--text", text)
	}

	before, err := r.getDecision(ctx, entry.MachineID, id)
	if err != nil {
		return nil, err
	}
	if before.Status != "pending" {
		if work.HasImages && slices.Contains([]string{"answered", "cancelled", "expired"}, before.Status) && r.Rich != nil {
			_ = r.Rich.Resolve(ctx, entry.MachineID, id, before.Status, time.Now().UnixMilli())
		}
		r.onResolved(ctx, entry.MachineID, before)
		if before.Status == "answered" {
			return map[string]any{"status": "answered_elsewhere"}, nil
		}
		return map[string]any{"status": before.Status, "message": "判断待ちは既に終了しています"}, nil
	}

	res := r.execAnswer(ctx, args...)
	detail := res.Stderr + "\n" + res.Stdout
	if res.Code != 0 {
		if m := tailscaleAuthRe.FindString(detail); m != "" {
			return nil, errors.New(m)
		}
	}
	failure := ""
	if res.Code != 0 {
		failure = strings.TrimSpace(res.Stderr)
		if failure == "" {
			failure = strings.TrimSpace(res.Stdout)
		}
		if failure == "" {
			failure = "回答を保存できませんでした"
		}
	}
	sub.output = &answerExecOutput{
		Code:            res.Code,
		AlreadyResolved: alreadyResolveRe.MatchString(detail),
		Failure:         failure,
	}
	return r.checkSubmission(ctx, sub), nil
}

func (r *DecisionRegistry) checkSubmission(ctx context.Context, sub *AnswerSubmission) map[string]any {
	res := r.checkOutcome(ctx, sub.MachineID, sub.DecisionID, sub.output)
	if res["status"] != "unknown" {
		sub.output = nil
	}
	return res
}

func (r *DecisionRegistry) checkOutcome(ctx context.Context, machineID, decisionID string, out *answerExecOutput) map[string]any {
	saved, err := r.getDecision(ctx, machineID, decisionID)
	if err != nil {
		return map[string]any{"status": "unknown", "message": fmt.Sprintf("保存結果を確認できません: %v", err)}
	}
	if saved.Status == "answered" {
		r.onResolved(ctx, machineID, saved)
		if out != nil && out.Code == 0 {
			return map[string]any{"status": "answered"}
		}
		if saved.Answer == nil || saved.Answer.Responder != "android" || (out != nil && out.AlreadyResolved) {
			return map[string]any{"status": "answered_elsewhere"}
		}
		return map[string]any{"status": "unknown", "message": "保存済みの回答は確認できましたが、今回の送信かを特定できません"}
	}
	if saved.Status == "cancelled" || saved.Status == "expired" {
		r.onResolved(ctx, machineID, saved)
		return map[string]any{"status": saved.Status}
	}
	failMsg := "回答を保存できませんでした"
	if out != nil && out.Failure != "" {
		failMsg = out.Failure
	}
	return map[string]any{"status": "failed", "message": failMsg}
}

func (r *DecisionRegistry) scheduleSSHRetry(ctx context.Context, entry *decisionEntry) {
	r.mu.Lock()
	retry := entry.Retry
	if retry == nil || r.stopped || entry.Resolved {
		r.mu.Unlock()
		return
	}
	if retry.Attempts >= maxRetryAttempt || time.Now().After(retry.Deadline) {
		entry.Retry = nil
		entry.RetryError = "SSH の再承認が時間内に完了しませんでした。もう一度回答できます。"
		r.mu.Unlock()
		r.notifySnapshot()
		return
	}
	entry.RetryTimer = time.AfterFunc(retryIntervalMS, func() {
		r.mu.Lock()
		entry.RetryTimer = nil
		if r.stopped || entry.Resolved || r.entries[entry.Key] != entry || entry.Retry == nil {
			r.mu.Unlock()
			return
		}
		entry.Retry.Attempts++
		down := entry.MachineDown
		sub := entry.Retry.Submission
		work := entry.Retry.Work
		r.mu.Unlock()

		if !down {
			res, err := r.submit(ctx, entry, work, sub)
			sub.mu.Lock()
			sub.result = res
			sub.err = err
			sub.mu.Unlock()
			if err != nil {
				r.mu.Lock()
				entry.Retry = nil
				entry.RetryError = fmt.Sprintf("回答を送信できませんでした: %v", err)
				r.mu.Unlock()
				r.notifySnapshot()
				return
			}
			if res["status"] != "reauth" {
				r.mu.Lock()
				entry.Retry = nil
				if res["status"] == "failed" || res["status"] == "unknown" {
					if m, ok := res["message"].(string); ok {
						entry.RetryError = m
					}
				}
				r.mu.Unlock()
				r.notifySnapshot()
				return
			}
		}
		r.scheduleSSHRetry(ctx, entry)
	})
	r.mu.Unlock()
}
