// Package server runs the ikesu background server: it owns the PTY
// supervisor, the model/application state, rendering, the API socket
// (ikesu.sock), and the client attach socket (ikesu-client.sock). The server
// outlives clients so panes keep running across attach/detach.
package server

import (
	"bufio"
	"context"
	"crypto/rand"
	"fmt"
	"github.com/kazuph/ikesu/internal/benchstage"
	"github.com/kazuph/ikesu/internal/childenv"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/sys/unix"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/dispatch"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/filewatch"
	"github.com/kazuph/ikesu/internal/guard"
	"github.com/kazuph/ikesu/internal/latency"
	"github.com/kazuph/ikesu/internal/machinestat"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/plugin"
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/retained"
	"github.com/kazuph/ikesu/internal/runtime"
	"github.com/kazuph/ikesu/internal/tui"
)

// clientMsg is one JSON line on ikesu-client.sock in either direction.
//
// Server→client: {"type":"output","data":"<base64 ANSI>"}|
//
//	{"type":"detached","reason":"..."}|{"type":"exit"}
//
// Client→server: {"type":"hello","cols":N,"rows":M}|
//
//	{"type":"input","data":"<base64>"}|{"type":"resize","cols":N,"rows":M}
type clientMsg struct {
	RunawayAlerts         []endpoint.RunawayAlert              `json:"runaway_alerts,omitempty"`
	MachineResources      *machinestat.Report                  `json:"machine_resources,omitempty"`
	WantResources         *bool                                `json:"want_resources,omitempty"`
	RunawayAction         *endpoint.RunawayAction              `json:"runaway_action,omitempty"`
	PruneRequest          uint64                               `json:"prune_request,omitempty"`
	PruneScan             *endpoint.PruneScanResult            `json:"prune_scan,omitempty"`
	PruneExec             *endpoint.PruneExecRequest           `json:"prune_exec,omitempty"`
	PruneResult           *endpoint.PruneExecResult            `json:"prune_result,omitempty"`
	PruneError            string                               `json:"prune_error,omitempty"`
	IdleRequest           uint64                               `json:"idle_request,omitempty"`
	IdlePanes             *endpoint.IdlePanes                  `json:"idle_panes,omitempty"`
	IdleDelete            *endpoint.IdleDelete                 `json:"idle_delete,omitempty"`
	IdleDeleteResult      *endpoint.IdleDeleteResult           `json:"idle_delete_result,omitempty"`
	Selection             *endpoint.ViewSelection              `json:"selection,omitempty"`
	ClientView            *api.ClientView                      `json:"client_view,omitempty"`
	Terminal              *endpoint.Terminal                   `json:"terminal,omitempty"`
	GraphicsFileTransport string                               `json:"graphics_file_transport,omitempty"`
	GraphicsFile          *endpoint.GraphicsFile               `json:"graphics_file,omitempty"`
	GraphicsTransmission  *endpoint.GraphicsTransmission       `json:"graphics_transmission,omitempty"`
	GraphicsResult        *endpoint.GraphicsTransmissionResult `json:"graphics_result,omitempty"`
	InputSequence         uint64                               `json:"input_sequence,omitempty"`
	InputClient           string                               `json:"input_client,omitempty"`
	ProcessedInput        uint64                               `json:"processed_input,omitempty"`
	EndPrefix             bool                                 `json:"end_prefix,omitempty"`
	InputHeld             bool                                 `json:"input_held,omitempty"`
	TargetPane            int                                  `json:"target_pane,omitempty"` // a held key goes to this pane or nowhere
	Notification          *endpoint.Notification               `json:"notification,omitempty"`
	endpoint.Peer
	Available           int                          `json:"available_generation,omitempty"`
	Type                string                       `json:"type"`
	Kind                string                       `json:"kind,omitempty"`
	Data                string                       `json:"data,omitempty"`
	SidebarJobs         *bool                        `json:"sidebar_jobs,omitempty"`
	Cols                int                          `json:"cols,omitempty"`
	Rows                int                          `json:"rows,omitempty"`
	Xpixel              int                          `json:"xpixel,omitempty"`
	Ypixel              int                          `json:"ypixel,omitempty"`
	Reason              string                       `json:"reason,omitempty"`
	Rendered            *render.Output               `json:"rendered,omitempty"`
	RequestAck          bool                         `json:"request_ack,omitempty"`
	FocusEpoch          uint64                       `json:"focus_epoch,omitempty"`
	Config              *config.Config               `json:"config,omitempty"`
	ConfigWarning       string                       `json:"config_warning,omitempty"`
	Preferences         *endpoint.ViewPreferences    `json:"preferences,omitempty"`
	ConfigEdit          *config.Edit                 `json:"config_edit,omitempty"`
	ConfigID            uint64                       `json:"config_id,omitempty"`
	Visible             *bool                        `json:"visible,omitempty"`
	Workspace           int                          `json:"workspace,omitempty"`
	WorkspaceGeneration string                       `json:"workspace_generation,omitempty"`
	OyagoiLabel         string                       `json:"oyagoi_label,omitempty"`
	OyagoiOnline        bool                         `json:"oyagoi_online,omitempty"`
	OyagoiCollapsed     bool                         `json:"oyagoi_collapsed,omitempty"`
	OyagoiExists        *bool                        `json:"oyagoi_exists,omitempty"`
	MenuX               int                          `json:"menu_x,omitempty"`
	MenuY               int                          `json:"menu_y,omitempty"`
	Decisions           *endpoint.DecisionProjection `json:"decisions,omitempty"`
	DecisionAnswer      *api.DecisionAnswerParams    `json:"decision_answer,omitempty"`
	MachineAction       string                       `json:"machine_action,omitempty"`
	Section             *string                      `json:"section,omitempty"`
	PanelKey            *string                      `json:"panel_key,omitempty"`
	ViewAction          string                       `json:"view_action,omitempty"`
	ActionIndex         int                          `json:"action_index,omitempty"`
	CommandHeld         *bool                        `json:"command_held,omitempty"`
}

