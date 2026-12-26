package macdialog

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math"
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

var uncertainAnswerErrors = map[string]bool{
	"decision_already_resolved":  true,
	"decision_stale":             true,
	"screen_prompt_input_failed": true,
	"server_not_running":         true,
	"server_stopping":            true,
}

var tailscaleLoginRe = regexp.MustCompile(`https://login\.tailscale\.com/`)

// DaemonState is written to daemon-state.json for `ikesu mac-dialog status`.
type DaemonState struct {
	PID         int    `json:"pid"`
	Owner       string `json:"owner"`
	Root        string `json:"root"`
	Version     string `json:"version"`
	Windows     int    `json:"windows"`
	Pending     int    `json:"pending"`
	Snoozed     int    `json:"snoozed"`
	InFlight    int    `json:"in_flight"`
	Retries     int    `json:"retries"`
	Switches    int    `json:"switches"`
	AllMachines bool   `json:"all_machines"`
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

// WatchFunc starts consuming decision watch events until ctx is cancelled.
type WatchFunc func(ctx context.Context, onEvent func(core.WatchEvent))

// AnswerFunc executes `ikesu decision answer ...` and returns stdout/stderr/exit code.
type AnswerFunc func(ctx context.Context, args []string) core.CommandResult

// GetDecisionFunc looks up a saved decision during reconnect or retry verification.
type GetDecisionFunc func(ctx context.Context, machineID, decisionID string) (api.Decision, error)

// SpawnDialogFunc opens a native/helper dialog for specPath and returns its handle.
type SpawnDialogFunc func(specPath string, spec core.DialogSpec) (DialogHandle, error)

type answerDraft struct {
	OptionIDs   []string
	Text        string
	Attachments []core.DialogAttachment
}

type answerRetry struct {
	Draft       answerDraft
	Attempts    int
	Deadline    time.Time
	NeedsLookup bool
}

type dialogEntry struct {
	Key         string
	MachineID   string
	Machine     core.Machine
	Decision    api.Decision
	Queued      bool
	Showing     bool
	Dismissed   bool
	Resolved    bool
	MachineDown bool
	WaitingView bool

	AnswerPending    bool
	AnswerCancel     context.CancelFunc
	AnswerRetryTimer *time.Timer
	Retry            *answerRetry

	ResolvedStatus string
	ResolvedAt     int64

	Draft       *answerDraft
	SnoozeTimer *time.Timer
}

type childWindow struct {
	Entry          *dialogEntry
	SpecPath       string
	Handle         DialogHandle
	Shown          bool
	Handled        bool
	InBackground   bool
	ClosedByDaemon bool
	RichCancel     context.CancelFunc
}

// DaemonOptions configures a MacDialogDaemon.
type DaemonOptions struct {
	Config        Config
	ClientViews   ClientViewSource
	Rich          *core.RichService
	Watch         WatchFunc
	RunAnswer     AnswerFunc
	GetDecision   GetDecisionFunc
	SpawnDialog   SpawnDialogFunc
	SpecFilePath  func(key string) string
	OnFatal       func(error)
	OnStateChange func(DaemonState)
	Log           func(string)
	// ReplaceUnregistered asks for a bridge the server starts in place of
	// this one (see reregister.go); true when the request was made.
	ReplaceUnregistered func(reason string) bool
}

// Daemon orchestrates macOS approval windows for local and remote ikesu decisions.
type Daemon struct {
	cfg           Config
	clientViews   ClientViewSource
	rich          *core.RichService
	watch         WatchFunc
	runAnswer     AnswerFunc
	getDecision   GetDecisionFunc
	spawnDialog   SpawnDialogFunc
	specFilePath  func(key string) string
	onFatal       func(error)
	onStateChange func(DaemonState)
	log           func(string)

	replaceUnregistered func(reason string) bool

	mu                 sync.Mutex
	entries            map[string]*dialogEntry
	queue              []string
	children           map[string]*childWindow
	resolvedKeys       map[string]bool
	machinesDown       map[string]bool
	machineDownReasons map[string]string
	machineEpochs      map[string]int
	pumpTimer          *time.Timer
	stopped            bool
	runCtx             context.Context
	runCancel          context.CancelFunc
	wg                 sync.WaitGroup
	visibilityMu       sync.Mutex
}

// NewDaemon constructs a MacDialogDaemon.
func NewDaemon(opts DaemonOptions) *Daemon {
	if opts.Log == nil {
		opts.Log = func(string) {}
	}
	specDir := filepath.Join(opts.Config.StateDir, "dialogs")
	specFilePath := opts.SpecFilePath
	if specFilePath == nil {
		specFilePath = func(key string) string {
			sum := sha256.Sum256([]byte(key))
			return filepath.Join(specDir, hex.EncodeToString(sum[:])+".json")
		}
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
	return &Daemon{
		cfg:           opts.Config,
		clientViews:   opts.ClientViews,
		rich:          opts.Rich,
		watch:         opts.Watch,
		runAnswer:     opts.RunAnswer,
		getDecision:   opts.GetDecision,
		spawnDialog:   opts.SpawnDialog,
		specFilePath:  specFilePath,
		onFatal:       opts.OnFatal,
		onStateChange: opts.OnStateChange,
		log:           opts.Log,

		replaceUnregistered: opts.ReplaceUnregistered,
		entries:             make(map[string]*dialogEntry),
		children:            make(map[string]*childWindow),
		resolvedKeys:        make(map[string]bool),
		machinesDown:        make(map[string]bool),
		machineDownReasons:  make(map[string]string),
		machineEpochs:       make(map[string]int),
	}
}

// Start starts rich cleanup, client view tracking, and decision watching.
func (d *Daemon) Start(ctx context.Context) error {
	d.mu.Lock()
	d.runCtx, d.runCancel = context.WithCancel(ctx)
	runCtx := d.runCtx
	d.mu.Unlock()

	if d.clientViews != nil {
		d.clientViews.Start(func() { d.refreshBackgroundWindows() })
	}
	if d.rich != nil {
		if err := d.rich.Cleanup(runCtx, "local"); err != nil {
			d.log(fmt.Sprintf("初期添付整理に失敗: %v", err))
		}
	}
	d.notify()

	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		d.watch(runCtx, func(ev core.WatchEvent) {
			d.HandleWatchEvent(ev)
		})
	}()
	return nil
}

// Stop stops timers, closes active dialogs, and waits for background work to settle.
func (d *Daemon) Stop() {
	d.mu.Lock()
	if d.stopped {
		d.mu.Unlock()
		return
	}
	d.stopped = true
	if d.pumpTimer != nil {
		d.pumpTimer.Stop()
		d.pumpTimer = nil
	}
	if d.runCancel != nil {
		d.runCancel()
	}
	for _, entry := range d.entries {
		if entry.SnoozeTimer != nil {
			entry.SnoozeTimer.Stop()
			entry.SnoozeTimer = nil
		}
		if entry.AnswerRetryTimer != nil {
			entry.AnswerRetryTimer.Stop()
			entry.AnswerRetryTimer = nil
		}
		if entry.AnswerCancel != nil {
			entry.AnswerCancel()
		}
	}
	d.closeDialogLocked(nil)
	d.mu.Unlock()

	// The last line tells what a bridge that does not stop is waiting for.
	core.LogStop(d.log, core.StopViews)
	if d.clientViews != nil {
		d.clientViews.Stop()
	}
	core.LogStop(d.log, core.StopWatch)
	d.wg.Wait()
	if d.rich != nil {
		core.LogStop(d.log, core.StopRich)
		d.rich.SettleResolutions()
		d.rich.Stop()
	}
}

// Snapshot returns the current daemon status counters.
func (d *Daemon) Snapshot() DaemonState {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.snapshotLocked()
}

func (d *Daemon) snapshotLocked() DaemonState {
	snoozed, inFlight, retries := 0, 0, 0
	for _, e := range d.entries {
		if e.Dismissed {
			snoozed++
		}
		if e.AnswerPending {
			inFlight++
		}
		if e.Retry != nil {
			retries++
		}
	}
	return DaemonState{
		PID:         os.Getpid(),
		Owner:       d.cfg.Owner,
		Root:        d.cfg.Root,
		Version:     d.cfg.Version,
		Windows:     len(d.children),
		Pending:     len(d.entries),
		Snoozed:     snoozed,
		InFlight:    inFlight,
		Retries:     retries,
		Switches:    0,
		AllMachines: true,
	}
}

func (d *Daemon) notify() {
	if d.onStateChange == nil {
		return
	}
	st := d.Snapshot()
	d.onStateChange(st)
}

func (d *Daemon) schedulePumpLocked() {
	if d.stopped {
		return
	}
	if d.pumpTimer != nil {
		d.pumpTimer.Stop()
	}
	delay := d.cfg.PresentDelay
	d.pumpTimer = time.AfterFunc(delay, func() {
		d.mu.Lock()
		d.pumpTimer = nil
		d.mu.Unlock()
		d.pump()
	})
}

func (d *Daemon) isActiveLocked(entry *dialogEntry) bool {
	return !d.stopped && !entry.Resolved && !entry.MachineDown &&
		!d.machinesDown[entry.MachineID] && d.entries[entry.Key] == entry
}

// HandleWatchEvent processes one decoded decision watch event.
func (d *Daemon) HandleWatchEvent(ev core.WatchEvent) {
	mid := ev.Machine.ID
	if mid == "" {
		mid = "local"
	}
	did := ""
	if ev.Decision != nil {
		did = ev.Decision.DecisionID
	}

	switch ev.Event {
	case "machine_up":
		d.mu.Lock()
		if d.stopped {
			d.mu.Unlock()
			return
		}
		delete(d.machinesDown, mid)
		delete(d.machineDownReasons, mid)
		d.machineEpochs[mid]++
		epoch := d.machineEpochs[mid]
		runCtx := d.runCtx
		d.mu.Unlock()

		if d.rich != nil {
			d.wg.Add(1)
			go func() {
				defer d.wg.Done()
				if err := d.rich.Cleanup(runCtx, mid); err != nil {
					d.log(fmt.Sprintf("添付の整理に失敗: %v", err))
				}
			}()
		}
		d.wg.Add(1)
		go func() {
			defer d.wg.Done()
			d.reconcileMachine(mid, epoch)
		}()

	case "machine_down":
		d.onMachineDown(mid, ev.Reason)

	case "created":
		if did != "" && ev.Decision != nil {
			d.onCreated(mid, ev.Machine, *ev.Decision)
		}

	case "resolved":
		if did != "" && ev.Decision != nil {
			d.onResolved(mid, *ev.Decision)
		}
	}
}

func (d *Daemon) reconcileMachine(mid string, epoch int) {
	d.mu.Lock()
	var targets []*dialogEntry
	for _, entry := range d.entries {
		if entry.MachineID == mid && entry.MachineDown {
			targets = append(targets, entry)
		}
	}
	runCtx := d.runCtx
	d.mu.Unlock()

	for _, entry := range targets {
		d.mu.Lock()
		if d.stopped || d.machinesDown[mid] || d.machineEpochs[mid] != epoch {
			d.mu.Unlock()
			return
		}
		did := entry.Decision.DecisionID
		d.mu.Unlock()

		dec, err := d.getDecision(runCtx, mid, did)
		if err != nil {
			d.log(fmt.Sprintf("再接続時の判断待ち照合に失敗（保持します）: %s: %v", did, err))
			continue
		}

		d.mu.Lock()
		if d.stopped || d.machinesDown[mid] || d.machineEpochs[mid] != epoch {
			d.mu.Unlock()
			return
		}
		if d.entries[entry.Key] != entry {
			d.mu.Unlock()
			continue
		}
		if dec.DecisionID != did {
			d.mu.Unlock()
			d.log(fmt.Sprintf("再接続時の判断待ち照合に失敗（保持します）: %s: decision lookup returned a different ID", did))
			continue
		}
		machine := entry.Machine
		d.mu.Unlock()

		switch dec.Status {
		case "answered", "cancelled", "expired":
			d.onResolved(mid, dec)
		case "pending":
			d.onCreated(mid, machine, dec)
		default:
			d.log(fmt.Sprintf("再接続時の判断待ち照合に失敗（保持します）: %s: unknown status %s", did, dec.Status))
		}
	}
	d.notify()
}

func (d *Daemon) onCreated(mid string, machine core.Machine, decision api.Decision) {
	key := core.DecisionKey(mid, decision.DecisionID)
	d.mu.Lock()
	if d.stopped || d.resolvedKeys[key] {
		d.mu.Unlock()
		return
	}
	if existing := d.entries[key]; existing != nil {
		existing.MachineDown = false
		existing.Decision = decision
		existing.Machine = machine
		changed := false
		if !existing.Showing && !existing.Queued && !existing.Dismissed && !existing.Resolved && !existing.AnswerPending && existing.Retry == nil {
			existing.Queued = true
			d.queue = append(d.queue, key)
			d.schedulePumpLocked()
			changed = true
		}
		d.mu.Unlock()
		if changed {
			d.notify()
		}
		return
	}
	if decision.Status != "" && decision.Status != "pending" {
		d.mu.Unlock()
		return
	}

	entry := &dialogEntry{
		Key:       key,
		MachineID: mid,
		Machine:   machine,
		Decision:  decision,
	}
	d.entries[key] = entry
	if d.machinesDown[mid] {
		entry.MachineDown = true
		d.mu.Unlock()
		d.log(fmt.Sprintf("%s は切断中: %s のダイアログは出しません", mid, decision.DecisionID))
		return
	}
	entry.Queued = true
	d.queue = append(d.queue, key)
	qlen := len(d.queue)
	d.schedulePumpLocked()
	d.mu.Unlock()

	d.log(fmt.Sprintf("判断待ちをキューに追加: %s (queue=%d)", decision.DecisionID, qlen))
	d.notify()
}

func (d *Daemon) onResolved(mid string, decision api.Decision) {
	key := core.DecisionKey(mid, decision.DecisionID)
	d.mu.Lock()
	if d.resolvedKeys[key] {
		d.mu.Unlock()
		return
	}
	d.resolvedKeys[key] = true
	var resolvedAt int64
	if decision.Answer != nil && decision.Answer.AnsweredUnixMS > 0 {
		resolvedAt = decision.Answer.AnsweredUnixMS
	} else if decision.Status == "expired" && decision.ExpiresUnixMS != nil && *decision.ExpiresUnixMS > 0 {
		resolvedAt = *decision.ExpiresUnixMS
	} else {
		resolvedAt = time.Now().UnixMilli()
	}
	entry := d.entries[key]
	if entry != nil {
		entry.Resolved = true
		entry.ResolvedStatus = decision.Status
		entry.ResolvedAt = resolvedAt
		if entry.AnswerCancel != nil {
			entry.AnswerCancel()
		}
		entry.Queued = false
		if entry.SnoozeTimer != nil {
			entry.SnoozeTimer.Stop()
			entry.SnoozeTimer = nil
		}
		if entry.AnswerRetryTimer != nil {
			entry.AnswerRetryTimer.Stop()
			entry.AnswerRetryTimer = nil
		}
		entry.AnswerPending = false
		entry.Retry = nil
		d.queue = removeFromQueue(d.queue, key)
		if entry.Showing {
			d.closeDialogLocked(entry)
		}
		delete(d.entries, key)
	}
	runCtx := d.runCtx
	d.mu.Unlock()

	if d.rich != nil {
		d.wg.Add(1)
		go func() {
			defer d.wg.Done()
			if err := d.rich.Resolve(runCtx, mid, decision.DecisionID, decision.Status, resolvedAt); err != nil {
				d.log(fmt.Sprintf("添付の整理に失敗: %v", err))
			}
		}()
	}

	d.log(fmt.Sprintf("決定済み: %s (%s)", decision.DecisionID, decision.Status))
	d.notify()
}

func (d *Daemon) onMachineDown(mid, reason string) {
	d.mu.Lock()
	logDown := !d.machinesDown[mid] || d.machineDownReasons[mid] != reason
	d.machinesDown[mid] = true
	d.machineDownReasons[mid] = reason
	d.machineEpochs[mid]++
	for _, entry := range d.entries {
		if entry.MachineID != mid {
			continue
		}
		entry.MachineDown = true
		if entry.AnswerCancel != nil {
			entry.AnswerCancel()
		}
		entry.Queued = false
		d.queue = removeFromQueue(d.queue, entry.Key)
		if entry.Showing {
			d.closeDialogLocked(entry)
		}
	}
	d.mu.Unlock()

	if logDown {
		d.log(fmt.Sprintf("マシン切断: %s (%s)", mid, reason))
	}
	d.notify()
}

func removeFromQueue(q []string, target string) []string {
	out := q[:0]
	for _, k := range q {
		if k != target {
			out = append(out, k)
		}
	}
	return out
}

func (d *Daemon) pump() {
	var toPresent []*dialogEntry
	d.mu.Lock()
	if d.stopped {
		d.mu.Unlock()
		return
	}
	for len(d.queue) > 0 {
		key := d.queue[0]
		d.queue = d.queue[1:]
		entry := d.entries[key]
		if entry == nil || entry.Resolved || entry.Dismissed || entry.MachineDown || entry.AnswerPending || entry.Retry != nil {
			continue
		}
		entry.Queued = false
		entry.Showing = true
		toPresent = append(toPresent, entry)
	}
	d.mu.Unlock()

	for _, entry := range toPresent {
		d.wg.Add(1)
		go func(e *dialogEntry) {
			defer d.wg.Done()
			d.present(e)
		}(entry)
	}
}

func (d *Daemon) present(entry *dialogEntry) {
	d.mu.Lock()
	if !d.isActiveLocked(entry) {
		entry.Showing = false
		d.mu.Unlock()
		return
	}
	spec := core.BuildDialogSpec(entry.Decision, entry.Machine, len(d.children), d.cfg.LaterDur, time.Now())
	if entry.Draft != nil {
		optIDs := append([]string{}, entry.Draft.OptionIDs...)
		spec.Draft = &core.DialogDraft{
			OptionIDs:   optIDs,
			Text:        entry.Draft.Text,
			Attachments: append([]core.DialogAttachment(nil), entry.Draft.Attachments...),
		}
	}
	epoch := d.machineEpochs[entry.MachineID]
	runCtx := d.runCtx
	mid := entry.MachineID
	did := entry.Decision.DecisionID
	dec := entry.Decision
	d.mu.Unlock()

	if d.rich != nil && spec.AllowText {
		draftDir, err := d.rich.Store.DraftDirectory(mid, did)
		if err != nil {
			d.mu.Lock()
			entry.Showing = false
			d.mu.Unlock()
			d.log(fmt.Sprintf("添付の準備に失敗: %v", err))
			return
		}
		spec.DraftDirectory = draftDir
	}

	if d.clientViews != nil {
		bg, err := d.clientViews.Displayed(runCtx, dec, mid)
		if err != nil {
			d.log(fmt.Sprintf("表示状態を照会できないため通知します: %v", err))
			bg = false
		}
		d.mu.Lock()
		active := d.isActiveLocked(entry) && d.machineEpochs[mid] == epoch
		if !active {
			entry.Showing = false
			if d.isActiveLocked(entry) && !entry.Queued && !entry.Dismissed && !entry.AnswerPending && entry.Retry == nil {
				entry.Queued = true
				d.queue = append(d.queue, entry.Key)
				d.schedulePumpLocked()
			}
			d.mu.Unlock()
			return
		}
		if bg {
			entry.Showing = false
			entry.WaitingView = true
			d.mu.Unlock()
			d.notify()
			return
		}
		d.mu.Unlock()
	}

	d.mu.Lock()
	if !d.isActiveLocked(entry) {
		entry.Showing = false
		d.mu.Unlock()
		return
	}
	entry.WaitingView = false
	spec.PresentInBackground = len(d.children) > 0
	specPath := d.specFilePath(entry.Key)
	spec.ResultPath = specPath + ".result.jsonl"
	spec.DaemonPID = os.Getpid()
	spec.DaemonOwner = d.cfg.Owner
	spec.DaemonOwnershipPath = core.DaemonJSONPath(d.cfg.StateDir)
	d.mu.Unlock()

	if err := os.MkdirAll(filepath.Dir(specPath), 0700); err != nil {
		d.mu.Lock()
		entry.Showing = false
		d.mu.Unlock()
		d.log(fmt.Sprintf("spec ファイルの書き込みに失敗 (%s): %v", did, err))
		return
	}
	specData, err := json.Marshal(spec)
	if err != nil {
		d.mu.Lock()
		entry.Showing = false
		d.mu.Unlock()
		d.log(fmt.Sprintf("spec ファイルの書き込みに失敗 (%s): %v", did, err))
		return
	}
	if err := os.WriteFile(specPath, specData, 0600); err != nil {
		d.mu.Lock()
		entry.Showing = false
		d.mu.Unlock()
		d.log(fmt.Sprintf("spec ファイルの書き込みに失敗 (%s): %v", did, err))
		return
	}

	d.log(fmt.Sprintf("ダイアログを表示: %s", did))
	handle, err := d.spawnDialog(specPath, spec)
	if err != nil {
		removeDialogFiles(specPath)
		d.mu.Lock()
		entry.Showing = false
		stopped := d.stopped
		d.mu.Unlock()
		d.log(fmt.Sprintf("パネルを起動できないため停止します: %v", err))
		if !stopped && d.onFatal != nil {
			d.onFatal(err)
		}
		return
	}

	richCtx, richCancel := context.WithCancel(runCtx)
	child := &childWindow{
		Entry:        entry,
		SpecPath:     specPath,
		Handle:       handle,
		InBackground: spec.PresentInBackground,
		RichCancel:   richCancel,
	}

	d.mu.Lock()
	if d.stopped || entry.Resolved || entry.MachineDown {
		d.mu.Unlock()
		richCancel()
		handle.Close()
		removeDialogFiles(specPath)
		d.mu.Lock()
		entry.Showing = false
		d.mu.Unlock()
		return
	}
	d.children[entry.Key] = child
	d.refreshWindowCountsLocked()
	d.mu.Unlock()

	if child.InBackground {
		d.refreshBackgroundWindows()
	}
	if d.rich != nil {
		d.wg.Add(1)
		go func() {
			defer d.wg.Done()
			d.rich.Load(richCtx, spec, mid, func(msg map[string]any) {
				if richCtx.Err() == nil {
					handle.Respond(msg)
				}
			})
		}()
	}
	d.notify()
	d.consumeChild(child)
}

func (d *Daemon) refreshBackgroundWindows() {
	if d.clientViews == nil {
		return
	}
	d.visibilityMu.Lock()
	defer d.visibilityMu.Unlock()

	d.mu.Lock()
	if d.stopped {
		d.mu.Unlock()
		return
	}
	runCtx := d.runCtx
	var waiting []*dialogEntry
	for _, entry := range d.entries {
		if entry.WaitingView && d.isActiveLocked(entry) && !entry.Showing && !entry.Queued &&
			!entry.Dismissed && !entry.AnswerPending && entry.Retry == nil {
			waiting = append(waiting, entry)
		}
	}
	d.mu.Unlock()

	for _, entry := range waiting {
		displayed, err := d.clientViews.Displayed(runCtx, entry.Decision, entry.MachineID)
		if err == nil && displayed {
			continue
		}
		d.mu.Lock()
		if d.isActiveLocked(entry) && entry.WaitingView && !entry.Showing && !entry.Queued &&
			!entry.Dismissed && !entry.AnswerPending && entry.Retry == nil {
			entry.WaitingView = false
			entry.Queued = true
			d.queue = append(d.queue, entry.Key)
			d.schedulePumpLocked()
		}
		d.mu.Unlock()
	}
}

func (d *Daemon) consumeChild(child *childWindow) {
	for raw := range child.Handle.Lines() {
		d.mu.Lock()
		skip := child.Handled || d.stopped
		d.mu.Unlock()
		if skip {
			continue
		}
		var msg map[string]any
		if err := json.Unmarshal([]byte(raw), &msg); err != nil {
			preview := raw
			if len(preview) > 120 {
				preview = preview[:120]
			}
			d.log(fmt.Sprintf("ダイアログの JSON でない行を捨てました: %s", preview))
			continue
		}
		if evName, _ := msg["event"].(string); evName == "shown" {
			d.mu.Lock()
			child.Shown = true
			d.mu.Unlock()
			continue
		} else if evName == "draft" {
			if rawDraft, ok := msg["draft"]; ok {
				draft := parseDraftValue(rawDraft)
				d.mu.Lock()
				child.Entry.Draft = draft
				d.mu.Unlock()
			}
			continue
		}
		resName, ok := msg["result"].(string)
		if !ok || resName == "" {
			continue
		}
		d.mu.Lock()
		child.Handled = true
		d.mu.Unlock()
		d.handleResult(child, resName, msg)
	}

	outcome := <-child.Handle.Exited()
	child.RichCancel()
	removeDialogFiles(child.SpecPath)

	entry := child.Entry
	d.mu.Lock()
	entry.Showing = false
	if d.children[entry.Key] == child {
		delete(d.children, entry.Key)
	}
	d.refreshWindowCountsLocked()
	stopped := d.stopped
	fatal := outcome.Err
	handled := child.Handled
	closedByDaemon := child.ClosedByDaemon
	shouldSnoozeOrRequeue := !handled && !entry.MachineDown && !entry.Resolved && !stopped && !entry.AnswerPending && entry.Retry == nil
	if shouldSnoozeOrRequeue && closedByDaemon {
		entry.Queued = true
		d.queue = append(d.queue, entry.Key)
	}
	d.mu.Unlock()

	d.notify()

	if fatal != nil && !closedByDaemon && !stopped {
		d.log(fmt.Sprintf("パネルを起動できないため停止します: %v", fatal))
		go d.Stop()
		if d.onFatal != nil {
			d.onFatal(fatal)
		}
		return
	}

	if shouldSnoozeOrRequeue && !closedByDaemon {
		d.snooze(entry)
	}
	d.mu.Lock()
	d.schedulePumpLocked()
	d.mu.Unlock()
	d.notify()
}

func (d *Daemon) handleResult(child *childWindow, resName string, msg map[string]any) {
	entry := child.Entry
	switch resName {
	case "answer":
		var ids []string
		if rawIDs, ok := msg["option_ids"].([]any); ok {
			for _, item := range rawIDs {
				if s, ok := item.(string); ok && s != "" {
					ids = append(ids, s)
				}
			}
		}
		text, _ := msg["text"].(string)
		text = strings.TrimSpace(text)

		d.mu.Lock()
		allowText := entry.Decision.AllowText
		resolved := entry.Resolved
		d.mu.Unlock()

		var attachments []core.DialogAttachment
		if allowText {
			attachments = parseAttachmentsValue(msg["attachments"])
		}
		if !resolved && (len(ids) > 0 || text != "" || len(attachments) > 0) {
			d.submitAnswer(entry, answerDraft{
				OptionIDs:   ids,
				Text:        text,
				Attachments: attachments,
			})
		}
	case "later", "dismiss", "closed":
		d.snooze(entry)
	}
}

func (d *Daemon) snooze(entry *dialogEntry) {
	d.mu.Lock()
	if d.stopped || entry.Resolved || entry.MachineDown || d.entries[entry.Key] != entry {
		d.mu.Unlock()
		return
	}
	entry.Dismissed = true
	laterDur := d.cfg.LaterDur
	if laterDur <= 0 {
		laterDur = core.DefaultLaterDuration
	}
	mins := int(math.Round(laterDur.Minutes()))
	did := entry.Decision.DecisionID
	if entry.SnoozeTimer != nil {
		entry.SnoozeTimer.Stop()
	}
	entry.SnoozeTimer = time.AfterFunc(laterDur, func() {
		d.mu.Lock()
		entry.SnoozeTimer = nil
		entry.Dismissed = false
		if d.stopped || entry.Resolved || entry.MachineDown || d.entries[entry.Key] != entry {
			d.mu.Unlock()
			return
		}
		changed := false
		if !entry.Queued && !entry.Showing {
			entry.Queued = true
			d.queue = append(d.queue, entry.Key)
			d.schedulePumpLocked()
			changed = true
		}
		d.mu.Unlock()
		if changed {
			d.notify()
		}
	})
	d.mu.Unlock()

	d.log(fmt.Sprintf("あとで: %s を %d 分後にもう一度出します", did, mins))
	d.notify()
}

func (d *Daemon) closeDialogLocked(target *dialogEntry) {
	for _, child := range d.children {
		if target != nil && child.Entry != target {
			continue
		}
		child.RichCancel()
		child.ClosedByDaemon = true
		d.log(fmt.Sprintf("ダイアログを閉じます: %s", child.Entry.Decision.DecisionID))
		_ = os.Remove(child.SpecPath)
		child.Handle.Close()
	}
}

func (d *Daemon) refreshWindowCountsLocked() {
	rem := max(0, len(d.children)-1)
	for _, child := range d.children {
		child.Handle.Respond(map[string]any{
			"status":          "windows",
			"queue_remaining": rem,
		})
	}
}

func (d *Daemon) settleAnswer(entry *dialogEntry) {
	d.mu.Lock()
	if entry.AnswerRetryTimer != nil {
		entry.AnswerRetryTimer.Stop()
		entry.AnswerRetryTimer = nil
	}
	entry.AnswerPending = false
	entry.Retry = nil
	mid := entry.MachineID
	dec := entry.Decision
	d.mu.Unlock()

	dec.Status = "answered"
	d.onResolved(mid, dec)
}

func (d *Daemon) submitAnswer(entry *dialogEntry, draft answerDraft) bool {
	d.mu.Lock()
	if !d.isActiveLocked(entry) || entry.AnswerPending {
		d.mu.Unlock()
		return false
	}
	entry.AnswerPending = true
	ansCtx, ansCancel := context.WithCancel(d.runCtx)
	entry.AnswerCancel = ansCancel
	draftCopy := answerDraft{
		OptionIDs:   append([]string{}, draft.OptionIDs...),
		Text:        draft.Text,
		Attachments: append([]core.DialogAttachment(nil), draft.Attachments...),
	}
	entry.Draft = &draftCopy
	mid := entry.MachineID
	did := entry.Decision.DecisionID
	allowText := entry.Decision.AllowText
	isCodexQuestion := entry.Decision.Kind == "agent_prompt" &&
		entry.Decision.Origin != nil &&
		entry.Decision.Origin.Agent == "codex" &&
		entry.Decision.Origin.Reason == "screen_prompt"
	d.mu.Unlock()

	d.notify()

	textSuffix := ""
	if draftCopy.Text != "" {
		textSuffix = " +text"
	}
	optSummary := "-"
	if len(draftCopy.OptionIDs) > 0 {
		optSummary = strings.Join(draftCopy.OptionIDs, ",")
	}
	d.log(fmt.Sprintf("回答を送信: %s option=%s%s", did, optSummary, textSuffix))

	answerText := draftCopy.Text
	var res core.CommandResult
	if len(draftCopy.Attachments) > 0 {
		if d.rich == nil || !allowText {
			res = core.CommandResult{Code: 1, Stderr: "この判断待ちは画像を添付できません"}
		} else {
			paths := make([]string, 0, len(draftCopy.Attachments))
			for _, a := range draftCopy.Attachments {
				if a.Path != "" {
					paths = append(paths, a.Path)
				}
			}
			saved, err := d.rich.Save(ansCtx, mid, did, paths)
			if err != nil {
				res = core.CommandResult{Code: 1, Stderr: err.Error()}
			} else {
				var parts []string
				if answerText != "" {
					parts = append(parts, answerText)
				}
				for _, f := range saved {
					parts = append(parts, "添付画像: "+f)
				}
				answerText = strings.Join(parts, "\n")
			}
		}
	}

	if res.Code == 0 && res.Stderr == "" {
		d.mu.Lock()
		stillActive := d.isActiveLocked(entry)
		resolvedStatus := entry.ResolvedStatus
		resolvedAt := entry.ResolvedAt
		d.mu.Unlock()

		if !stillActive {
			d.mu.Lock()
			entry.AnswerPending = false
			d.mu.Unlock()
			if d.rich != nil && resolvedStatus != "" && len(draftCopy.Attachments) > 0 {
				_ = d.rich.Resolve(context.Background(), mid, did, resolvedStatus, resolvedAt)
			}
			return false
		}

		args := []string{"decision", "answer", did}
		args = append(args, draftCopy.OptionIDs...)
		args = append(args, "--responder", Responder, "--machine", mid)
		if answerText != "" {
			args = append(args, "--text", answerText)
		}
		res = d.runAnswer(ansCtx, args)
	}

	detail := strings.TrimSpace(strings.Join(nonEmptyStrings(res.Stdout, res.Stderr), "\n"))
	if detail == "" {
		detail = "unknown"
	}
	if res.Code == 0 || (!isCodexQuestion && strings.Contains(detail, "decision_already_resolved")) {
		d.settleAnswer(entry)
		return true
	}

	d.mu.Lock()
	resolved := entry.Resolved || d.entries[entry.Key] != entry || d.stopped
	resolvedStatus := entry.ResolvedStatus
	resolvedAt := entry.ResolvedAt
	d.mu.Unlock()
	if resolved {
		if d.rich != nil && resolvedStatus != "" && len(draftCopy.Attachments) > 0 {
			if err := d.rich.Resolve(context.Background(), mid, did, resolvedStatus, resolvedAt); err != nil {
				d.log(fmt.Sprintf("添付の整理に失敗: %v", err))
			}
		}
		return false
	}

	d.mu.Lock()
	entry.AnswerPending = false
	needsLookup := isCodexQuestion && (entry.MachineDown ||
		uncertainAnswerErrors[answerErrorCode(res.Stdout, res.Stderr)] ||
		res.Interrupted || res.Code == 255)
	if needsLookup || tailscaleLoginRe.MatchString(detail) {
		if entry.Retry == nil {
			limit := d.cfg.AnswerRetryLimit
			if limit <= 0 {
				limit = DefaultAnswerRetryLimit
			}
			interval := d.cfg.AnswerRetryInterval
			if interval <= 0 {
				interval = DefaultAnswerRetryInterval
			}
			entry.Retry = &answerRetry{
				Draft:    draftCopy,
				Deadline: time.Now().Add(time.Duration(limit) * interval),
			}
		} else {
			entry.Retry.Draft = draftCopy
		}
		entry.Retry.NeedsLookup = entry.Retry.NeedsLookup || needsLookup
		entry.Retry.Attempts++
		d.closeDialogLocked(entry)
		d.scheduleAnswerRetryLocked(entry)
		d.mu.Unlock()

		d.log(fmt.Sprintf("回答の送信に失敗 (%s): %s", did, detail))
		d.notify()
		return false
	}

	entry.Retry = nil
	child := d.children[entry.Key]
	if unregisteredAnswerError(detail) && d.replaceUnregistered != nil &&
		d.replaceUnregistered("このブリッジはサーバーが起動したものでないため、承認を送れません") {
		// The replacement stops this bridge and opens the decision again with
		// the choice and text kept, so the panel stays as it is (sending)
		// instead of showing an error.
		d.mu.Unlock()
		d.log(fmt.Sprintf("回答の送信に失敗 (%s): %s", did, detail))
		return false
	}
	if child != nil && child.Entry == entry {
		child.Handled = false
		d.mu.Unlock()
		d.log(fmt.Sprintf("回答の送信に失敗 (%s): %s", did, detail))
		child.Handle.Respond(map[string]any{
			"status":  "error",
			"message": fmt.Sprintf("回答を送信できませんでした。再回答できます。\n%s", detail),
		})
	} else {
		if !entry.MachineDown && !entry.Queued {
			entry.Queued = true
			d.queue = append(d.queue, entry.Key)
			d.schedulePumpLocked()
		}
		d.mu.Unlock()
		d.log(fmt.Sprintf("回答の送信に失敗 (%s): %s", did, detail))
		d.notify()
	}
	return false
}

func (d *Daemon) scheduleAnswerRetryLocked(entry *dialogEntry) {
	retry := entry.Retry
	if retry == nil || d.stopped || entry.Resolved {
		return
	}
	limit := d.cfg.AnswerRetryLimit
	if limit <= 0 {
		limit = DefaultAnswerRetryLimit
	}
	if retry.Attempts >= limit || !time.Now().Before(retry.Deadline) {
		entry.Retry = nil
		if !entry.MachineDown && !entry.Queued {
			entry.Queued = true
			d.queue = append(d.queue, entry.Key)
			d.schedulePumpLocked()
		}
		return
	}
	interval := d.cfg.AnswerRetryInterval
	if interval <= 0 {
		interval = DefaultAnswerRetryInterval
	}
	if entry.AnswerRetryTimer != nil {
		entry.AnswerRetryTimer.Stop()
	}
	entry.AnswerRetryTimer = time.AfterFunc(interval, func() {
		d.wg.Add(1)
		defer d.wg.Done()

		d.mu.Lock()
		entry.AnswerRetryTimer = nil
		if entry.Resolved || d.stopped || d.entries[entry.Key] != entry {
			d.mu.Unlock()
			return
		}
		if !d.isActiveLocked(entry) {
			d.scheduleAnswerRetryLocked(entry)
			d.mu.Unlock()
			return
		}
		needsLookup := retry.NeedsLookup
		epoch := d.machineEpochs[entry.MachineID]
		mid := entry.MachineID
		did := entry.Decision.DecisionID
		runCtx := d.runCtx
		d.mu.Unlock()

		if needsLookup {
			dec, err := d.getDecision(runCtx, mid, did)
			if err != nil {
				d.log(fmt.Sprintf("回答の再送前に判断待ちを確認できませんでした (%s): %v", did, err))
				d.mu.Lock()
				if entry.Retry == retry && !entry.Resolved && !d.stopped && d.entries[entry.Key] == entry {
					retry.Attempts++
					d.scheduleAnswerRetryLocked(entry)
				}
				d.mu.Unlock()
				return
			}
			d.mu.Lock()
			if entry.Retry != retry {
				d.mu.Unlock()
				return
			}
			if !d.isActiveLocked(entry) || d.machineEpochs[mid] != epoch {
				d.scheduleAnswerRetryLocked(entry)
				d.mu.Unlock()
				return
			}
			if dec.DecisionID != did {
				retry.Attempts++
				d.scheduleAnswerRetryLocked(entry)
				d.mu.Unlock()
				d.log(fmt.Sprintf("回答の再送前に判断待ちを確認できませんでした (%s): different decision ID", did))
				return
			}
			switch dec.Status {
			case "answered", "cancelled", "expired":
				d.mu.Unlock()
				d.onResolved(mid, dec)
				return
			case "pending":
				entry.Decision = dec
			default:
				retry.Attempts++
				d.scheduleAnswerRetryLocked(entry)
				d.mu.Unlock()
				d.log(fmt.Sprintf("回答の再送前に判断待ちを確認できませんでした (%s): unknown status %s", did, dec.Status))
				return
			}
			d.mu.Unlock()
		}

		d.submitAnswer(entry, retry.Draft)
	})
}

func answerErrorCode(stdout, stderr string) string {
	for _, out := range []string{stderr, stdout} {
		for _, line := range strings.Split(out, "\n") {
			var parsed struct {
				Error struct {
					Code string `json:"code"`
				} `json:"error"`
			}
			if json.Unmarshal([]byte(line), &parsed) == nil && parsed.Error.Code != "" {
				return parsed.Error.Code
			}
		}
	}
	return ""
}

func parseDraftValue(raw any) *answerDraft {
	m, ok := raw.(map[string]any)
	if !ok {
		return nil
	}
	var ids []string
	if rawIDs, ok := m["option_ids"].([]any); ok {
		for _, item := range rawIDs {
			if s, ok := item.(string); ok && s != "" {
				ids = append(ids, s)
			}
		}
	}
	text, _ := m["text"].(string)
	return &answerDraft{
		OptionIDs:   ids,
		Text:        text,
		Attachments: parseAttachmentsValue(m["attachments"]),
	}
}

func parseAttachmentsValue(raw any) []core.DialogAttachment {
	arr, ok := raw.([]any)
	if !ok || len(arr) == 0 {
		return nil
	}
	out := make([]core.DialogAttachment, 0, len(arr))
	for _, item := range arr {
		switch v := item.(type) {
		case string:
			if v != "" {
				out = append(out, core.DialogAttachment{Path: v, Name: filepath.Base(v)})
			}
		case map[string]any:
			p, _ := v["path"].(string)
			n, _ := v["name"].(string)
			if p != "" {
				if n == "" {
					n = filepath.Base(p)
				}
				out = append(out, core.DialogAttachment{Path: p, Name: n})
			}
		}
	}
	return out
}

func removeDialogFiles(specPath string) {
	if specPath == "" {
		return
	}
	_ = os.Remove(specPath)
	_ = os.Remove(specPath + ".result.jsonl")
}

func nonEmptyStrings(vals ...string) []string {
	var out []string
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			out = append(out, v)
		}
	}
	return out
}

// Unused helper guard for compile-time interface assertion.
var _ = slices.Contains[[]string, string]
