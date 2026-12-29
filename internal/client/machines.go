package client

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"sync"
	"syscall"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/kitty"
	"github.com/kazuph/ikesu/internal/latency"
	"github.com/kazuph/ikesu/internal/machine"
	"github.com/kazuph/ikesu/internal/platform"
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/tui"
)

type managedEndpoint struct {
	snapshotFromPreviousEndpoint bool

	runawayAlerts    []endpoint.RunawayAlert
	resources        machineResources
	oyagoiProjection *oyagoiProjection
	oyagoiCheck      *oyagoiSelection
	guardApproval    approvalState
	approvalInput    map[string]time.Time
	approvalPrefix   bool
	prefixInput      uint64 // the input number of that prefix key
	processedInput   uint64
	inputOrder       *inputOrder // numbering of keys across this endpoint's connections
	selection        *paintedSelection

	snapshotAttempt          uint64
	boot                     string
	textOnly                 bool
	mouse                    hostMouseState
	profile                  machine.Profile
	connection               *endpointConnection
	cancel                   context.CancelFunc
	ctx                      context.Context
	attempt                  uint64
	retry                    retryPolicy
	status, reason, approval string
	snapshot                 *render.Input
	disconnectedKoiSpaces    []int
	epoch                    uint64
	requestAck               bool
	hostKbdFlags             int
	removed                  bool
	autoDisconnected         bool
	recoverOnConnect         bool
	connectFailed            bool
	paste                    *clipboardPaste
	restarting               bool
	upgradePending           bool
	upgradeRetryAt           time.Time
	hold                     *inputHold
	holds                    int    // how many began
	shownPane                int    // plainPane of the last frame written
	heldSent                 uint64 // the last held key sent after a replacement
}

type endpointEvent struct {
	id             string
	attempt        uint64
	connection     *endpointConnection
	message        msg
	err            error
	approval       string
	catalogChanged bool
	oyagoiChanged  bool
	formUpdate     func()
	configRevision uint64
	hidden         bool
	connectFailed  bool
	upgrade        *upgradeCheckResult
}

type pendingMachine struct {
	pane               int
	inputSequence      uint64
	sidebar            *machineSidebarAction
	keys               []input.Event
	id                 string
	workspace          int
	generation         string
	deadline           time.Time
	requested          bool
	create             bool
	previousWorkspaces map[int]bool
}