// Server is one running session.
type Server struct {
	savingHandoffTimes  atomic.Bool
	runaway             runawayState
	resources           resourceState
	stall               stallMonitor
	receiptClock        graphicsReceiptClock
	trace               *latency.Trace
	graphicsFiles       graphicsFileHub
	graphicsStreamOwner atomic.Uint64
	handoffMu           sync.Mutex
	inputOrder          map[string]uint64 // app loop; last key processed per display client (InputOrderMethod)
	pendingClipboard    []clipboardTransfer
	handedOff           bool
	decisions           decisionHub
	spaceGrants         []storedSpaceGrant
	guardPaneEntered    map[string]time.Time
	guardBridgeMu       sync.Mutex
	// guardJobSessions は、job の command が走るセッション（番号は監視役の pid）ごとの、頼んだ
	// guard の効いたペイン（無ければ 0）。job の中から頼まれた job・回答も、同じペインのものとして
	// 扱うため（BUG-1・BUG-2）。job の行が終わっても、セッションに生きたプロセスが残る間は覚える。
	guardJobMu         sync.Mutex
	guardJobSessions   map[int]guardJobSession
	guardJobsRecovered bool
	guardBridgeEnsures map[int]guardBridgeProcess
	guardSelf          processIdentity // this server; under guardBridgeMu
	guardBridges       map[int]guardBridgeProcess
	// Ikesu.app の署名の確かめ方と、ほかのマシンへの承認の引換券（guard_desktop.go）。
	guardDesktopVerify func(pid int) bool // 試験用。nil なら verifyDesktopApp。
	guardTickets       map[string]guardTicket
	// guardApproverDir は、署名つきの承認の状態のフォルダ（空なら api.StateDir()/guard-approver）。
	guardApproverDir    string
	browser             browserHub
	screenPrompts       screenPromptHub
	plugins             *plugin.Engine
	pluginEvents        []plugin.Installed
	pluginEventsMu      sync.RWMutex
	pluginRegistryMu    sync.Mutex
	pluginOperationsMu  sync.Mutex
	pluginWatcher       *filewatch.Watcher
	pluginWatchPaths    []string
	pluginRefresh       chan struct{}
	pluginRefreshDone   chan struct{}
	pluginStop          chan struct{}
	pluginIndex         map[string][]plugin.Installed
	pluginQueueMu       sync.Mutex
	pluginQueue         []pluginEventWork
	pluginWake          chan struct{}
	pluginWorkerDone    chan struct{}
	pluginWorkerPaused  bool
	pluginWorkerBusy    bool
	pluginWorkerClosing bool
	pluginWorkerState   chan struct{}
	pluginPanes         map[int]pluginPaneOwner
	agentLaunches       map[int]*agentLaunch
	closing             atomic.Uint32 // 1: exit, 2: restart; prevents a reconnect entering the retiring server
	inputHandoffFrozen  bool          // app-loop-owned admission barrier
	workspaceMetadata   map[int]map[string]*workspaceMetadata
	paneMetadata        map[int]*paneMetadata
	reportSources       map[int]string
	session             string
	dir                 string
	closedSpaces        closedSpaceStore
	version             string
	executable          string
	generation          string
	originalExecutable  string
	endpointPeer        endpoint.Peer
	cwd                 string // cwd the session was started from
	configPath          string // absolute path read when this server started

	lock     *os.File
	apiLn    net.Listener
	clientLn net.Listener

	app *tui.App
	sup *runtime.Supervisor

	mu               sync.Mutex
	client           *clientConn // last-interacted client, used for targeted terminal notifications
	agentAttachWG    sync.WaitGroup
	agentControllers map[int]*clientConn
	clients          map[*clientConn]bool
	lastUse          uint64

	closedPumps []<-chan struct{} // guarded by mu; pumps of clients closed on the app loop
	apiWG       sync.WaitGroup    // in-flight API connections (drained on shutdown)
	apiAdmitMu  sync.Mutex        // orders apiWG.Add in apiLoop before cleanup's Wait
	apiDraining bool              // guarded by apiAdmitMu; cleanup waits, apiLoop admits nothing
	// handoffReplied is made on the app loop when a live handoff commits and
	// closed once its ok reply is written; cleanup waits for it.
	handoffReplied   chan struct{}
	handoffReplyOnce sync.Once
	cleanupMu        sync.Mutex
	cleanupQueue     []func()
	cleanupRunning   bool

	// durable mailbox / jobs
	dbOnce             sync.Once
	store              *dispatch.Store
	uncheckedFrom      atomic.Int64 // see markUncheckedPanes; 0 for none
	highestPane        atomic.Int64 // of the numbers that the database had, see usedPaneNumbers
	startingMu         sync.Mutex   // held while a database is checked
	startingPanes      int          // by startingMu; see keepDatabaseClosed
	savedPanes         map[int]bool // by startingMu; see expectSavedPanes
	olderPanes         map[int]bool // by ledgerMu: numbers from there on that the database had
	mailCh             chan mailWrite
	mailWG             sync.WaitGroup
	mailQueryMu        sync.Mutex
	mailQueryWG        sync.WaitGroup
	mailQueryPending   map[int]mailQueryTarget
	mailQueryOrder     []mailQueryRequest
	mailInvalidPending map[string]struct{}
	mailSweepPending   bool
	mailQueryRunning   bool
	mailQueryClosed    bool

	mailMu          sync.Mutex
	mailDelivery    sync.RWMutex // fence PTY write + acknowledgement before handoff
	mailAwaitingAck []mailWrite  // written to PTY; retry only these exact IDs
	// mailUnacked holds writes the PTY writer accepted whose acknowledgement
	// has not started (mailMu). mailHandedOff (under mailDelivery) marks that a
	// committed live handoff gave them to the importer, which acknowledges
	// them once they are written there; this server then never does.
	mailUnacked     map[*unackedMailWrite]struct{}
	mailHandedOff   bool
	mailInFlight    map[int64]bool  // regular message ids staged for PTY write
	jobInFlight     map[string]bool // job-mail batch keys staged for PTY write
	mailDeferred    map[int]mailDeferredPane
	mailDeferredSeq uint64
	mailEpoch       map[int]uint64 // per-pane delivery and inbox changes invalidate snapshots
	mailSendPending map[int64]*bool

	jobProcs jobProcsT // local job numbering and cancellation monitors
	jobCache jobCache

	// notifications (SPEC G4)
	cfgError            string
	cfg                 config.Config
	lastStatus          map[int]string               // last seen status key per pane
	notifyLast          map[int]map[string]time.Time // pane → kind → last shown
	lastAttention       time.Time                    // last needs_attention anywhere
	lastAPINotification time.Time                    // last successfully shown explicit notification
	// apiNotificationInFlight reserves the rate limit while notification.show
	// writes to the client outside the app loop.
	apiNotificationInFlight atomic.Bool

	// session persistence & restart (SPEC G3/G5)
	ledgerMu       sync.Mutex
	ledgerRowsMap  map[int]dispatch.PaneSession
	ledgerVersion  map[int]uint64
	ledgerQueue    []ledgerWrite
	ledgerRunning  bool
	ledgerIdle     chan struct{}
	ledgerWG       sync.WaitGroup
	ledgerCancel   context.CancelFunc
	ledgerGiveUpAt time.Time
	// mailAckWG counts completeMailWrite goroutines (they open the session's
	// database after the PTY write ends). Shutdown waits for it, bounded,
	// before closing the store (closeStoreAfterMailAcks).
	mailAckWG     sync.WaitGroup
	saveMu        sync.Mutex
	saveTimer     *time.Timer // pending coalesced session.json write
	saveRunning   bool        // guarded by saveMu
	savePending   bool        // guarded by saveMu
	saveWriteMu   sync.Mutex
	saveSequence  uint64 // assigned only on the app loop
	savedSequence uint64 // guarded by saveWriteMu
	saveClosed    bool   // guarded by saveWriteMu
	// saveBlocked keeps a session.json that failed to load and could not be
	// moved aside from being overwritten; guarded by saveWriteMu.
	saveBlocked bool
	restarting  bool // set on the app loop; cleanup respawns a server

	// observedStart remembers the process start an observed session id
	// was recorded for, so the same process is never re-observed.
	observedStart    map[int]time.Time
	agyObservedGroup map[int]int
	agyScans         map[int]agyScanEntry

	// domain event bus (SPEC G1 events): journal replay + live push
	evMu      sync.Mutex
	journal   []api.EventEnvelope
	subs      map[*eventSub]bool
	waiters   []*eventWaiter
	outEmit   map[int]*outputEmit // pane output emit throttle
	lastAgent map[int]string      // last detected agent id per pane
}

// clientWriteTimeout bounds how long a frame write to the attached client
// may block. A client that stops reading (suspended over ssh, Ctrl-Z)
// must not stall the app loop — and with it the API — so after the
// deadline the connection is dropped.
var clientWriteTimeout = 5 * time.Second

