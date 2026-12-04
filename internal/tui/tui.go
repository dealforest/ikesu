package tui

import (
	"context"
	"errors"
	"fmt"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/childenv"
	"github.com/kazuph/ikesu/internal/claudeteam"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/dispatch"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/machine"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/platform"
	"github.com/kazuph/ikesu/internal/plugin"
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/runtime"
	"github.com/kazuph/ikesu/internal/session"
	"github.com/kazuph/ikesu/internal/status"
	"github.com/kazuph/ikesu/internal/weblink"
	"golang.org/x/term"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

var spinnerFrames = []string{"⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"}

const (
	drawMinInterval = 16 * time.Millisecond
	// The isolated working-cell clock records a 128ms median over repeated cycles.
	spinInterval   = 128 * time.Millisecond
	fossilExpiry   = 15 * time.Second
	copiedDuration = 2 * time.Second
	tickInterval   = 50 * time.Millisecond
	drainDelay     = 100 * time.Millisecond
)

const (
	// EnterSeq puts the terminal into the app modes.
	EnterSeq = "\x1b[?1049h" + // alternate screen
		"\x1b[?1000h\x1b[?1002h\x1b[?1003h\x1b[?1006h" + // SGR mouse + motion
		"\x1b[?1004h" + // focus reporting
		"\x1b[?2004h" // bracketed paste
	// MouseOffSeq disables mouse reporting before LeaveSeq so queued mouse
	// bytes can be flushed before the outer shell sees them (fix #6).
	MouseOffSeq = "\x1b[?1016l\x1b[?1006l\x1b[?1003l\x1b[?1002l\x1b[?1000l"
	// LeaveSeq restores the terminal.
	LeaveSeq = "\x1b]0;ikesu\x07" + "\x1b[?1004l" + "\x1b[?2004l" + "\x1b[?25h" + "\x1b[?1049l"
)

// KbdEnterSeq negotiates the host keyboard independently of the pane protocol.
func KbdEnterSeq() string {
	sequence := "\x1b[>7u"
	if os.Getenv("TMUX") != "" {
		return sequence + "\x1b[>4;2m"
	}
	if strings.EqualFold(os.Getenv("TERM_PROGRAM"), "WezTerm") || os.Getenv("WEZTERM_PANE") != "" {
		return sequence + "\x1b[>4;1m"
	}
	return sequence
}

// KbdLeaveSeq reverses only the additional host mode that was requested.
func KbdLeaveSeq() string {
	sequence := ""
	if os.Getenv("TMUX") != "" || strings.EqualFold(os.Getenv("TERM_PROGRAM"), "WezTerm") || os.Getenv("WEZTERM_PANE") != "" {
		sequence = "\x1b[>4;0m"
	}
	return sequence + "\x1b[<1u"
}

type menuKind int

const (
	menuPane menuKind = iota
	menuWorkspace
	menuMain
	menuTab
	menuWorktree
	menuMachineRemove
	menuMachineManage
	menuOyagoiUnset
	menuMove
)

// uiMenu is an open popup menu (TUI-owned state).
type uiMenu struct {
	unsetOyagoi   func()
	actions       []func() // menuMove: one action per item
	machines      []machine.Profile
	worktreePaths []string
	worktreeItems []api.WorktreeInfo
	m             render.Menu
	kind          menuKind
	pane          int // target pane (menuPane)
	link          string
	ws            int // target workspace (menuWorkspace, menuTab)
	wsID          int
	wsGeneration  string
	tab           int // target tab (menuTab)
	tabID         int // target tab id (menuTab), for actions resolved later
	// justOpened suppresses the release event from the same click that
	// opened the menu (the menu may clamp onto the pointer).
	justOpened bool
}

// uiDialog is an open confirmation dialog; input != nil turns the detail
// row into a single-line text field (run sees the entered value).
type uiDialog struct {
	onboarding     bool
	machineForm    bool
	back           func()
	replaceDefault bool
	changed        func()
	d              render.Dialog
	run            func(a *App) // confirm action
	cancel         func(a *App)
	input          *string // text-entry mode when non-nil
}

// sepDrag tracks a split-border ratio drag.
type sepDrag struct {
	grab int
	path []bool
	dir  layout.Direction
	area layout.Rect
	l    *layout.Layout
}

// selState is an in-progress mouse selection inside a pane, expressed in
// combined-buffer coordinates (scrollback + screen lines).
type selState struct {
	pane      int
	ax, ay    int // anchor
	hx, hy    int // head
	moved     bool
	inner     layout.Rect // pane inner rect at drag start
	viewTop   int
	fixedView bool // map pointer positions against the frame where the drag began
	autoDir   int
	autoAt    time.Time
}

// appJob runs fn on the app loop goroutine and signals completion.
type appJob struct {
	fn   func()
	done chan struct{}
}

// App is the whole TUI: model state, supervisor, input framing, and
// rendering. External inputs (the API server, a client socket) submit work
// through Do/PushInput/Resize so all state changes stay on the loop
// goroutine.
type App struct {
	panel             *sidebarPanelState // usage limits and sidebar plugins at the bottom of the left sidebar
	guardRoot         string             // ペインの guard の作業フォルダの置き場所（空なら状態のフォルダの直下）
	loopTiming        *loopTiming
	koiClock          render.KoiAnimation
	koiLocalActive    bool
	koiScene          render.KoiScene
	koiNext           time.Time
	koiInput          render.Input
	koiAnchor         render.Output
	clientVersion     string
	viewerOwner       *App
	viewerContext     *Viewer
	viewerActive      bool
	paintedPaneViews  map[int]render.PaneViewport
	tabSelectionSeq   uint64
	sizeInputOrder    uint64
	sizeViewer        *Viewer
	sizeViewers       []*Viewer
	sizeOwners        map[*model.Tab]ptySizeBasis
	deferResize       bool
	resizePending     bool
	drawViewers       func()
	tickViewers       func()
	visiblePane       func(int) bool
	sharedPaneSnaps   map[int]*render.PaneSnap
	snapshotSink      func(render.Input) error
	nativeMenu        render.NativeMenuSignal
	hostKbdFlags      int
	agentStateCounter uint64
	agentStates       map[int]string
	decisionAttention map[int]bool
	agentStateSeq     map[int]uint64
	pluginHost        func() *plugin.Engine
	pluginContext     func() plugin.Context
	st                *model.AppState
	sup               *runtime.Supervisor
	out               io.Writer
	fr                *input.Framer
	enc               *render.Encoder
	cwd               string
	machineCatalog    string
	machineRequest    func(string) error
	machinePost       func(func())
	machineContext    context.Context
	machineWorkers    *sync.WaitGroup
	clientMachines    bool

	input               chan []byte
	resizeCh            chan winsize
	jobs                chan appJob
	doneCh              chan struct{}
	processPollRequests chan bool
	processPollResults  chan []int
	processPollPermit   chan struct{}
	// claudeTeams tells a Claude lead waiting for input apart from one
	// whose teammates work; both keep the busy title (claude_team.go).
	claudeTeams     *claudeteam.Watcher
	claudeTeamRoots map[int]claudeTeamRoot

	navigator           *navigatorView
	resizeMode          bool
	workspaceNavigate   bool
	navigateHint        bool
	navigateSelected    int
	inputEOF            bool // input close means quit (local mode)
	windowBlurred       bool
	detacher            func(reason string) // server mode: detach the client
	sinkOn              func() bool         // nil = always draw
	quitHook            func()              // runs on the loop right before Run returns
	availHook           func(pid int)       // pane status changed; server flushes mail
	changeHook          func()              // persistent state changed; server coalesces saves
	upgradeHook         func([]api.UpgradeMachine) error
	restartHook         func() // main menu "Restart server…" (server mode only)
	snapshotHook        func(int) (string, error)
	standaloneRestart   bool
	sessionCwds         map[int]string // derived once from the pane snapshots of a session read
	jobsPanel           bool
	jobScroll           int
	jobRows             []render.JobRow
	mobileSwitcher      bool
	mobileScroll        int
	oyagoiWorkspace     int
	oyagoiCollapsed     bool
	oyagoiGeneration    string
	oyagoiForeignName   string
	oyagoiForeignOnline bool
	popupSel            *selState
	popupSelections     map[int]*selState
	popupCopies         map[int]*copyMode
	popupCopy           *copyMode
	popupAutoScroll     int
	restoreHook         func(dryRun bool) // main menu "Restore agents…"
	localRestore        bool
	localObservedStart  map[int]time.Time
	localAgyGroup       map[int]int
	localAgyPending     map[int]bool
	localAgySeen        map[int]localAgyScan
	localAgyResults     chan localAgyResult
	spaceClosedHook     func(ws session.Workspace, label, reason string) // whole space removed with its panes
	closedSpacesList    func() []ClosedSpace
	skipClosedRecord    bool // rollback of a space this app just created
	closedSpaceReopen   func(id string) (int, error)
	paneClosedHook      func(pid int)                                  // pane permanently removed; server cleans ledger
	postExecHook        func(cmd model.Command, prev *model.StateSnap) // after every state-changing command
	exitedHook          func(pid int)                                  // pane process exited; server emits pane.exited
	outHook             func(pid int)                                  // pane output changed; server emits pane.output_changed
	openLink            func(string) error
	clipboardHook       func(pid int, data string, transferred bool)
	worktreeHook        func(string, WorktreeOutcome, bool)
	configWarning       string
	configWarningBanner bool
	restoreWarnings     map[int]string
	warningsHook        func() []api.AgentSessionWarningInfo // restart confirm lists missing ids

	prefix                                   bool
	navKey                                   rune // prefix+<navKey> jumps to the toast target
	cm                                       *copyMode
	paneCopies                               map[int]*copyMode
	copyKeys                                 map[rune]bool // [keys] copy_mode bindings
	splitVKeys                               map[rune]bool // [keys] split_vertical bindings
	splitHKeys                               map[rune]bool // [keys] split_horizontal bindings
	renameKeys                               map[rune]bool
	editKeys                                 map[rune]bool
	historyBackKeys                          map[rune]bool
	historyForwardKeys                       map[rune]bool
	lastPane                                 int
	focusHistory                             []int
	focusHistoryAt                           int
	traversingHistory                        bool
	toastSequence                            uint64
	toast                                    *toastView
	toastRect                                layout.Rect
	menu                                     *uiMenu
	settings                                 *render.Settings
	settingsSection                          int
	configChanged                            func(config.Config)
	preferenceSave                           func(endpoint.ViewPreferences) error
	configEdit                               func(config.Edit, func(config.Config, error))
	prune                                    *PruneDialog
	pruneCancel                              context.CancelFunc
	dialog                                   *uiDialog
	sep                                      *sepDrag
	sel                                      *selState
	tabHits                                  []layout.Rect // last frame's tab strip hit areas
	editorFiles                              map[int]string
	tabScroll, tabScrollLeft, tabScrollRight int
	tabScrollManual                          bool
	tabViewWidth                             int
	tabViewWorkspace, tabViewActive          int
	tabLeftRect, tabRightRect                layout.Rect
	newTabRect                               layout.Rect // last frame's "+" button
	sb                                       *sbDrag     // scrollbar-gutter drag in progress
	fwd                                      int         // pane receiving forwarded mouse events during a drag
	fwdStrip                                 uv.KeyMod
	scroll                                   map[int]int
	scrollbarUntil                           map[int]time.Time
	sidebarHover                             bool
	rightSidebarHover                        bool
	trackers                                 map[int]*status.Tracker
	activity                                 *paneActivity
	blockerObservations                      map[int]blockerObservation
	reported                                 map[int]reportedPane                     // pane.report_agent overrides
	sessions                                 map[int]*AgentRecord                     // persisted agent-session record per pane (SPEC G3)
	fossils                                  map[int]*fossilWatch                     // last live-activity fingerprint per pane (15s expiry)
	visibleIdle                              map[int]time.Time                        // pane → when explicit visible-idle detection started
	jobSource                                func() ([]dispatch.Job, map[string]bool) // jobs + live-runner ids; server only
	jobDots                                  map[int][]render.JobDot                  // workspace index → dots (SPEC G2)
	workspaceTokenSource                     func(int) map[string]string
	paneMetadataSource                       func(int) api.PaneMetadataView
	metadataPending                          map[int]bool
	metadataExpirySource                     func(int) time.Time
	metadataDeadlines                        map[int]time.Time
	metadataNext                             time.Time
	metadataViews                            map[int]api.PaneMetadataView
	workspaceGit                             map[int]render.GitStatus
	workspacePreviews                        map[int]string
	previewCache                             map[int]workspacePreview
	workspaceNames                           map[int]string
	workspaceLabels                          map[int]workspaceDirectoryLabel
	worktreePending                          map[workspaceIdentity]int
	worktreeMutations                        int
	pruneRemoving                            os.FileInfo
	pruneJobCwds                             func() ([]string, error)
	handoffStarting                          bool
	worktreeScreenRequest                    uint64
	gitActivity                              *gitActivityState
	branchCache                              map[string]*branchCacheEntry
	gitAt                                    time.Time
	gitPending                               bool
	jobsAt                                   time.Time             // last job snapshot
	actionBar                                render.ActionBarRects // last frame's action bar hit areas
	legacySidebarControls                    bool
	sidebarMenuRight                         bool
	uiShowTab                                bool // [ui] show_tab_bar
	uiHideSingle                             bool // [ui] hide_tab_bar_when_single_tab
	inputSource                              platform.InputSource
	uiBorders                                bool // [ui] pane_borders
	serverUI                                 bool
	sidebarConfig                            config.Config
	panePalette                              *render.Palette
	sidebarGesture                           *sidebarGesture
	tabGesture                               *tabGesture
	dividerClicks                            [2]*sidebarDividerClick
	sidebarScroll                            int
	agentScroll                              int
	sidebarBar                               *sidebarScrollDrag
	cellW                                    int // host cell width in pixels (0 = unknown)
	cellH                                    int // host cell height in pixels (0 = unknown)
	cellExact                                bool
	screenXpixel, screenYpixel               int // host screen size in pixels (0 = unknown)
	hostPixelSupported                       bool
	hostPixelMouse                           bool
	mousePixel                               *uv.Mouse // original coordinates for the current host event
	help                                     *helpView
	readClipboardText                        func() (string, error)
	copied                                   string
	copiedAt                                 time.Time
	lastClick                                clickMark // last left press inside a normal pane body
	dblMenu                                  bool      // second same-cell down/up pending menu open
	spin                                     int
	lastDraw                                 time.Time
	lastSpawnError                           error
	dirty                                    bool
	quit                                     bool

	windowTitle        render.WindowTitleState
	windowTitleSession string
}

// setScreenPixels records this screen's latest pixel size (0 = unknown,
// never the previous value) and re-judges its orientation. It reports
// whether the orientation changed.
func (a *App) setScreenPixels(xp, yp int) bool {
	a.screenXpixel, a.screenYpixel = max(0, xp), max(0, yp)
	return a.judgeOrientation()
}

// turnScreen handles a pixel-only change: the cell grid is unchanged, but
// the orientation (and so the pane width and copy views) may flip.
func (a *App) turnScreen(xp, yp int) {
	sizes := a.copySizes()
	if a.setScreenPixels(xp, yp) {
		a.syncLayout()
		a.copyResizeAll(sizes)
		a.dirty = true
	}
}

func (a *App) judgeOrientation() bool {
	before := a.st.Portrait
	a.st.Portrait = model.PortraitScreen(a.st.Cols, a.st.Rows, a.screenXpixel, a.screenYpixel)
	return a.st.Portrait != before
}

func (a *App) applyResize(sz winsize) {
	if sz.Cols != a.st.Cols || sz.Rows != a.st.Rows {
		// Judge the new size first so the single resize lays out once.
		a.screenXpixel, a.screenYpixel = max(0, sz.Xpixel), max(0, sz.Ypixel)
		a.st.Portrait = model.PortraitScreen(sz.Cols, sz.Rows, a.screenXpixel, a.screenYpixel)
		_ = a.exec(model.CmdResize{Cols: sz.Cols, Rows: sz.Rows})
		a.enc.Reset()
	} else {
		a.turnScreen(sz.Xpixel, sz.Ypixel)
	}
	beforeW, beforeH := a.cellW, a.cellH
	a.resizeCellPixels(sz.Xpixel, sz.Ypixel)
	if a.cellW != beforeW || a.cellH != beforeH {
		a.syncLayout()
	}
	a.queryCellSize()
}

func (a *App) resizeCellPixels(xp, yp int) {
	a.cellExact = false
	a.SetCellPixels(xp, yp)
}

// SetCellPixels records the host terminal's pixel geometry so SGR 1016
// panes can be sent cell-center pixel coordinates (SPEC G6).
func (a *App) SetCellPixels(xp, yp int) {
	if a.st.Cols > 0 && xp > 0 {
		if width := xp / a.st.Cols; width > 0 {
			a.cellW = width
			a.cellExact = false
		}
	}
	if a.st.Rows > 0 && yp > 0 {
		if height := yp / a.st.Rows; height > 0 {
			a.cellH = height
			a.cellExact = false
		}
	}
}

// NewApp creates an App over existing state and supervisor. out is the
// display sink: the local terminal, or the server's attached client.
func NewApp(st *model.AppState, sup *runtime.Supervisor, out io.Writer, cwd string) *App {
	a := &App{
		loopTiming:          &loopTiming{},
		st:                  st,
		sup:                 sup,
		out:                 out,
		fr:                  &input.Framer{},
		enc:                 &render.Encoder{},
		cwd:                 cwd,
		input:               make(chan []byte, 256),
		resizeCh:            make(chan winsize, 8),
		jobs:                make(chan appJob),
		doneCh:              make(chan struct{}),
		processPollRequests: make(chan bool, 1),
		processPollResults:  make(chan []int, 1),
		processPollPermit:   make(chan struct{}, 1),
		claudeTeams:         claudeteam.NewWatcher(),
		claudeTeamRoots:     map[int]claudeTeamRoot{},
		scroll:              map[int]int{},
		trackers:            map[int]*status.Tracker{},
		reported:            map[int]reportedPane{},
		sessions:            map[int]*AgentRecord{},
		fossils:             map[int]*fossilWatch{},
		visibleIdle:         map[int]time.Time{},
		editorFiles:         map[int]string{},
		agentStates:         map[int]string{},
		agentStateSeq:       map[int]uint64{},
		fwd:                 -1,
		// Default bindings; SetKeybinds overlays the user's [keys] config.
		copyKeys:   config.Config{}.CopyKeys(),
		splitVKeys: config.Config{}.SplitVerticalKeys(),
		splitHKeys: config.Config{}.SplitHorizontalKeys(),
	}
	a.processPollPermit <- struct{}{}
	a.SetPaneKeybinds(config.Config{})
	return a
}

// SetKeybinds applies the [keys] config bindings (copy_mode, split_*).
func (a *App) SetKeybinds(copyKeys, splitV, splitH map[rune]bool) {
	a.copyKeys, a.splitVKeys, a.splitHKeys = copyKeys, splitV, splitH
}

// SetUIFlags applies the [ui] config flags and keeps them so a later
// session restore (which replaces the whole state) re-applies them too.
func (a *App) SetUIFlags(showTabBar, hideSingle, borders bool) {
	a.uiShowTab, a.uiHideSingle, a.uiBorders = showTabBar, hideSingle, borders
	a.applyUIFlags()
}

func (a *App) SetServerUI() { a.serverUI = true }

func (a *App) applyUIFlags() {
	a.st.ShowTabBar = a.uiShowTab
	a.st.HideTabBarWhenSingleTab = a.uiHideSingle
	a.st.PaneBorders = a.uiBorders
}

// State returns the application state. Callers must only touch it inside
// Do; it is exposed for the server package.
func (a *App) State() *model.AppState { return a.st }

// Supervisor returns the pane supervisor.
func (a *App) Supervisor() *runtime.Supervisor { return a.sup }

// SetDetacher registers the detach hook for prefix `q`. nil keeps `q`
// unbound (in-process mode).
func (a *App) SetDetacher(f func(reason string)) { a.detacher = f }

// SetSinkGate registers a predicate consulted before composing a frame.
// The server uses it to skip rendering while no client is attached.
func (a *App) SetSinkGate(f func() bool) { a.sinkOn = f }

// SetQuitHook registers a callback invoked on the loop just before Run
// returns (e.g. to send the client a final exit message).
func (a *App) SetQuitHook(f func()) { a.quitHook = f }

// SetAvailHook registers a callback invoked on the app loop whenever a
// pane's agent status changes (detection or report). The server uses it
// for event-driven mail delivery.
func (a *App) SetAvailHook(f func(pid int)) { a.availHook = f }

// SetPostExecHook registers a callback fired after every command with the
// pre-command state snapshot (domain events are derived from the diff).
func (a *App) SetPostExecHook(f func(cmd model.Command, prev *model.StateSnap)) {
	a.postExecHook = f
}

// SetExitedHook registers a callback fired when a pane process exits.
func (a *App) SetExitedHook(f func(pid int)) { a.exitedHook = f }

// SetOutputHook registers a callback fired when a pane's output changes.
func (a *App) SetOutputHook(f func(pid int)) { a.outHook = f }

func (a *App) SetClipboardHook(f func(pid int, data string, transferred bool)) { a.clipboardHook = f }

// SetScrollOffset pins a pane's display to offset_from_bottom lines into
// its scrollback (pane.scroll; 0 follows the live bottom). App loop only.
func (a *App) SetScrollOffset(pid, off int) {
	a.showPaneScrollbar(pid)
	if p := a.sup.Get(pid); p != nil {
		if mx := p.Snapshot().ScrollbackLen; off > mx {
			off = mx
		}
	}
	if off <= 0 {
		delete(a.scroll, pid)
	} else {
		a.scroll[pid] = off
	}
	a.dirty = true
}

// Done closes when the app loop has stopped.
func (a *App) Done() <-chan struct{} { return a.doneCh }

// Do runs fn on the app loop goroutine and blocks until it completes. It
// returns without running fn if the app has already stopped.
func (a *App) Do(fn func()) {
	if a.viewerOwner != nil {
		a.viewerOwner.Do(func() { a.viewerContext.with(a.viewerOwner, func(*App) { fn() }) })
		return
	}
	done := make(chan struct{})
	select {
	case a.jobs <- appJob{fn: fn, done: done}:
		select {
		case <-done:
		case <-a.doneCh:
		}
	case <-a.doneCh:
	}
}

// DoContext cancels work that has not started. Once started, it waits for
// completion so callers never mistake an applied mutation for cancellation.
func (a *App) DoContext(ctx context.Context, fn func()) bool {
	if a.viewerOwner != nil {
		return a.viewerOwner.DoContext(ctx, func() { a.viewerContext.with(a.viewerOwner, func(*App) { fn() }) })
	}
	var state atomic.Uint32
	done := make(chan struct{})
	job := appJob{done: done, fn: func() {
		if ctx.Err() != nil {
			state.CompareAndSwap(0, 2)
		}
		if state.CompareAndSwap(0, 1) {
			fn()
		}
	}}
	select {
	case a.jobs <- job:
	case <-ctx.Done():
		return false
	case <-a.doneCh:
		return false
	}
	select {
	case <-done:
		return state.Load() == 1
	case <-ctx.Done():
		if state.CompareAndSwap(0, 2) {
			return false
		}
		<-done
		return true
	case <-a.doneCh:
		return state.Load() == 1
	}
}

// DoWithProcessPollingPaused waits outside the app loop for the current
// process observation to finish before capturing live-handoff state.
func (a *App) DoWithProcessPollingPaused(fn func()) {
	select {
	case <-a.processPollPermit:
		defer func() { a.processPollPermit <- struct{}{} }()
		a.Do(fn)
	case <-a.doneCh:
	}
}

func (a *App) DoWithProcessPollingPausedContext(ctx context.Context, fn func()) bool {
	select {
	case <-a.processPollPermit:
		defer func() { a.processPollPermit <- struct{}{} }()
		return a.DoContext(ctx, fn)
	case <-ctx.Done():
		return false
	case <-a.doneCh:
		return false
	}
}

// PushInput feeds raw terminal input bytes to the framer.
func (a *App) PushInput(b []byte) {
	select {
	case a.input <- b:
	case <-a.doneCh:
	}
}

// CloseInput closes the input channel; in local mode that quits the app.
func (a *App) CloseInput() { close(a.input) }

// Resize records a new outer terminal size; xp/yp carry the host's
// pixel geometry for SGR 1016 cell-center conversion (0 when unknown).
func (a *App) Resize(cols, rows, xp, yp int) {
	select {
	case a.resizeCh <- winsize{Cols: cols, Rows: rows, Xpixel: xp, Ypixel: yp}:
	case <-a.doneCh:
	}
}

// Stop requests the event loop to exit.
func (a *App) Stop() {
	a.Do(func() { _ = a.exec(model.CmdQuit{}) })
}

// ExecCmd applies a model command and its effects. It must be called on
// the app loop goroutine (from inside Do) or before Run starts.
func (a *App) ExecCmd(cmd model.Command) error { return a.exec(cmd) }

// StartInitialPane spawns the shell for the workspace created by
// model.New, sized to its inner rect.
func (a *App) StartInitialPane() error {
	if len(a.st.Workspaces) == 0 {
		return nil
	}
	pid := a.st.Workspaces[0].Tabs[0].Layout.Focused()
	r := a.innerRect(pid)
	_, err := a.sup.Spawn(pid, a.cwd, r.W, r.H)
	if err == nil {
		a.sup.ResizeWithPixels(pid, r.W, r.H, a.cellW, a.cellH)
	}
	return err
}

// loopTiming is shared by viewer copies; only the app loop records completions.
type loopTiming struct {
	mu        sync.Mutex
	heartbeat time.Time
	completed uint64
	longest   time.Duration
}

func (t *loopTiming) advance(now time.Time) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if !t.heartbeat.IsZero() {
		elapsed := now.Sub(t.heartbeat)
		if elapsed >= LoopStallThreshold {
			t.completed++
			if elapsed > t.longest {
				t.longest = elapsed
			}
		}
	}
	t.heartbeat = now
}