type machineClient struct {
	pasteAt            [4]any // the machine, its connection and its hold when the paste began
	pastePane, pasteTo int    // the pane then, -1 for none; the pane it must go to, 0 as usual
	playing            map[int]bool
	browserSpaces      map[int]bool
	browserTabs        map[string]bool
	runawayOpen        runawaySelection
	runawayInspect     runawaySelection
	runawayFocus       *runawayFocusRequest
	runawayFocusError  string
	runawayPainted     runawaySelection
	runawayPaintedSize tui.Winsize
	runawayToast       runawaySelection
	selectionFile      *selectionFile
	search             *workspaceSearch
	searchButtons      workspaceSearchButtons
	searchRelease      bool
	oyagoiStore        oyagoiStore
	oyagoi             *oyagoiSelection
	oyagoiCache        *oyagoiCache
	koiNext            time.Time
	koiClock           render.KoiAnimation
	koiVisible         bool
	koiKitty           bool
	koiRetained        bool
	koiInput           render.Input
	koiScene           render.KoiScene

	sidebarStylePreview        string
	sidebarStyleStartupChecked bool

	workspaceKeyReleases map[rune]bool
	// localKeys' result for one local snapshot (view_actions.go).
	localKeysFrom    *render.Input
	localKeysDesktop bool
	localKeysConfig  config.Config
	localKeysOwners  []keyOwner

	clientVersion     string
	upgradeInputNoted bool   // the log says why the upgrade waits
	lostInput         string // from an upgrade that did not happen, for the next one
	failedUpgrades    map[upgradeIdentity]bool
	trace             *latency.Trace
	drawSeq, probeSeq uint64
	probeUntil        time.Time
	probeEndpoint     string
	probeGeneration   uint64
	probeUnanswered   uint64
	probeDiscardNext  bool
	nativeTransfer    *nativeViewerTransfer
	fileGraphics      graphicsFileReceiver
	mouse             hostMouseState
	hostKbdFlags      int
	inputSource       platform.InputSource
	session           string
	configEdits       []pendingConfigEdit
	configEditMu      sync.Mutex
	configEditing     bool
	configRevision    uint64
	settings          *localSettings
	endpoints         map[string]*managedEndpoint
	openRemote        func(machine.Profile, func(string)) (io.ReadWriteCloser, error)
	recoverRemote     func(context.Context, machine.Profile, string) error
	order             []string
	active            string
	pending           *pendingMachine
	drag              *machineDrag
	size              tui.Winsize
	in, out           *os.File
	writePasteboard   func(string) error
	events            chan endpointEvent
	ctx               context.Context
	workers           sync.WaitGroup
	sidebar           render.MachineSidebar
	// headingFocus is the sidebar heading ⌘J/⌘K rests on.
	headingFocus *render.SidebarStop
	// commandHeld is set while Ikesu.app says ⌘ alone is held, until the
	// end of the hold, any other input or commandHintsTTL.
	commandHeld   bool
	commandHeldAt time.Time
	// commandSentTo is the machine told of the hold (its server draws the
	// sidebar); the end goes there whatever the layout is then.
	commandSentTo   string
	frames          render.Encoder
	nativeMenu      render.NativeMenuSignal
	nativePanes     render.NativePaneSignal
	composer        render.Composer
	outputFence     render.OutputFence
	paintQueued     bool
	inputBatch      bool
	title           windowTitleState
	regions         *render.Output
	tabFeedback     *tabFeedback
	held            []input.Event
	suppressRelease bool
	blurred         bool
	notice          string
	noticeUntil     time.Time
	machineToast    *render.Toast
	forms           *tui.MachineForms
	idle            *idleDialog
	prune           *machinePrune
	pruneRequest    uint64
	idleRequest     uint64
	idleToast       string
	readClipboard   func(context.Context) (clipboardContent, error)

	focusKnown           bool
	lastClientView       *api.ClientView
	clientViewConnection *endpointConnection
}

func savedMachines(session string) []machine.Profile {
	return (machine.Catalog{Path: filepath.Join(api.SessionDir(session), "machines.json")}).Load()
}

func hasEnabledMachine(profiles []machine.Profile) bool {
	for _, p := range profiles {
		if p.Enabled {
			return true
		}
	}
	return false
}