// clientConn is one attached display client.
type clientConn struct {
	runawayCapable bool
	pruneMu        sync.Mutex
	pruneScan      *displayPruneScan
	pruneExecuting bool
	clientView     *api.ClientView // guarded by Server.mu
	terminal       *endpoint.Terminal
	directGraphics bool
	directDisabled bool
	graphics       *graphicsFlow
	configEditor   func(config.Edit, func(config.Config, error))
	viewer         *tui.Viewer
	inputClient    string // display client identity for InputOrderMethod; "" without it
	available      int
	holdsInput     bool          // the display answers "input_hold"
	heldAnswer     chan struct{} // app loop; tells the waiting handoff
	unanswered     int           // app loop; an answer to an earlier handoff does not count
	inputHeld      bool          // app loop; every key before the answer was handled
	heldRefused    bool          // app loop; no more held keys: a line with a hole is worse than none
	conn           net.Conn
	wmu            sync.Mutex
	id             int
	lastUse        uint64
	once           sync.Once
	render         chan clientWrite
	control        chan clientWrite
	done           chan struct{}
	closed         bool
	qmu            sync.Mutex
	queue          []queuedSend
	qclosed        bool
	qwake          chan struct{}
	pumpDone       chan struct{}
	onWriteFail    func(*clientConn)
	failOnce       sync.Once
	lastProgress   time.Time // guarded by qmu; last time a write finished or the queue became non-empty
	qbytes         int       // guarded by qmu
	qfailed        bool
	qwriting       bool // the head has been taken by the send pump
}

var clientSequence atomic.Int64

// queuedSend is one message waiting in a connection's ordered send queue.
// reply is nil for post (fire and forget); done, when set, runs on the pump
// goroutine after the write finished. size counts toward clientQueueLimit.
type queuedSend struct {
	m     clientMsg
	reply chan error
	done  func(error)
	size  int
}

func (c *clientConn) startWriter() {
	c.once.Do(func() {
		if c.id == 0 {
			c.id = int(clientSequence.Add(1))
		}
		c.render = make(chan clientWrite, 1)
		c.control = make(chan clientWrite, 1)
		c.done = make(chan struct{})
		c.qwake = make(chan struct{}, 1)
		c.pumpDone = make(chan struct{})
		go runClientWriter(c.conn, c.id, c.render, c.control, c.done)
		go c.runSendPump()
	})
}

func (c *clientConn) wakePump() {
	select {
	case c.qwake <- struct{}{}:
	default:
	}
}

// fail marks the connection as broken: queued messages are discarded, the
// socket is closed, and onWriteFail runs once, outside the caller's goroutine.
func (c *clientConn) fail() {
	c.failOnce.Do(func() {
		c.qmu.Lock()
		c.qfailed = true
		c.qmu.Unlock()
		c.wakePump()
		if c.conn != nil {
			_ = c.conn.Close()
		}
		if c.onWriteFail != nil {
			go c.onWriteFail(c)
		}
	})
}

// stalled reports whether messages are waiting but no write finished or
// started for longer than the write deadline. A client that reads, however
// slowly, keeps making progress and is not detached by time alone. Caller
// holds qmu.
func (c *clientConn) stalled() bool {
	return len(c.queue) > 0 && time.Since(c.lastProgress) > clientWriteTimeout
}

// clientQueueLimit caps the bytes queued for one client. It is the same value
// as ptyInputLimit in internal/runtime (decided by the owner on 2026-11-09).
const clientQueueLimit = 8 << 20

func queuedSize(m clientMsg) int {
	size := len(m.Data) + len(m.Reason) + len(m.Type) + 64
	if a := m.RunawayAction; a != nil {
		size += 64 + 6*(len(a.ID)+len(a.Kind))
	}
	if r := m.MachineResources; r != nil {
		size += 256 + 128*len(r.GPUs)
		for _, line := range r.Script {
			size += 16 + 6*len(line)
		}
	}
	for _, a := range m.RunawayAlerts {
		// Count fixed JSON keys and scalars plus the worst-case JSON
		// escaping of the strings. Do not serialize on the app loop.
		size += 512 + 6*(len(a.Machine)+len(a.ID)+len(a.SpaceName)+len(a.Name)+len(a.Command)+len(a.StopDisabledReason))
	}
	return size
}

func (c *clientConn) enqueue(item queuedSend) error {
	c.startWriter()
	c.qmu.Lock()
	if c.qclosed || c.qfailed {
		c.qmu.Unlock()
		return net.ErrClosed
	}
	item.size = queuedSize(item.m)
	if item.m.Type == endpoint.RunawayAlerts && item.reply == nil && item.done == nil {
		first := 0
		if c.qwriting {
			first = 1
		}
		for i := len(c.queue) - 1; i >= first; i-- {
			old := c.queue[i]
			if old.m.Type == endpoint.RunawayAlerts && old.reply == nil && old.done == nil {
				c.qbytes -= old.size
				copy(c.queue[i:], c.queue[i+1:])
				c.queue[len(c.queue)-1] = queuedSend{}
				c.queue = c.queue[:len(c.queue)-1]
				break
			}
		}
	}
	if c.stalled() || c.qbytes+item.size > clientQueueLimit {
		c.qmu.Unlock()
		c.fail()
		return net.ErrClosed
	}
	if len(c.queue) == 0 {
		c.lastProgress = time.Now()
	}
	c.qbytes += item.size
	c.queue = append(c.queue, item)
	c.qmu.Unlock()
	c.wakePump()
	return nil
}

// runSendPump hands queued messages to the writer one at a time, in order.
// It is the only goroutine that waits for a write, so callers on the app loop
// never do. The message being written stays at the head of the queue until it
// is done. After the queue is closed it
// flushes what is left and stops the writer.
func (c *clientConn) runSendPump() {
	defer close(c.pumpDone)
	for {
		c.qmu.Lock()
		if len(c.queue) == 0 {
			if c.qclosed {
				c.qmu.Unlock()
				close(c.control)
				<-c.done
				return
			}
			c.qmu.Unlock()
			<-c.qwake
			continue
		}
		item := c.queue[0]
		c.qwriting = true
		failed := c.qfailed
		c.qmu.Unlock()
		var err error
		if failed {
			err = net.ErrClosed
		} else {
			err = c.writeNow(item.m)
		}
		c.qmu.Lock()
		c.queue[0] = queuedSend{}
		c.queue = c.queue[1:]
		c.qwriting = false
		c.qbytes -= item.size
		c.lastProgress = time.Now()
		c.qmu.Unlock()
		if err != nil {
			c.fail()
		}
		if item.done != nil {
			item.done(err)
		}
		if item.reply != nil {
			item.reply <- err
		}
	}
}

func (c *clientConn) writeNow(m clientMsg) error {
	defer benchstage.Span("server.send")()
	request := clientWrite{message: m, reply: make(chan clientWriteResult, 1)}
	queue := c.control
	if m.Type == "output" {
		queue = c.render
	}
	select {
	case queue <- request:
	case <-c.done:
		return net.ErrClosed
	}
	select {
	case result := <-request.reply:
		return result.err
	case <-c.done:
		select {
		case result := <-request.reply:
			return result.err
		default:
			return net.ErrClosed
		}
	}
}

// send queues m behind earlier post/send messages and waits for its write.
// Use it only outside the app loop: one client that stops reading blocks it
// for up to clientWriteTimeout.
func (c *clientConn) send(m clientMsg) error {
	reply := make(chan error, 1)
	if err := c.enqueue(queuedSend{m: m, reply: reply}); err != nil {
		return err
	}
	return <-reply
}

// post queues m and returns at once; the order matches send. A failed write
// or a queue older than the write deadline closes the connection and detaches
// the client (onWriteFail).
func (c *clientConn) post(m clientMsg) { _ = c.enqueue(queuedSend{m: m}) }

// postThen is post with a completion callback run on the pump goroutine
// (not the app loop) with the write result.
func (c *clientConn) postThen(m clientMsg, done func(error)) {
	if err := c.enqueue(queuedSend{m: m, done: done}); err != nil && done != nil {
		go done(err)
	}
}

// closeAsync stops accepting messages and lets the pump flush what is queued
// and end. It does not wait; the returned channel closes when the pump ended.
func (c *clientConn) closeAsync() <-chan struct{} {
	c.wmu.Lock()
	defer c.wmu.Unlock()
	c.startWriter()
	if c.closed {
		return c.pumpDone
	}
	c.closed = true
	c.qmu.Lock()
	c.qclosed = true
	c.qmu.Unlock()
	c.wakePump()
	return c.pumpDone
}