// LoopStallThreshold is the duration chosen for reporting a stalled app loop.
const LoopStallThreshold = 2 * time.Second

// LoopHeartbeatInterval is the existing event-loop tick cadence.
const LoopHeartbeatInterval = tickInterval

// LoopTiming reports the last loop start and completed stalls without waiting
// for the app loop. Current stalls can be calculated from the returned start.
func (a *App) LoopTiming() (time.Time, uint64, time.Duration) {
	if a.loopTiming == nil {
		return time.Time{}, 0, 0
	}
	a.loopTiming.mu.Lock()
	defer a.loopTiming.mu.Unlock()
	return a.loopTiming.heartbeat, a.loopTiming.completed, a.loopTiming.longest
}

// Run executes the event loop until quit. It returns after the model
// signals EffQuit (last pane closed, quit dialog, or API stop).
func (a *App) Run() {
	if a.loopTiming == nil {
		a.loopTiming = &loopTiming{}
	}
	defer func() { _ = a.inputSource.Prefix(false, false) }()
	defer a.removeEditorFiles()
	defer close(a.doneCh)
	defer func() {
		if a.pruneCancel != nil {
			a.pruneCancel()
		}
	}()
	a.startSidebarPanel(a.doneCh)
	defer a.closeGitActivity()
	defer a.pruneBranchCache(nil)
	processCtx, cancelProcessPoll := context.WithCancel(context.Background())
	processDone := make(chan struct{})
	go func() {
		defer close(processDone)
		for {
			select {
			case <-processCtx.Done():
				return
			case refreshClaudeTeams := <-a.processPollRequests:
				select {
				case <-a.processPollPermit:
				case <-processCtx.Done():
					return
				}
				changed := a.sup.PollPendingProcesses(time.Now())
				a.processPollPermit <- struct{}{}
				if refreshClaudeTeams {
					changed = append(changed, a.claudeTeams.Refresh(time.Now())...)
				}
				select {
				case a.processPollResults <- changed:
				case <-processCtx.Done():
					return
				}
			}
		}
	}()
	defer func() { cancelProcessPoll(); <-processDone }()
	tick := time.NewTicker(tickInterval)
	defer tick.Stop()
	spin := time.NewTicker(spinInterval)
	defer spin.Stop()
	var flush <-chan time.Time
	var flushTimer *time.Timer
	var drawTimer *time.Timer
	var drawReady <-chan time.Time
	defer func() {
		if drawTimer != nil {
			drawTimer.Stop()
		}
	}()
	defer func() {
		if flushTimer != nil {
			flushTimer.Stop()
		}
	}()

	var koiTimer *time.Timer
	defer func() {
		if koiTimer != nil {
			koiTimer.Stop()
		}
	}()
	a.dirty = true
	for !a.quit {
		a.loopTiming.advance(time.Now())
		var koiReady <-chan time.Time
		if a.snapshotSink == nil && a.drawViewers == nil && !a.windowBlurred && !a.koiNext.IsZero() && drawReady == nil {
			remaining := max(time.Duration(0), time.Until(a.koiNext))
			if koiTimer == nil {
				koiTimer = time.NewTimer(remaining)
			} else {
				koiTimer.Reset(remaining)
			}
			koiReady = koiTimer.C
		} else if koiTimer != nil {
			koiTimer.Stop()
		}

		select {
		case b, ok := <-a.input:
			if !ok {
				a.input = nil
				if a.inputEOF {
					_ = a.exec(model.CmdQuit{})
				}
				continue
			}
			events := a.fr.Push(b)
			for queued := len(a.input); queued > 0; queued-- {
				events = append(events, a.fr.Push(<-a.input)...)
			}
			a.dispatchInputEvents(events, func(ev input.Event) { a.resizeInput(ev, func() { a.onInput(ev) }) })
			if a.fr.Pending() {
				if flushTimer == nil {
					flushTimer = time.NewTimer(time.Duration(a.fr.TimeoutMs()) * time.Millisecond)
					flush = flushTimer.C
				} else {
					flushTimer.Reset(time.Duration(a.fr.TimeoutMs()) * time.Millisecond)
					flush = flushTimer.C
				}
			} else if flushTimer != nil {
				flushTimer.Stop()
				flush = nil
			}
		case <-flush:
			for _, ev := range a.fr.FlushTimeout() {
				a.onInput(ev)
			}
			if a.fr.Pending() {
				flushTimer.Reset(time.Duration(a.fr.TimeoutMs()) * time.Millisecond)
			} else {
				flush = nil
			}
		case j := <-a.jobs:
			j.fn()
			close(j.done)
		case ev := <-a.sup.Events():
			a.onRuntimeEvent(ev)
		case changed := <-a.processPollResults:
			for _, pid := range changed {
				a.invalidateDetection(pid)
			}
		case sz := <-a.resizeCh:
			a.applyResize(sz)
		case <-drawReady:
			drawReady = nil
		case <-koiReady:
			a.onKoiDeadline(time.Now())
		case <-tick.C:
			a.onTick()
		case <-spin.C:
			a.spin++
			if a.anyWorking() {
				a.dirty = true
			}
		}
		if a.quit {
			break
		}
		if a.dirty {
			remaining := a.redrawDelay(time.Now())
			if remaining <= 0 {
				if drawTimer != nil {
					drawTimer.Stop()
				}
				drawReady = nil
				a.draw()
			} else {
				if drawTimer == nil {
					drawTimer = time.NewTimer(remaining)
				} else {
					drawTimer.Reset(remaining)
				}
				drawReady = drawTimer.C
			}
		}
	}
	cancelProcessPoll()
	<-processDone
	if a.quitHook != nil {
		a.quitHook()
	}
}