func pumpMachines(session string, local net.Conn, in, out *os.File, settings *localSettings, profiles []machine.Profile) pumpResult {
	size, err := tui.GetWinsize(in)
	if err != nil {
		fmt.Fprintln(out, "ikesu:", err)
		return pumpDone
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	m := &machineClient{clientVersion: settings.clientVersion, session: session, settings: settings, endpoints: map[string]*managedEndpoint{}, failedUpgrades: map[upgradeIdentity]bool{}, order: []string{"local"}, active: "local", size: size, in: in, out: out, events: make(chan endpointEvent), ctx: ctx}
	m.oyagoiStore.path = filepath.Join(api.StateDir(), "client-shell", "oyagoi.json")
	if err := os.MkdirAll(filepath.Dir(m.oyagoiStore.path), 0700); err != nil {
		fmt.Fprintln(out, "ikesu: HQ settings:", err)
		return pumpRejected
	}
	stopOyagoi, err := m.watchOyagoi(ctx)
	if err != nil {
		fmt.Fprintln(out, "ikesu: HQ settings watch:", err)
		return pumpRejected
	}
	defer stopOyagoi()
	if latency.Enabled {
		m.trace = latency.Open(filepath.Join(api.SessionDir(session), "client.log"))
	}
	defer m.trace.Close()
	m.koiKitty = kitty.SupportsImages(in, out)
	m.endpoints["local"] = &managedEndpoint{profile: machine.Profile{ID: "local", Label: machine.LocalLabel, Session: session, Enabled: true}}
	m.held = settings.retryHeld
	settings.retryHeld = nil
	m.initMachineForms()
	defer m.forms.Close()
	defer func() { _, _ = out.Write(m.frames.RestoreCursor()) }()
	defer func() { _ = m.inputSource.Prefix(false, false) }()
	for _, p := range profiles {
		if p.Enabled {
			m.endpoints[p.ID] = &managedEndpoint{profile: p}
			m.order = append(m.order, p.ID)
		}
	}
	m.selectionFile = newSelectionFile(session)
	if state := settings.upgradeState; state != nil {
		for id, saved := range state.Selections {
			if e := m.endpoints[id]; e != nil && saved.Target == e.profile.Target && saved.Session == m.selectionSession(id) {
				e.selection = &paintedSelection{target: saved.Target, session: saved.Session, value: saved.Value}
			}
		}
		if e := m.endpoints[state.Active]; e != nil && e.profile.Enabled {
			m.active = state.Active
		}
		if state.Rollback {
			m.failedUpgrades[state.Attempt] = true
			m.notify("upgrade: " + state.Reason + state.Dropped)
		} else if state.Dropped != "" {
			m.notify("upgrade" + state.Dropped)
		}
	}
	// A new screen for the phone opens where the phone's last screen was.
	if e := m.endpoints["local"]; e != nil && e.selection == nil {
		if saved := m.selectionFile.load(); saved != nil {
			e.selection = &paintedSelection{target: e.profile.Target, session: m.selectionSession("local"), value: saved}
		}
	}
	defer func() {
		cancel()
		for _, e := range m.endpoints {
			if e.cancel != nil {
				e.cancel()
			}
		}
		m.workers.Wait()
		if settings.upgrade != nil {
			m.saveUpgradeQueues()
		}
	}()
	m.start("local", local)
	for _, id := range m.order[1:] {
		m.start(id, nil)
	}
	stopCatalog, err := watchMachineCatalog(ctx, m.catalogPath(), func(ctx context.Context, err error) {
		m.post(ctx, endpointEvent{catalogChanged: true, err: err})
	})
	if err != nil {
		fmt.Fprintln(out, "ikesu: machine catalog watch:", err)
		return pumpRejected
	}
	defer stopCatalog()
	if err := m.refreshMachineCatalog(); err != nil {
		m.notify(err.Error())
	}
	readerState := settings.retryReader
	if readerState == nil {
		readerState = &machineInputState{framer: input.Framer{EscapeWaitMs: input.EndpointEscapeFlushMs, ColorReportPending: true}}
		if state := settings.upgradeState; state != nil && len(state.PendingInput) != 0 {
			m.held = append(m.held, normalizeMachineInput(readerState.framer.Push(state.PendingInput))...)
		}
	}
	settings.retryReader = nil
	var inputEvents <-chan input.Event
	stopInput := func() {}
	startInput := func() error {
		var err error
		inputEvents, stopInput, err = readMachineInputWithState(in, ctx, readerState)
		return err
	}
	if settings.upgradeState == nil || settings.upgradeState.Rollback {
		if err := startInput(); err != nil {
			fmt.Fprintln(out, "ikesu:", err)
			return pumpDone
		}
	}
	defer func() {
		stopInput()
		if settings.upgrade != nil {
			settings.retryReader = readerState
			settings.retryHeld = append(settings.retryHeld, m.held...)
			for event := range inputEvents {
				settings.retryHeld = append(settings.retryHeld, event)
			}
			settings.retryHeld = append(settings.retryHeld, readerState.unsent...)
			readerState.unsent = nil
		}
	}()
	winch := make(chan os.Signal, 4)
	signal.Notify(winch, syscall.SIGWINCH)
	defer signal.Stop(winch)
	var playback <-chan time.Time
	if desktopApp && desktopAppInstance != "" && filepath.Base(desktopAppInstance) == desktopAppInstance {
		ticker := time.NewTicker(500 * time.Millisecond)
		defer ticker.Stop()
		playback = ticker.C
	}
	timer := time.NewTimer(initialRetryDelay)
	if !timer.Stop() {
		<-timer.C
	}
	defer timer.Stop()
	for {
		next := m.nextDeadline()
		var alarm <-chan time.Time
		if !next.IsZero() {
			timer.Reset(max(time.Duration(0), time.Until(next)))
			alarm = timer.C
		}
		select {
		case event, ok := <-inputEvents:
			if !ok {
				return pumpDone
			}
			if _, err := m.drainInput(event, inputEvents); err != nil {
				m.notify(err.Error())
				_ = m.paint()
			}
		case <-winch:
			if size, err := tui.GetWinsize(in); err == nil {
				if err := m.handleResize(size); err != nil {
					return pumpDone
				}
			}
		case event := <-m.events:
			// Consume keys already read from the terminal before deciding whether a
			// newly arrived approval may take input focus.
			if event.message.Type == "decisions" {
				select {
				case first, ok := <-inputEvents:
					if ok {
						if _, err := m.drainInput(first, inputEvents); err != nil {
							m.notify(err.Error())
						}
					}
				default:
				}
				if readerState.pending.Load() {
					if e := m.endpoints[m.active]; e != nil && e.snapshot != nil && e.snapshot.State != nil {
						if e.approvalInput == nil {
							e.approvalInput = make(map[string]time.Time)
						}
						e.approvalInput[fmt.Sprintf("p%d", e.snapshot.State.FocusedPane())] = time.Now()
					}
				}
			}
			if result, done := m.event(event); done {
				if result == pumpUpgrade {
					if readerState.pending.Load() && m.awaitUpgradeInput(readerState) {
						m.settings.upgrade = nil // the reader goes on: a stop restarts a paste's timeout
						m.deferUpgrade()
						continue
					}
					stopInput()
					ctx, cancel := context.WithTimeout(m.ctx, attachTimeout)
					err := m.prepareUpgrade(ctx, readerState, inputEvents)
					cancel()
					if err != nil {
						var end pumpEnd
						if errors.As(err, &end) {
							m.settings.upgrade = nil
							return pumpResult(end)
						}
						m.upgradeFailed(err)
						if err := startInput(); err != nil {
							fmt.Fprintln(out, "ikesu:", err)
							return pumpDone
						}
						_ = m.paint()
						continue
					}
				}
				return result
			}
			if inputEvents == nil && event.id == "local" && event.connection != nil {
				if err := startInput(); err != nil {
					fmt.Fprintln(out, "ikesu:", err)
					return pumpDone
				}
			}
		case <-playback:
			nextPlaying := browserPlayback(filepath.Join(os.TempDir(), "ikesu-playing-"+desktopAppInstance))
			spaces, tabs := browserOpen(filepath.Join(os.TempDir(), "ikesu-browser-open-"+desktopAppInstance))
			if !maps.Equal(m.playing, nextPlaying) || !maps.Equal(m.browserSpaces, spaces) || !maps.Equal(m.browserTabs, tabs) {
				m.playing, m.browserSpaces, m.browserTabs = nextPlaying, spaces, tabs
				if err := m.paint(); err != nil {
					return pumpDone
				}
			}
		case <-alarm:
			now := time.Now()
			if m.koiVisible && !m.paintQueued && next.Equal(m.koiNext) {
				if blink := m.machineConnectionBlinkDeadline(); blink.IsZero() || now.Before(blink) {
					if err := m.paintKoi(now); err != nil {
						return pumpDone
					}
					continue
				}
			}
			m.advance(now)
			if err := m.paint(); err != nil {
				return pumpDone
			}
		}
		if !timer.Stop() {
			select {
			case <-timer.C:
			default:
			}
		}
	}
}

// Derive the workspace indicators from the same tab set in tab mode.
func browserOpen(path string) (map[int]bool, map[string]bool) {
	var snapshot struct {
		Scope      string
		Workspaces []string
		Tabs       []string
	}
	data, err := os.ReadFile(path)
	if err != nil || json.Unmarshal(data, &snapshot) != nil {
		return nil, nil
	}
	spaces := make(map[int]bool)
	switch snapshot.Scope {
	case "space":
		for _, key := range snapshot.Workspaces {
			if ref, ok := api.ParseWorkspaceRef(key); ok && ref.Number > 0 && key == api.FormatWorkspaceID(ref.Number) {
				spaces[ref.Number] = true
			}
		}
		return spaces, nil
	case "tab":
		tabs := make(map[string]bool)
		for _, key := range snapshot.Tabs {
			ref, ok := api.ParseTabRef(key)
			if ok && ref.Workspace.Number > 0 && ref.Number > 0 && key == api.FormatTabID(ref.Workspace.Number, ref.Number) {
				spaces[ref.Workspace.Number] = true
				tabs[key] = true
			}
		}
		return spaces, tabs
	default:
		return nil, nil
	}
}

// Ikesu.app atomically publishes local workspace IDs for this window only.
func browserPlayback(path string) map[int]bool {
	data, err := os.ReadFile(path)
	var ids []string
	if err != nil || json.Unmarshal(data, &ids) != nil {
		return nil
	}
	playing := make(map[int]bool)
	for _, key := range ids {
		var id int
		if _, err := fmt.Sscanf(key, "s%d", &id); err == nil && id > 0 && key == fmt.Sprintf("s%d", id) {
			playing[id] = true
		}
	}
	return playing
}

func (m *machineClient) handleResize(size tui.Winsize) error {
	m.size = size
	m.mouse.Resize(size)
	m.koiInput.KoiCellW, m.koiInput.KoiCellH = m.mouse.cellW, m.mouse.cellH
	if m.out != nil {
		if _, err := m.out.WriteString("\x1b[16t\x1b[14t"); err != nil {
			return err
		}
	}
	if e := m.endpoints[m.active]; e != nil && e.connection != nil {
		_ = e.connection.enqueue(resizeMessage(size))
	}
	return m.paint()
}

func resizeMessage(size tui.Winsize) msg {
	return msg{Type: "resize", Cols: size.Cols, Rows: size.Rows, Xpixel: size.Xpixel, Ypixel: size.Ypixel}
}

func (m *machineClient) notify(text string) {
	m.notice = text
	m.noticeUntil = time.Now().Add(connectionNotice)
}

func (m *machineClient) nextDeadline() time.Time {
	var next time.Time
	include := func(t time.Time) {
		if !t.IsZero() && (next.IsZero() || t.Before(next)) {
			next = t
		}
	}
	include(m.noticeUntil)
	include(m.commandHintsDeadline())
	include(m.machineConnectionBlinkDeadline())
	if !m.paintQueued {
		include(m.koiNext)
	}
	if m.paintQueued {
		include(m.outputFence.Deadline())
	}
	if m.pending != nil {
		include(m.pending.deadline)
		if len(m.pending.keys) > 0 {
			include(m.pending.inputDeadline())
		}
	}
	if e := m.endpoints[m.active]; e != nil && e.snapshot != nil && e.snapshot.State != nil {
		focused := fmt.Sprintf("p%d", e.snapshot.State.FocusedPane())
		if at := e.guardApproval.openDeadline(focused, e.approvalInput[focused]); at.After(time.Now()) && m.approvalCanOpen(e) {
			include(at)
		}
	}
	autoDisconnectAfter := m.autoDisconnectAfter()
	for id, e := range m.endpoints {
		if e.connection != nil {
			include(e.connection.remoteProbeAt)
		}
		include(e.retry.next)
		include(m.resourcesDeadline(e))
		include(e.upgradeRetryAt)
		if e.hold != nil {
			include(e.hold.expires)
		}
		if id != "local" {
			include(e.autoDisconnectDeadline(autoDisconnectAfter))
		}
	}
	return next
}

func (m *machineClient) machineConnectionBlinkDeadline() time.Time {
	active := m.endpoints[m.active]
	if m.paintQueued || m.sidebar.ConnectionBlinkTime.IsZero() || active == nil || active.snapshot == nil {
		return time.Time{}
	}
	for _, id := range m.order {
		if e := m.endpoints[id]; e != nil && e.machineGroup(id).ConnectionPending() {
			// Base the deadline on the last frame so another event cannot skip a
			// color change by waking the loop just after a blink boundary.
			interval := render.MachineConnectionBlinkInterval
			return m.sidebar.ConnectionBlinkTime.Truncate(interval).Add(interval)
		}
	}
	return time.Time{}
}

func (m *machineClient) deferUpgrade() {
	e := m.endpoints["local"]
	e.upgradePending = true
	e.upgradeRetryAt = time.Now().Add(initialRetryDelay)
}

func (m *machineClient) advance(now time.Time) {
	local := m.endpoints["local"]
	if local != nil && !local.upgradeRetryAt.IsZero() && !now.Before(local.upgradeRetryAt) {
		local.upgradeRetryAt = time.Time{}
		if local.connection != nil {
			m.checkUpgrade(local.attempt)
		}
	}
	m.traceProbeTimeout(now)
	m.expireCommandHints(now)
	if !m.noticeUntil.IsZero() && !now.Before(m.noticeUntil) {
		m.notice = ""
		m.machineToast = nil
		m.idleToast = ""
		m.lostInput = ""
		m.noticeUntil = time.Time{}
	}
	if m.pending != nil && !now.Before(m.pending.inputDeadline()) {
		m.pending.keys = nil
	}
	if m.pending != nil && !now.Before(m.pending.deadline) {
		e := m.endpoints[m.pending.id]
		if e.reason == "" && m.drag != nil && m.drag.started {
			m.notify("the space could not be moved: its machine is not ready")
		} else {
			m.notifySwitchFailure(e, "machine switch timed out")
		}
		m.drag = nil
		m.pending = nil
	}
	autoDisconnectAfter := m.autoDisconnectAfter()
	for id, e := range m.endpoints {
		if e.hold != nil && !now.Before(e.hold.expires) {
			m.holdDisconnected(e, true)
			if e.restarting { // later keys are lost too, and it is said
				e.beginHold()
				e.hold.restarted, e.hold.pane = true, -1
			}
		}
		if e.autoDisconnected {
			continue
		}
		if deadline := e.autoDisconnectDeadline(autoDisconnectAfter); id != "local" && !deadline.IsZero() && !now.Before(deadline) {
			m.autoDisconnect(id, autoDisconnectAfter)
			continue
		}
		if retry, notify := e.retry.due(now); retry {
			if notify {
				m.notify(e.profile.Label + ": " + e.reason)
			}
			m.start(id, nil)
		}
		if c := e.connection; c != nil && !c.remoteProbeAt.IsZero() && !now.Before(c.remoteProbeAt) {
			m.advanceRemoteProbe(id, c, now)
		}
	}

}

func (c *endpointConnection) resetRemoteProbe() {
	c.remoteProbePending = false
	c.inputStalledAt = time.Time{}
	c.probeSentAt.Store(0)
	c.remoteProbeAt = c.lastReceive().Add(remoteProbeInterval)
}

func (m *machineClient) advanceRemoteProbe(id string, c *endpointConnection, now time.Time) {
	var err error
	if c.remoteProbePending {
		sent := c.probeSentAt.Load()
		if sent == 0 {
			// A blocked writer can leave the probe behind pending input. Preserve
			// the queue even when the underlying SSH connection is still alive.
			progress := c.lastProgress()
			if deadline := progress.Add(remoteProbeTimeout); now.Before(deadline) {
				c.inputStalledAt = time.Time{}
				c.remoteProbeAt = deadline
			} else {
				c.inputStalledAt = progress
				c.remoteProbeAt = now.Add(remoteProbeInterval)
			}
			return
		}
		sentAt := time.Unix(0, sent)
		if c.lastReceive().After(sentAt) {
			c.resetRemoteProbe()
			return
		}
		if deadline := sentAt.Add(remoteProbeTimeout); now.Before(deadline) {
			c.remoteProbeAt = deadline
			return
		}
		err = fmt.Errorf("remote ikesu not responding for %s", remoteProbeTimeout)
	} else {
		if next := c.lastReceive().Add(remoteProbeInterval); now.Before(next) {
			c.remoteProbeAt = next
			return
		}
		// Workspace 0 is a read-only query that responds even without pane activity.
		c.probeSentAt.Store(0)
		err = c.enqueue(msg{Type: "oyagoi_check"})
		if err == nil {
			c.remoteProbePending = true
			c.remoteProbeAt = now.Add(remoteProbeTimeout)
			return
		}
	}
	// failAt retires the attempt, so the closed transport's queued EOF is ignored.
	m.failAt(id, err, now)
	m.showMachineFailure(m.endpoints[id], "")
}