func (c *clientConn) close() { <-c.closeAsync() }

// Run starts the server for session and blocks until the app quits.
// version is the build version reported by ping.
func Run(session, version string) (int, error) {
	return runEndpoint(session, version, endpoint.GraphicsPeer())
}

func runEndpoint(session, version string, peer endpoint.Peer, imports ...*handoffImport) (int, error) {
	return runEndpointWithClock(session, version, peer, wallReceiptClock{}, imports...)
}

func runEndpointWithClock(session, version string, peer endpoint.Peer, clock graphicsReceiptClock, imports ...*handoffImport) (int, error) {
	originalExecutable := os.Getenv(retained.OriginalPathEnv)
	childenv.ScrubProcess()
	var imported *handoffImport
	if len(imports) > 0 {
		imported = imports[0]
	}
	if !api.ValidSessionName(session) {
		return 2, fmt.Errorf("invalid session name %q", session)
	}
	configPath, err := filepath.Abs(config.Path())
	if err != nil {
		return 1, fmt.Errorf("resolve configuration path: %w", err)
	}
	dir := api.SessionDir(session)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return 1, err
	}

	var lock *os.File
	var apiLn, clientLn net.Listener
	if imported != nil {
		unix.CloseOnExec(6)
		lock = os.NewFile(6, "handoff-lock")
		apiLn, err = inheritedListener(4)
		if err == nil {
			clientLn, err = inheritedListener(5)
		}
	} else {
		lock, apiLn, clientLn, err = openSessionSockets(session, dir)
	}
	if err != nil {
		return 1, err
	}
	// A live importer owns the inherited listener, whose pathname can belong
	// to a previous executable namespace. That is the endpoint actually listening.
	apiSock := apiLn.Addr().String()

	cwd, err := os.Getwd()
	if err != nil {
		cwd = os.Getenv("HOME")
	}

	executable, err := os.Executable()
	if err == nil {
		executable, err = filepath.EvalSymlinks(executable)
	}
	if err != nil || !filepath.IsAbs(executable) {
		executable = ""
	}
	s := &Server{session: session, dir: dir, version: version, executable: executable, generation: rand.Text(), originalExecutable: originalExecutable, endpointPeer: peer, cwd: cwd, lock: lock, apiLn: apiLn, clientLn: clientLn,
		receiptClock: clock,
		mailCh:       make(chan mailWrite, 256), mailInFlight: map[int64]bool{}, jobInFlight: map[string]bool{},
		lastStatus: map[int]string{}, notifyLast: map[int]map[string]time.Time{}, observedStart: map[int]time.Time{}}
	s.configPath = configPath
	saved := s.sessionToRestore(imported != nil)
	s.loadLedger()
	if latency.Enabled {
		s.trace = latency.Open(api.LogPath(dir))
	}

	if cfg, err := config.Load(); err == nil {
		s.cfg = cfg
		for _, warning := range cfg.Warnings {
			if strings.HasPrefix(warning, "invalid keybinding:") || strings.HasPrefix(warning, "keys.") {
				fmt.Fprintf(os.Stderr, "ikesu: config diagnostic %s\n", warning)
			}
		}
	} else {
		s.cfgError = err.Error()
		fmt.Fprintf(os.Stderr, "ikesu: %s: %v\n", config.Path(), err)
	}

	sup := runtime.NewSupervisor()
	sup.SetGraphicsVersion(version)
	sup.StartLoginPath()
	apiSockAbs := apiSock
	sup.Env = func(paneID int) []string {
		env := []string{
			fmt.Sprintf("IKESU_PANE_ID=p%d", paneID),
			"IKESU_SOCKET_PATH=" + apiSockAbs,
			"IKESU_SOCKET_PATH_EXPLICIT=1",
			"IKESU_CONFIG_PATH=" + s.configPath,
		}
		// Spawn runs on the app loop, so State() is safe here and the pane
		// already exists in the model when its shell starts.
		if st := s.app.State(); st != nil {
			if wsIdx, tabIdx := st.FindPane(paneID); wsIdx >= 0 {
				ws := st.Workspaces[wsIdx]
				env = append(env,
					"IKESU_WORKSPACE_ID="+fmtWorkspaceID(ws.ID),
					"IKESU_TAB_ID="+fmtTabID(ws.ID, ws.Tabs[tabIdx].ID),
				)
			}
		}
		return env
	}
	s.sup = sup
	sup.IdleActivityChanged = s.markSessionDirty

	st := model.NewWithPaneReservations(cwd, 120, 40, s.usedPaneNumbers)
	s.app = tui.NewApp(st, sup, &clientSink{s: s}, cwd)
	s.app.SetServerUI()
	s.app.SetMachineCatalog(filepath.Join(api.SessionDir(s.session), "machines.json"))
	if s.cfgError != "" {
		s.app.SetConfigWarning(s.cfgError)
	}
	s.app.SetDetacher(func(reason string) { s.detach(reason) })
	s.app.SetSinkGate(func() bool { return s.hasClient() })
	s.app.SetViewerHooks(s.drawViewers, s.tickViewers, s.visiblePane)
	s.app.SetQuitHook(func() {
		s.stopMailQueries()
		s.stopDecisions()
		if s.restarting {
			s.closing.Store(2)
		} else {
			s.closing.Store(1)
		}
		s.saveSession()
		if s.restarting {
			s.closeClientsAsync("restart")
		} else {
			s.closeClientsAsync("exit")
		}
	})
	s.app.SetChangeHook(s.markSessionDirty)
	s.app.SetRestartHook(s.requestRestart)
	s.app.SetUpgradeHook(func(machines []api.UpgradeMachine) error {
		resp := s.startUpgradeJob("ui:upgrade:start", machines)
		if resp.Err != nil {
			return resp.Err
		}
		return nil
	})
	s.app.SetRestoreHook(func(dryRun bool) { s.runAgentRestore(dryRun) })
	s.app.SetPaneClosedHook(func(pid int) {
		s.clearRunawayPane(pid)
		s.ledgerDel(pid)
		delete(s.pluginPanes, pid)
		delete(s.agentLaunches, pid)
		delete(s.paneMetadata, pid)
		delete(s.reportSources, pid)
		delete(s.lastStatus, pid)
		delete(s.lastAgent, pid)
		delete(s.notifyLast, pid)
	})
	s.app.SetWarningsHook(s.agentSessionWarnings)
	s.app.SetClosedSpaceHooks(s.recordClosedSpace, s.listClosedSpaces, s.reopenClosedSpace)
	s.jobCache.wake = make(chan struct{}, 1)
	s.app.SetJobSource(s.cachedJobSnapshot)
	s.app.SetPruneJobCwds(s.pruneJobCwds)
	s.app.SetWorkspaceTokenSource(s.workspaceTokens)
	s.runaway.config = make(chan config.RunawaySettings, 1)
	s.resources.wake = make(chan struct{}, 1)
	s.resources.off = !s.cfg.MachineResourcesEnabled()
	s.app.SetConfigChanged(func(c config.Config) {
		s.configureRunaway(c.RunawaySettings())
		s.resources.configure(c.MachineResourcesEnabled())
		s.screenPromptConfig(c)
	})
	s.app.SetPaneMetadataSource(s.paneMetadataView)
	s.app.UsePaneMetadataEvents(s.paneMetadataNextExpiry)
	// Mail delivery and agent notifications fire on status transitions
	// (and once at startup below) — event-driven, never polled.
	s.app.SetAvailHook(func(pid int) {
		if s.agentLaunches[pid] != nil {
			if wi, ti := s.app.State().FindPane(pid); wi >= 0 {
				s.agentInfoAt(pid, wi, ti)
			}
		}
		s.onPaneStatus(pid)
		s.emitAgentEvents(pid)
		s.screenPromptOutput(pid)
	})
	// Domain events (SPEC G1): command diffs, exits, and output changes.
	s.outEmit = map[int]*outputEmit{}
	s.lastAgent = map[int]string{}
	s.pluginWorkerPaused = imported != nil
	s.initPlugins()
	s.app.SetPostExecHook(s.afterExec)
	s.app.SetWorktreeHook(s.worktreeEvent)
	s.app.SetExitedHook(s.onPaneExited)
	s.app.SetOutputHook(s.onPaneOutput)
	s.app.SetClipboardHook(s.deliverPaneClipboard)
	s.app.SetSnapshotHook(s.handoffSnapshotMarkdown)
	if r, ok := config.ParseNavKey(s.cfg.NavKey()); ok {
		s.app.SetNavKey(r)
	} else {
		s.app.SetNavKey('o')
	}
	s.app.SetUIFlags(s.cfg.ShowTabBar(), s.cfg.HideTabBarWhenSingleTab(), s.cfg.PaneBorders())
	s.app.SetGuardRoot(s.guardRoot())
	s.app.SetSidebarConfig(s.cfg, true)
	s.app.SetPluginHost(s.ensurePlugins, func() plugin.Context { return s.pluginContext("", nil) })
	s.app.SetKeybinds(s.cfg.CopyKeys(), s.cfg.SplitVerticalKeys(), s.cfg.SplitHorizontalKeys())
	s.app.SetPaneKeybinds(s.cfg)

	// Restore the saved session when session.json exists; otherwise start
	// the initial shell. A corrupt file fails closed to a fresh state.
	var releaseGuardPruning func()
	if imported != nil {
		release, err := imported.holdGuardPruning()
		if err == nil {
			releaseGuardPruning = sync.OnceFunc(release)
			defer releaseGuardPruning()
			err = s.restoreLive(imported, apiSock)
		}
		if err != nil {
			s.handedOff = true
			s.sup.ReleaseHandoff()
			s.cleanup()
			return 1, err
		}
	} else if saved != nil {
		s.app.RestoreSession(saved)
		s.restorePaneHistory(saved)
		s.scheduleAutoResume()
	} else {
		started := s.keepDatabaseClosed()
		if _, err := s.openDB(); err != nil { // nor could the number of the first pane be checked
			s.uncheckedFrom.Store(1)
		}
		err := s.app.StartInitialPane()
		started()
		if err != nil {
			s.cleanup()
			return 1, fmt.Errorf("spawn pane: %w", err)
		}
	}
	s.forgetSavedPanes()
	s.app.State().SetPaneReservations(s.usedPaneNumbers)
	s.app.State().EnsurePaneGenerations()
	s.migrateLegacyPaneGenerations()
	if err := s.loadGuardGrants(); err != nil {
		fmt.Fprintln(os.Stderr, "ikesu guard grants load:", err)
	}

	if imported == nil {
		s.app.StartOnboarding()
	}
	runawaySettings := s.cfg.RunawaySettings()
	appDone := make(chan struct{})
	go func() {
		s.app.Run()
		close(appDone)
	}()
	if imported != nil {
		var final handoffResult
		if handoffTestBeforeRunning != nil {
			handoffTestBeforeRunning(s, imported)
		}
		if err := imported.Encoder.Encode(handoffResult{State: "running"}); err != nil {
			// The retiring server cannot have accepted "running", so it
			// reopens its listeners and resumes the panes. Exit without
			// serving or reading a PTY: otherwise both servers accept for a
			// while and output read here is lost (docs/formal/live-handoff,
			// FixChildExitOnRunningFail).
			s.handedOff = true
			s.sup.ReleaseHandoff()
			s.app.Do(s.app.RetireHandoff)
			<-appDone
			s.cleanup()
			return 1, fmt.Errorf("live handoff: send running: %w", err)
		}
		// The retiring server decides after "running": it sends the final
		// message, or kills this process before closing the control socket.
		// Only then may the PTYs be read (FixPumpAfterFinal). A Decode error
		// is that EOF; the deadline outlasts the retiring server's bounded
		// final send.
		if err := imported.Control.SetReadDeadline(time.Now().Add(handoffFinalWait)); err == nil {
			if err := imported.Decoder.Decode(&final); err != nil || final.State != "mail_input_times" {
				final.MailInputTimes = nil
			}
		}
		releaseGuardPruning()
		s.adoptHandedOffMail(final.Mail, s.sup.RestorePendingInputsDone(final.PendingInputs))
		s.sup.StartImported()
		s.sup.RestoreMailInputTimes(final.MailInputTimes)
		s.sup.RestoreIdleActivities(final.IdleActivities)
		s.resumePluginWorker()
		_ = imported.Control.SetDeadline(time.Time{})
	}
	go s.runawayLoop(runawaySettings)
	go s.resourceLoop()
	// Persist the start time assigned to panes from older session data.
	s.markSessionDirty()
	s.mailWG.Add(1)
	go func() { defer s.mailWG.Done(); s.mailWorker() }()
	// These startup sweeps all open the SQLite store; when the DB file has
	// never been created there is nothing to seed, abort, or flush, so skip
	// them to keep the engine (and its memory) out of the process.
	if dispatch.DBExists(s.session) {
		if err := s.seedJobSeq(); err != nil { // the first job tries again
			fmt.Fprintf(os.Stderr, "ikesu: job numbers: %v\n", err)
		}
		if imported == nil {
			s.abortOrphanedJobs()
		}
		s.app.Do(func() {
			s.flushAllMail()
			s.initDecisionHub()
			if store, err := s.db(); err == nil {
				s.syncDecisionAttention()
				if err := s.expireDecisions(store); err != nil {
					s.app.SetConfigWarning(err.Error())
				}
			}
		})
	}

	go s.watchAppLoop(appDone)
	if imported != nil && handoffTestServing != nil {
		handoffTestServing()
	}
	go s.apiLoop()
	go s.clientLoop()
	jobsDone := make(chan struct{})
	s.app.Do(func() {
		s.screenPromptConfig(s.cfg)
		s.restoreLateCodexQuestions()
	})
	go s.jobCacheLoop(appDone, jobsDone)
	<-appDone
	s.stopMailQueries()
	<-jobsDone
	s.cleanup()
	if s.restarting {
		s.spawnSuccessor()
	}
	return 0, nil
}