// Run starts the TUI on the local terminal and blocks until quit. Returns
// an exit code.
var ErrStandaloneRestart = errors.New("standalone restart requested")

func Run(in *os.File, out *os.File, versions ...string) (int, error) {
	childenv.ScrubProcess()
	cwd, err := os.Getwd()
	if err != nil {
		cwd = os.Getenv("HOME")
	}
	old, err := term.MakeRaw(int(in.Fd()))
	if err != nil {
		return 1, fmt.Errorf("raw mode: %w", err)
	}
	restored := false
	restore := func() {
		if !restored {
			_ = term.Restore(int(in.Fd()), old)
			restored = true
		}
	}
	defer restore()

	ws, err := GetWinsize(in)
	if err != nil {
		return 1, err
	}
	if _, err := out.WriteString(EnterSeq + KbdEnterSeq()); err != nil {
		return 1, err
	}
	leave := func() {
		// Fix #6: stop mouse reporting first, flush queued input so the
		// outer shell never sees leftover mouse bytes, then restore modes.
		_, _ = out.WriteString(MouseOffSeq)
		_ = platform.FlushInput(int(in.Fd()))
		_ = DrainInput(in, drainDelay)
		_, _ = out.WriteString(KbdLeaveSeq() + LeaveSeq)
		restore()
	}
	defer leave()

	st := model.New(cwd, ws.Cols, ws.Rows)
	sup := runtime.NewSupervisor()
	if len(versions) > 0 {
		sup.SetGraphicsVersion(versions[0])
	}
	a := NewApp(st, sup, out, cwd)
	if os.Getenv("SSH_CONNECTION") == "" && os.Getenv("SSH_CLIENT") == "" && os.Getenv("SSH_TTY") == "" {
		a.openLink = weblink.Open
	}
	// The optional second startup value is the outer terminal session name.
	if len(versions) > 1 {
		a.windowTitleSession = versions[1]
	}
	if len(versions) > 0 {
		a.clientVersion = versions[0]
	}
	defer func() { _, _ = out.Write(a.enc.RestoreCursor()) }()
	if len(versions) > 0 {
		var engine *plugin.Engine
		a.SetPluginHost(func() *plugin.Engine {
			if engine == nil {
				bin, _ := os.Executable()
				engine = &plugin.Engine{Store: plugin.DefaultStore(versions[0]), BinPath: bin}
			}
			return engine
		}, nil)
	}
	a.BeginHostMouse(ws.Xpixel, ws.Ypixel)
	a.inputEOF = true
	a.SetDetacher(func(string) { _ = a.exec(model.CmdQuit{}) })
	a.SetRestartHook(func() { a.standaloneRestart = true; _ = a.exec(model.CmdQuit{}) })
	a.SetRestoreHook(a.restoreLocalAgents)
	a.localRestore = true
	// --no-session の単体起動は、本番の default と guard の作業フォルダを取り合わないよう、別のフォルダを使う（Issue #67）。
	if a.guardRoot == "" {
		a.guardRoot = filepath.Join(api.StateDir(), "no-session")
	}
	if cfg, err := config.Load(); err == nil {
		a.SetUIFlags(cfg.ShowTabBar(), cfg.HideTabBarWhenSingleTab(), cfg.PaneBorders())
		a.SetSidebarConfig(cfg, true)
		a.SetKeybinds(cfg.CopyKeys(), cfg.SplitVerticalKeys(), cfg.SplitHorizontalKeys())
		a.SetPaneKeybinds(cfg)
	} else {
		a.setStartupConfigWarning([]string{err.Error()})
	}

	if err := a.configureStandalonePreferences(); err != nil {
		return 1, err
	}
	if err := a.StartInitialPane(); err != nil {
		return 1, fmt.Errorf("spawn pane: %w", err)
	}

	a.StartOnboarding()

	go readInput(in, a.input)
	winch := make(chan os.Signal, 4)
	signal.Notify(winch, syscall.SIGWINCH)
	defer signal.Stop(winch)
	go func() {
		for range winch {
			if sz, err := GetWinsize(in); err == nil {
				a.Resize(sz.Cols, sz.Rows, sz.Xpixel, sz.Ypixel)
			}
		}
	}()

	a.Run()
	sup.KillAll()
	if a.standaloneRestart {
		return 0, ErrStandaloneRestart
	}
	return 0, nil
}

// onInput routes a framed input event. Unknown fragments are dropped —
// never forwarded to a pane (fix #3).

// FossilExpiry shares the existing status afterglow lifetime with client decoration.
func FossilExpiry() time.Duration { return fossilExpiry }