func (s *Server) cleanup() {
	s.ledgerMu.Lock()
	s.ledgerGiveUpAt = time.Now().Add(ledgerShutdownWait)
	s.trace.Event("ledger.shutdown")
	if s.ledgerCancel != nil {
		timer := time.AfterFunc(time.Until(s.ledgerGiveUpAt), s.ledgerCancel)
		defer timer.Stop()
	}
	s.ledgerMu.Unlock()

	s.stopPluginWatcher()
	defer s.trace.Close()
	s.stopMailQueries()
	s.saveMu.Lock()
	if s.saveTimer != nil {
		s.saveTimer.Stop()
		s.saveTimer = nil
	}
	s.saveMu.Unlock()
	s.closeSessionWrites()
	// notifyExit already told the attached client; drop whatever remains.
	s.flushClosedClients()
	if ch := s.detach("server exiting"); ch != nil {
		<-ch
	}
	s.closeAgentAttachments()
	_ = s.apiLn.Close()
	_ = s.clientLn.Close()
	// A committed live handoff reports ok to its caller before this process
	// exits; ikesu upgrade stops at a reply it does not get
	// (docs/formal/live-handoff, FixExitWaitsReply).
	if s.handoffReplied != nil {
		select {
		case <-s.handoffReplied:
		case <-time.After(handoffWait):
		}
	}
	// Let in-flight API responses flush before we exit. No connection is
	// admitted after Wait starts (Add racing a Wait at zero is a misuse).
	s.apiAdmitMu.Lock()
	s.apiDraining = true
	s.apiAdmitMu.Unlock()
	drained := make(chan struct{})
	go func() { s.apiWG.Wait(); close(drained) }()
	select {
	case <-drained:
	case <-time.After(500 * time.Millisecond):
	}
	s.mailQueryWG.Wait()
	close(s.mailCh)
	if !s.handedOff {
		s.sup.KillAll()
	}
	s.mailWG.Wait()
	s.stopJobMonitors()
	s.ledgerWG.Wait()
	s.closeStoreAfterMailAcks(mailAckShutdownWait)
	if !s.handedOff {
		os.Remove(api.APISocketPath(s.dir))
		os.Remove(api.ClientSocketPath(s.dir))
		_ = unix.Flock(int(s.lock.Fd()), unix.LOCK_UN)
	}
	s.lock.Close()
	if s.graphicsFiles.source != nil {
		s.graphicsFiles.source.close()
	}
}

// hasClient reports whether a display client is attached.
func (s *Server) hasClient() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.clients) > 0 || s.client != nil
}

// detach drops the currently interacting display, leaving other viewers attached.
// It never waits on the socket, so the app loop may call it; the returned
// channel closes once the connection's queue is flushed and closed.
func (s *Server) detach(reason string) <-chan struct{} {
	s.mu.Lock()
	c := s.client
	s.mu.Unlock()
	if c != nil {
		return s.detachClient(c, reason)
	}
	return nil
}

func (s *Server) detachClient(c *clientConn, reason string) <-chan struct{} {
	c.post(clientMsg{Type: "detached", Reason: reason})
	return s.dropConnAsync(c)
}

// heldMsg says on the app loop what was handled, and where a letter would go now.
func (c *clientConn) heldMsg(a *tui.App, kind string) clientMsg {
	return clientMsg{Type: kind, InputHeld: c.inputHeld, ProcessedInput: c.viewer.ProcessedInput(), TargetPane: c.viewer.PlainPane(a)}
}

// closeClientsAsync is closeClients for the app loop: it queues the message
// and detaches without waiting. flushClosedClients waits for the writes.
func (s *Server) closeClientsAsync(kind string) {
	for _, c := range s.displayClients() {
		message := clientMsg{Type: kind}
		if c.holdsInput {
			message = c.heldMsg(s.app, kind)
		} else if kind == "restart" {
			c.post(clientMsg{Type: "error", Reason: endpoint.HeldInputLost})
		}
		c.post(message)
		ch := s.dropConnAsync(c)
		s.mu.Lock()
		s.closedPumps = append(s.closedPumps, ch)
		s.mu.Unlock()
	}
}

func (s *Server) flushClosedClients() {
	s.mu.Lock()
	pumps := s.closedPumps
	s.closedPumps = nil
	s.mu.Unlock()
	for _, ch := range pumps {
		<-ch
	}
}

// clientSink is the App's io.Writer: encoded frames go to the attached
// client as output messages; with no client they are dropped.
type clientSink struct {
	s *Server
}

func (w *clientSink) Write(p []byte) (int, error) {
	w.s.mu.Lock()
	c := w.s.client
	w.s.mu.Unlock()
	if c == nil {
		return len(p), nil
	}
	c.post(clientMsg{Type: "output", Data: encode64(p)})
	return len(p), nil
}

// writeClientOutput injects raw bytes into the attached client's output
// stream (used for terminal-delivery notifications).
func (s *Server) writeClientOutput(data string) {
	s.mu.Lock()
	c := s.client
	s.mu.Unlock()
	if c == nil {
		return
	}
	c.post(clientMsg{Type: "output", Data: encode64([]byte(data))})
}

// dropConn removes c if it is still the attached client (broken pipe) and
// waits until its queue is flushed and the socket closed.
func (s *Server) dropConn(c *clientConn) {
	s.unlinkConn(c)
	c.close()
}

// dropConnAsync is dropConn for the app loop: the client is detached at once
// and the queue is flushed and closed in the background.
func (s *Server) dropConnAsync(c *clientConn) <-chan struct{} {
	s.unlinkConn(c)
	return c.closeAsync()
}

func (s *Server) unlinkConn(c *clientConn) {
	s.mu.Lock()
	s.resources.unsubscribe(c)
	wasAttached := s.clients[c]
	delete(s.clients, c)
	if s.client == c {
		s.client = nil
		for other := range s.clients {
			s.client = other
			break
		}
	}
	s.mu.Unlock()
	if wasAttached && s.app != nil {
		go s.releaseSizeViewer(c)
	}
}

// clientLoop accepts display clients until the listener closes.
func (s *Server) clientLoop() {
	for {
		conn, err := acceptWithRetry(s.clientLn, func() bool { return s.closing.Load() != 0 })
		if err != nil {
			return
		}
		go s.attach(conn)
	}
}

// attach negotiates display capabilities before adding an independent viewer.
func (s *Server) attach(conn net.Conn) {
	c := &clientConn{conn: conn}
	peer := latency.PeerIdentityOf(conn)
	_, peerStart, _ := guard.ApprovalProcess(peer.PID)
	c.onWriteFail = s.dropConn
	if s.trace != nil {
		c.id = int(clientSequence.Add(1))
		if peer := latency.PeerPID(conn); peer > 0 {
			s.trace.Event("client.accepted", " client_id=", c.id, " peer_pid=", peer)
		}
	}
	rd := bufio.NewReader(conn)
	hello, err := readClientMsg(rd)
	if err == nil && hello.Type == "agent_attach" {
		s.attachAgent(c, rd, hello)
		return
	}
	if err != nil || hello.Type != "hello" {
		conn.Close()
		return
	}
	available, err := endpoint.Negotiate(hello.Peer, s.endpointPeer)
	if err != nil {
		_ = c.send(clientMsg{Type: "error", Reason: err.Error(), Peer: s.endpointPeer})
		c.close()
		return
	}
	if hello.Visible != nil && !*hello.Visible && !endpoint.Allows(available, endpoint.MachineGeneration, s.endpointPeer.Methods, "visibility") {
		_ = c.send(clientMsg{Type: "error", Reason: "endpoint_action_unsupported: visibility", Peer: s.endpointPeer})
		c.close()
		return
	}
	c.available = available
	c.terminal = hello.Terminal
	c.directGraphics = hello.GraphicsFileTransport == endpoint.DirectKittyTransport
	for _, method := range []string{endpoint.GraphicsFileMessage, endpoint.GraphicsStartedMessage, endpoint.GraphicsResultMessage, endpoint.GraphicsRetiredMessage} {
		c.directGraphics = c.directGraphics && endpoint.Allows(available, 1, hello.Methods, method) && endpoint.Allows(available, 1, s.endpointPeer.Methods, method)
	}
	s.mu.Lock()
	if closing := s.closing.Load(); closing != 0 {
		s.mu.Unlock()
		kind := "exit"
		if closing == 2 {
			kind = "restart"
		}
		_ = c.send(clientMsg{Type: kind})
		c.close()
		return
	}
	if s.clients == nil {
		s.clients = map[*clientConn]bool{}
	}
	s.clients[c] = true
	s.client = c
	s.lastUse++
	c.lastUse = s.lastUse
	s.mu.Unlock()
	if err := c.send(clientMsg{Type: "welcome", Peer: s.endpointPeer, Available: available}); err != nil {
		s.dropConn(c)
		return
	}
	var configID uint64
	pendingConfig := map[uint64]func(config.Config, error){}
	s.app.Do(func() {
		if !s.displayClientAttached(c) {
			return
		}
		s.sendDecisionProjection(c)
		c.viewer = s.app.NewViewer(&viewerSink{s: s, c: c}, hello.Cols, hello.Rows, func(reason string) { s.detachClient(c, reason) })
		if hello.InputClient != "" && endpoint.Allows(available, endpoint.InputReceiptGeneration, hello.Methods, endpoint.InputOrderMethod) &&
			endpoint.Allows(available, endpoint.InputReceiptGeneration, s.endpointPeer.Methods, endpoint.InputOrderMethod) {
			// The client continues its numbering on this connection.
			c.inputClient = hello.InputClient
			c.viewer.RecordInput(s.app, hello.InputSequence)
		}
		c.holdsInput = endpoint.Allows(available, 1, hello.Methods, endpoint.InputHeldMessage) &&
			endpoint.Allows(available, 1, s.endpointPeer.Methods, endpoint.InputHeldMessage)
		if endpoint.Allows(available, 1, hello.Methods, endpoint.OpenLinkMessage) &&
			endpoint.Allows(available, 1, s.endpointPeer.Methods, endpoint.OpenLinkMessage) {
			c.viewer.SetLinkOpener(func(url string) error {
				c.post(clientMsg{Type: endpoint.OpenLinkMessage, Data: url})
				return nil
			})
		}
		if endpoint.Allows(available, 1, hello.Methods, endpoint.CopyTextMessage) &&
			endpoint.Allows(available, 1, s.endpointPeer.Methods, endpoint.CopyTextMessage) {
			c.viewer.SetTextCopier(func(text string, err error) {
				result := clientMsg{Type: endpoint.CopyTextMessage}
				if err != nil {
					result.Reason = err.Error()
				} else {
					result.Data = encode64([]byte(text))
				}
				c.post(result)
			})
		}
		if endpoint.Allows(available, 1, hello.Methods, endpoint.CopySelectionMessage) &&
			endpoint.Allows(available, 1, s.endpointPeer.Methods, endpoint.CopySelectionMessage) {
			c.viewer.SetSelectionCopier(func(text string) {
				result := clientMsg{Type: endpoint.CopySelectionMessage}
				if len(text) > endpoint.MaxClipboardBytes {
					result.Reason = "選択範囲が 1 MiB の上限を超えています"
				} else {
					result.Data = encode64([]byte(text))
				}
				c.post(result)
			})
		}
		legacySidebar := !endpoint.Allows(available, endpoint.MachineGeneration, hello.Methods, "workspace_new")
		menuRight := !legacySidebar && !endpoint.Allows(available, endpoint.MachineGeneration, hello.Methods, endpoint.SidebarMenuLeft)
		c.viewer.SetLegacySidebarControls(legacySidebar, menuRight)
		c.viewer.RestoreSelection(s.app, hello.Selection)
		c.runawayCapable = endpoint.Allows(available, 1, hello.Methods, endpoint.Runaway) &&
			endpoint.Allows(available, 1, s.endpointPeer.Methods, endpoint.Runaway)
		if c.runawayCapable && len(s.runaway.alerts) > 0 {
			c.post(clientMsg{Type: endpoint.RunawayAlerts, RunawayAlerts: s.runaway.list()})
		}
		c.viewer.SetBrowserBeside(hello.Terminal != nil && hello.Terminal.DesktopApp)
		c.viewer.SetContinuousSidebarRows(endpoint.Allows(available, 1, hello.Methods, "sidebar_continuous"))
		c.viewer.SetRightSidebarPlugins(endpoint.Allows(available, 1, hello.Methods, endpoint.RightSidebarPlugins) &&
			endpoint.Allows(available, 1, s.endpointPeer.Methods, endpoint.RightSidebarPlugins))
		c.viewer.SetSidebarPanelKeys(endpoint.Allows(available, 1, hello.Methods, endpoint.SidebarPanelToggle))
		c.viewer.SetSidebarPanelRules(endpoint.Allows(available, 1, hello.Methods, endpoint.SidebarPanelRules) &&
			endpoint.Allows(available, 1, s.endpointPeer.Methods, endpoint.SidebarPanelRules))
		if hello.Visible != nil && !*hello.Visible {
			c.viewer.SetVisible(s.app, false)
		}
		c.viewer.Configure(s.app, hello.Config, hello.Preferences, func(preferences endpoint.ViewPreferences) error {
			c.post(clientMsg{Type: "preferences", Preferences: &preferences})
			return nil
		})
		if hello.ConfigWarning != "" {
			c.viewer.ConfigError(s.app, hello.ConfigWarning)
		}
		c.configEditor = func(edit config.Edit, done func(config.Config, error)) {
			if !endpoint.Allows(available, 1, hello.Methods, "config_result") {
				done(config.Config{}, fmt.Errorf("endpoint_action_unsupported: config_result"))
				return
			}
			configID++
			pendingConfig[configID] = done
			id := configID
			c.postThen(clientMsg{Type: "config_edit", ConfigID: id, ConfigEdit: &edit}, func(err error) {
				if err == nil {
					return
				}
				go s.app.Do(func() {
					if _, ok := pendingConfig[id]; ok {
						delete(pendingConfig, id)
						done(config.Config{}, err)
					}
				})
			})
		}
		c.viewer.SetConfigEditor(func(edit config.Edit, done func(config.Config, error)) {
			if edit.Kind == "reload" {
				// Leave the current viewer context before applying session settings.
				go s.app.Do(func() { s.reloadConfig() })
				return
			}
			c.configEditor(edit, done)
		})
		c.viewer.SetMachineRequester(func(action string) error {
			if !endpoint.Allows(available, endpoint.MachineGeneration, hello.Methods, "machine_menu") {
				return fmt.Errorf("endpoint_action_unsupported: machine_menu")
			}
			c.post(clientMsg{Type: "machine_menu", MachineAction: action})
			return nil
		})
		s.installGraphicsSnapshotSink(c, hello.Peer)
		c.viewer.Begin(s.app, hello.Xpixel, hello.Ypixel)
		s.flushPaneClipboard()
	})
	if c.viewer == nil {
		return
	}
	defer s.dropConn(c)
	pruneCtx, cancelPrune := context.WithCancel(context.Background())
	defer cancelPrune()
	var idleCancel context.CancelFunc // the running idle-pane memory sample
	var pendingInput *clientMsg
	var bufferedInputErr error
	for {
		if bufferedInputErr != nil {
			return
		}
		var m clientMsg
		var err error
		if pendingInput != nil {
			m, pendingInput = *pendingInput, nil
		} else {
			m, err = readClientMsg(rd)
		}
		if err != nil {
			return
		}
		if !endpoint.Allows(available, endpoint.RequiredGeneration(m.Type), s.endpointPeer.Methods, m.Type) {
			_ = c.send(clientMsg{Type: "error", Reason: "endpoint_action_unsupported: " + m.Type})
			continue
		}
		switch m.Type {
		case endpoint.MachineResources:
			if m.WantResources == nil || !endpoint.Allows(available, 1, hello.Methods, endpoint.MachineResources) {
				_ = c.send(clientMsg{Type: "error", Reason: "endpoint_resources_invalid"})
				continue
			}
			if !*m.WantResources {
				s.resources.unsubscribe(c)
				continue
			}
			s.resources.subscribe(c)
			if !s.displayClientAttached(c) {
				s.resources.unsubscribe(c) // dropped in the meantime
			}
		case endpoint.Runaway:
			s.app.Do(func() {
				reply := clientMsg{Type: "runaway_result", RunawayAction: m.RunawayAction}
				if err := s.runawayAction(c, m.RunawayAction); err != nil {
					reply.Reason = err.Error()
				}
				c.post(reply)
			})
		case endpoint.PruneScanCancel:
			c.cancelPruneScan(m.PruneRequest)
		case endpoint.PruneScan, endpoint.PruneExec:
			s.pruneDisplayRequest(pruneCtx, c, m)
		case "idle_panes":
			// A newer request (the dialog reopened) or a disconnect stops the
			// previous memory sample, so at most one ps runs per display.
			if idleCancel != nil {
				idleCancel()
			}
			idleCtx, cancel := context.WithCancel(pruneCtx)
			idleCancel = cancel
			request := m.IdleRequest
			s.app.Do(func() {
				list := c.viewer.IdlePanes(s.app)
				list.ServerGeneration = s.generation
				roots := s.idlePaneRoots(list)
				// One ps run outside the app loop; the list goes out either way.
				go func() {
					measureIdleMemory(idleCtx, roots, &list)
					c.post(clientMsg{Type: "idle_panes_result", IdleRequest: request, IdlePanes: &list})
				}()
			})
		case "idle_delete":
			s.app.Do(func() {
				if m.IdleDelete == nil {
					return
				}
				result := endpoint.IdleDeleteResult{Failed: len(m.IdleDelete.Panes)}
				if m.IdleDelete.ServerGeneration != "" && m.IdleDelete.ServerGeneration == s.generation {
					result = s.app.DeleteIdlePanes(m.IdleDelete.Panes)
				}
				c.post(clientMsg{Type: "idle_delete_result", IdleRequest: m.IdleRequest, IdleDeleteResult: &result})
			})
		case endpoint.GraphicsStartedMessage, endpoint.GraphicsResultMessage:
			s.app.Do(func() { s.graphicsTransmission(c, m) })
		case "control":
			s.app.Do(func() { s.graphicsControl(c, m) })
		case "view_config":
			if m.Preferences != nil && m.Preferences.Validate() != nil {
				_ = c.send(clientMsg{Type: "error", Reason: "endpoint_preferences_invalid"})
				continue
			}
			s.app.Do(func() { c.viewer.UpdatePresentation(s.app, m.Config, m.Preferences) })
		case "client_view":
			s.app.Do(func() { s.updateClientView(c, m.ClientView) })
		case "visibility":
			if m.Visible == nil {
				_ = c.send(clientMsg{Type: "error", Reason: "endpoint_visibility_invalid: missing visible state"})
				continue
			}
			s.app.Do(func() { c.viewer.SetVisible(s.app, *m.Visible) })
		case "workspace_select":
			s.app.Do(func() {
				if !s.admitOrderedInput(c, m.InputSequence) {
					return
				}
				if (m.WorkspaceGeneration != "" && !c.viewer.HasWorkspace(s.app, m.Workspace, m.WorkspaceGeneration)) || !c.viewer.SelectWorkspace(s.app, m.Workspace) {
					c.post(clientMsg{Type: "error", Reason: "endpoint_workspace_not_found"})
				}
				if endpoint.Allows(c.available, endpoint.InputReceiptGeneration, s.endpointPeer.Methods, "input_receipt") {
					c.viewer.RecordInput(s.app, m.InputSequence)
				}
			})
		case "workspace_new":
			if m.Section != nil {
				sec := model.Section(*m.Section)
				if !sec.Valid() {
					_ = c.send(clientMsg{Type: "error", Reason: "endpoint_section_invalid"})
					continue
				}
				s.app.Do(func() { c.viewer.NewSectionWorkspace(s.app, sec) })
				continue
			}
			s.app.Do(func() { c.viewer.NewWorkspace(s.app) })
		case endpoint.CommandHints:
			if m.CommandHeld == nil {
				continue
			}
			held := *m.CommandHeld
			s.app.Do(func() { c.viewer.SetCommandHeld(s.app, held) })
		case endpoint.SidebarPanelToggle:
			if m.PanelKey == nil || *m.PanelKey == "" {
				_ = c.send(clientMsg{Type: "error", Reason: "endpoint_panel_invalid"})
				continue
			}
			key := *m.PanelKey
			s.app.Do(func() { c.viewer.TogglePanelSection(s.app, key) })
		case "section_toggle":
			if m.Section == nil || !model.Section(*m.Section).Valid() {
				_ = c.send(clientMsg{Type: "error", Reason: "endpoint_section_invalid"})
				continue
			}
			sec := model.Section(*m.Section)
			s.app.Do(func() { c.viewer.ToggleSection(s.app, sec) })
		case "workspace_menu":
			s.app.Do(func() {
				if !c.viewer.OpenWorkspaceMenu(s.app, m.Workspace, m.WorkspaceGeneration, m.MenuX, m.MenuY) {
					c.post(clientMsg{Type: "error", Reason: "endpoint_workspace_not_found"})
				}
			})
		case "oyagoi_view":
			s.app.Do(func() {
				c.viewer.SetOyagoi(s.app, m.Workspace, m.WorkspaceGeneration)
				c.viewer.SetForeignOyagoi(s.app, m.OyagoiLabel, m.OyagoiOnline)
				c.viewer.SetOyagoiCollapsed(s.app, m.OyagoiCollapsed)
			})
		case "oyagoi_check":
			s.app.Do(func() {
				exists := c.viewer.HasWorkspace(s.app, m.Workspace, m.WorkspaceGeneration)
				c.post(clientMsg{Type: "oyagoi_check_result", Workspace: m.Workspace, WorkspaceGeneration: m.WorkspaceGeneration, OyagoiExists: &exists})
			})
		case "config_result":
			s.app.Do(func() {
				done := pendingConfig[m.ConfigID]
				if done == nil {
					return
				}
				delete(pendingConfig, m.ConfigID)
				var err error
				if m.Reason != "" {
					err = fmt.Errorf("client configuration: %s", m.Reason)
				}
				if m.Config == nil && err == nil {
					err = fmt.Errorf("client configuration: missing result")
				}
				var cfg config.Config
				if m.Config != nil {
					cfg = *m.Config
				}
				c.viewer.ConfigurationResult(s.app, done, cfg, err)
			})
		case "decision_answer":
			tries := 0
			answer := func() (unread int) {
				s.app.Do(func() {
					if m.DecisionAnswer == nil {
						c.post(clientMsg{Type: "error", Reason: "decision_answer missing"})
						return
					}
					p := *m.DecisionAnswer
					p.Responder = "client"
					req := &api.Request{ID: "client:decision:answer", Method: api.MethodDecisionAnswer, Params: api.MarshalParams(p)}
					if _, start, err := guard.ApprovalProcess(peer.PID); peerStart != "" && start == peerStart && err == nil && latency.PeerIdentityOf(conn) == peer {
						req.PeerPID, req.PeerStart = peer.PID, peerStart
					}
					resp := s.decisionRequestFromDisplay(req, c)
					tries++
					if unread = s.unreadClaudeTranscript(req, resp); unread != 0 && tries < claudeTranscriptTries {
						return
					}
					if resp.Err != nil {
						c.post(clientMsg{Type: "decision_answer_result", Reason: resp.Err.Code + ": " + resp.Err.Message})
					} else {
						c.post(clientMsg{Type: "decision_answer_result"})
					}
				})
				return unread
			}
			if unread := answer(); unread != 0 {
				// Reading may take seconds; this client's keys must not wait.
				go s.answerAfterReading(unread, answer)
			}
		case "preferences_error":
			s.app.Do(func() { c.viewer.ConfigError(s.app, m.Reason) })
		case "rendered":
			if m.Rendered != nil {
				s.app.Do(func() { c.viewer.Rendered(s.app, *m.Rendered, m.FocusEpoch) })
			}
		case endpoint.InputHeldMessage:
			s.app.Do(func() {
				if c.unanswered--; c.unanswered == 0 {
					c.viewer.ReleaseHeldKeys(s.app) // what a pane accepted is carried over
					c.inputHeld = true
					c.heldAnswer <- struct{}{}
				}
			})
		case "input", "paste":
			m, pendingInput, bufferedInputErr = bufferedMotions(rd, m)
			s.viewerInput(c, m)
		case "resize":
			s.app.Do(func() { c.viewer.Resize(s.app, m.Cols, m.Rows, m.Xpixel, m.Ypixel) })
		}
	}
}
