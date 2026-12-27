package server

import (
	"context"
	"encoding/gob"
	"errors"
	"fmt"
	"github.com/charmbracelet/x/vt"
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/childenv"
	"github.com/kazuph/ikesu/internal/dispatch"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/guard"
	"github.com/kazuph/ikesu/internal/runtime"
	"github.com/kazuph/ikesu/internal/tui"
	"golang.org/x/sys/unix"
	"io/fs"
	"maps"
	"net"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// The isolated herdr 0.2.30 observation times out an unresponsive importer
// after 30 seconds; preserve that externally visible failure window.
const handoffWait = 30 * time.Second

// Once running is sent the final input state is best-effort. Bound the
// importer's wait independently of the pre-commit handshake deadline.
const handoffFinalWait = 2 * time.Minute

var handoffTransferWait = handoffWait

// handoffLedgerWait bounds the wait for a running session-ledger write
// before the transfer; on expiry the handoff fails and nothing moved.
var handoffLedgerWait = handoffWait

// Fault injection points for the handoff tests; nil in production.
var (
	// The retiring server has sent "commit"; ptys are its PTY duplicates.
	handoffTestAfterCommit func(ptys []*os.File)
	// The retiring server has received "running".
	handoffTestAfterRunning func(s *Server, control net.Conn)
	// The retiring server is about to send the final message.
	handoffTestBeforeFinal func(control net.Conn)
	// The transfer succeeded; the ok reply is not written yet.
	handoffTestBeforeReply func()
	// The importer is about to send "running".
	handoffTestBeforeRunning func(s *Server, in *handoffImport)
	// The importer is about to accept API and display connections.
	handoffTestServing func()
	// The importer overrides the announced compact history version in tests.
	handoffTestCompactHistoryVersion func() int
	// The retiring server is about to encode handoffState to the importer.
	handoffTestBeforeSendState func(*handoffState)
)

type handoffIdentity struct {
	Protocol int
	Version  string
	// CarriedMail announces that this importer acknowledges the mail writes
	// listed in handoffResult.Mail. Releases up to 0.4.318 do not send it
	// (gob leaves it false) and ignore that list, so their sender keeps
	// acknowledging its own writes (see keepMailAcksForLegacyImporterLocked).
	CarriedMail bool
	// CompactHistoryVersion announces the compact binary scrollback format
	// version this importer accepts. Older importers leave this 0, and any
	// version mismatch falls back to legacy gob History encoding.
	CompactHistoryVersion int
}
type handoffState struct {
	GuardBridges          map[int]guardBridgeProcess
	GuardPaneEntered      map[string]time.Time
	App                   tui.HandoffState
	Panes                 []runtime.PaneTransfer
	PaneMetadata          map[int]*paneMetadata
	WorkspaceMetadata     map[int]map[string]*workspaceMetadata
	ReportSources         map[int]string
	PluginPanes           map[int]pluginPaneOwner
	ObservedStart         map[int]time.Time
	LastStatus, LastAgent map[int]string
	NotifyLast            map[int]map[string]time.Time
	LastAttention         time.Time
	Journal               []api.EventEnvelope
	Browser               *api.BrowserState
	AgentLaunches         map[int]launchTransfer
	PluginEvents          []pluginEventWork
	PendingClipboard      []clipboardTransfer
}
type launchTransfer struct{ Started, ReadySince time.Time }
type handoffImport struct {
	State   handoffState
	Control net.Conn
	Encoder *gob.Encoder
	Decoder *gob.Decoder
	Files   []*os.File
}
type handoffResult struct {
	State          string
	Error          string
	MailInputTimes map[int]int64
	IdleActivities map[int]runtime.IdleActivityTransfer
	// PendingInputs are bytes this server accepted for each pane but had not
	// written; the importer writes them before anything it accepted itself.
	PendingInputs map[int][]byte
	// Mail lists the accepted mail writes not yet acknowledged; the importer
	// marks them delivered once written (see handOffMailLocked).
	Mail []handedOffMail
}

// handoffMailResolveWait bounds the wait for writes whose result the pane
// writers already reported when their input was taken.
const handoffMailResolveWait = 2 * time.Second

func exportListener(ln *net.UnixListener) (*os.File, error) {
	raw, err := ln.SyscallConn()
	if err != nil {
		return nil, err
	}
	fd := -1
	var dupErr error
	if err = raw.Control(func(original uintptr) { fd, dupErr = unix.FcntlInt(original, unix.F_DUPFD_CLOEXEC, 0) }); err != nil {
		return nil, err
	}
	if dupErr != nil {
		return nil, dupErr
	}
	return os.NewFile(uintptr(fd), "handoff-listener"), nil
}

func inheritedListener(fd uintptr) (net.Listener, error) {
	f := os.NewFile(fd, "handoff-listener")
	defer f.Close()
	ln, err := net.FileListener(f)
	if u, ok := ln.(*net.UnixListener); ok {
		u.SetUnlinkOnClose(false)
	}
	return ln, err
}
func RunHandoffImport(session, version string) (int, error) {
	f := os.NewFile(3, "handoff-control")
	c, err := net.FileConn(f)
	f.Close()
	if err != nil {
		return 1, err
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(handoffWait))
	enc, dec := gob.NewEncoder(c), gob.NewDecoder(c)
	compactVer := vt.CompactHandoffVersion
	if handoffTestCompactHistoryVersion != nil {
		compactVer = handoffTestCompactHistoryVersion()
	}
	if err = enc.Encode(handoffIdentity{Protocol: api.Protocol, Version: version, CarriedMail: true, CompactHistoryVersion: compactVer}); err != nil {
		return 1, err
	}
	in := &handoffImport{Control: c, Encoder: enc, Decoder: dec}
	if err = dec.Decode(&in.State); err != nil {
		return 1, err
	}
	if err = validateHandoffStorage(4); err != nil {
		_ = enc.Encode(handoffResult{State: "error", Error: err.Error()})
		return 1, err
	}
	for i := range in.State.Panes {
		in.Files = append(in.Files, os.NewFile(uintptr(7+i), "handoff-pty"))
	}
	return runEndpoint(session, version, endpoint.Current(), in)
}

// Inspect the inherited API descriptor without opening storage or adopting PTYs.
func validateHandoffStorage(fd int) error {
	address, err := unix.Getsockname(fd)
	if err != nil {
		return err
	}
	socket, ok := address.(*unix.SockaddrUnix)
	if !ok || filepath.Base(socket.Name) != filepath.Base(api.APISocketPath("")) {
		return fmt.Errorf("live handoff across storage names is unsupported; stop the old server, run the offline migration script, then start ikesu")
	}
	return nil
}

// The app loop remains frozen during the transaction. The retiring server
// owns its descriptors until the importer has accepted state and started.
func (s *Server) liveHandoff(ctx context.Context, req *api.Request) api.Response {
	var p api.ServerLiveHandoffParams
	if err := req.DecodeParams(&p); err != nil {
		return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
	}
	if !s.handoffMu.TryLock() {
		return api.Failure(req.ID, "handoff_failed", "handoff already in progress")
	}
	defer s.handoffMu.Unlock()
	path := dispatch.DBPath(s.session)
	if _, err := os.Stat(path); !errors.Is(err, fs.ErrNotExist) {
		// The next server opens it anew: a connection from before proves nothing.
		probe, err := dispatch.Open(path)
		if err == nil {
			_ = probe.Close()
			_, err = s.db()
		}
		if err != nil { // it would run without its sessions, jobs and mail
			return api.Failure(req.ID, "handoff_failed", fmt.Sprintf("the database does not open: %v. Look for a lock and at the permissions first, then try again. If the file itself is damaged, move %s and its -wal and -shm files away together: the panes stay, but its sessions, jobs and mail are no longer shown", err, path))
		}
	}
	if err := s.pausePluginWorker(); err != nil {
		return api.Failure(req.ID, "handoff_failed", err.Error())
	}
	defer func() {
		if !s.handedOff {
			s.resumePluginWorker()
		}
	}()
	defer s.holdDisplayInput()()
	var pendingInputs []<-chan struct{}
	if !s.app.DoContext(ctx, func() {
		s.inputHandoffFrozen = true
		for _, ws := range s.app.State().Workspaces {
			for _, tab := range ws.Tabs {
				for _, pid := range tab.Layout.Order() {
					if pane := s.sup.Get(pid); pane != nil {
						if idle := pane.InputOperationsIdle(); idle != nil {
							pendingInputs = append(pendingInputs, idle)
						}
					}
				}
			}
		}
	}) {
		return api.Failure(req.ID, "handoff_failed", "request canceled before handoff")
	}
	defer func() {
		if !s.handedOff {
			s.app.Do(func() { s.inputHandoffFrozen = false })
		}
	}()
	drainCtx, cancelDrain := context.WithTimeout(ctx, handoffWait)
	defer cancelDrain()
	for _, idle := range pendingInputs {
		select {
		case <-idle:
		case <-drainCtx.Done():
			return api.Failure(req.ID, "handoff_failed", "accepted pane input did not finish before handoff")
		}
	}
	// Stop DB-using monitors while the app loop can still finish their callbacks.
	// Rollback restarts admission; the persisted cancelling rows resume on refresh.
	s.stopJobMonitors()
	defer func() {
		if !s.handedOff {
			s.restartJobMonitors()
			s.invalidateJobCache()
		}
	}()
	exe, err := os.Executable()
	if p.ImportExe != nil {
		exe = *p.ImportExe
	}
	if err != nil {
		return api.Failure(req.ID, "handoff_failed", err.Error())
	}
	ledgerCtx, cancelLedger := context.WithTimeout(ctx, handoffLedgerWait)
	defer cancelLedger()
	for {
		var handoffErr error
		var times *handoffTimes
		var ledgerIdle <-chan struct{}
		if !s.app.DoWithProcessPollingPausedContext(ctx, func() {
			s.ledgerMu.Lock()
			if s.ledgerRunning {
				ledgerIdle = s.ledgerIdle
			}
			s.ledgerMu.Unlock()
			if ledgerIdle != nil {
				return
			}
			handoffErr = s.app.BeginHandoff()
			if handoffErr != nil {
				return
			}
			defer s.app.EndHandoff()
			transferCtx, cancelTransfer := context.WithTimeout(context.Background(), handoffTransferWait)
			defer cancelTransfer()
			times = startHandoffTimes(p.ExpectedVersion)
			handoffErr = s.transferHandoff(transferCtx, exe, p, times)
			times.finish(handoffErr)
		}) {
			return api.Failure(req.ID, "handoff_failed", "request canceled before handoff")
		}
		if ledgerIdle == nil {
			if handoffErr == nil && handoffTestBeforeReply != nil {
				handoffTestBeforeReply()
			}
			s.flushClosedClients()
			if times != nil {
				s.saveHandoffTimes(times)
			}
			if handoffErr != nil {
				return api.Failure(req.ID, "handoff_failed", handoffErr.Error())
			}
			return api.Success(req.ID, api.OkResult{Type: "ok"})
		}
		s.trace.Event("handoff.ledger_wait")
		select {
		case <-ledgerIdle:
		case <-ledgerCtx.Done():
			if ctx.Err() != nil {
				return api.Failure(req.ID, "handoff_failed", "request canceled before handoff")
			}
			return api.Failure(req.ID, "handoff_failed", "session ledger write did not finish before handoff")
		}
	}
}

// holdDisplayInput asks the displays to stop typing and waits, for a second at
// most, until the keys sent earlier are handled: nobody reads a key that comes
// after the handoff. The result lets them go on if this server does.
func (s *Server) holdDisplayInput() (resume func()) {
	clients := s.displayClients()
	answers, waiting := make(chan struct{}, len(clients)), 0
	s.app.Do(func() {
		for _, c := range clients {
			if c.holdsInput {
				c.heldAnswer, c.inputHeld, c.heldRefused = answers, false, false
				c.unanswered++
				c.post(clientMsg{Type: "input_hold"})
				waiting++
			}
		}
	})
	for timeout := time.After(time.Second); waiting > 0; waiting-- {
		select {
		case <-answers:
		case <-timeout:
			waiting = 0
		}
	}
	return func() {
		for _, c := range clients {
			if c.holdsInput && !s.handedOff {
				s.app.Do(func() { c.post(c.heldMsg(s.app, "input_resume")) })
			}
		}
	}
}

func (s *Server) transferHandoff(ctx context.Context, exe string, p api.ServerLiveHandoffParams, times *handoffTimes) (err error) {
	apiListener, ok := s.apiLn.(*net.UnixListener)
	if !ok {
		return fmt.Errorf("cannot hand off API listener of type %T", s.apiLn)
	}
	clientListener, ok := s.clientLn.(*net.UnixListener)
	if !ok {
		return fmt.Errorf("cannot hand off client listener of type %T", s.clientLn)
	}
	// Drain old disk writes before the importer can publish state. Rollback
	// reopens normal writing; success retires every captured old generation.
	s.saveWriteMu.Lock()
	defer s.saveWriteMu.Unlock()
	s.flushClosedSpaces()
	// The importer must not replay a notice already written by the retiring
	// server whose delivery acknowledgement is still in flight.
	s.mailDelivery.Lock()
	defer s.mailDelivery.Unlock()
	if err := s.retryMailAcknowledgementsLocked(); err != nil {
		return fmt.Errorf("mail acknowledgement pending: %w", err)
	}
	times.done("finish saves")
	s.sup.OnHandoffStage(times.done)
	paneIDs, files, err := s.sup.PauseAndDupHandoffContext(ctx)
	s.sup.OnHandoffStage(nil)
	if err != nil {
		return err
	}
	times.record.Panes = len(paneIDs)
	transferred := false
	var guardState []runtime.GuardCheckpoint
	defer func() {
		for _, f := range files {
			f.Close()
		}
		if !transferred {
			if restore := s.sup.RestoreGuardState(guardState); restore != nil {
				err = fmt.Errorf("%w; guard rollback failed: %w", err, restore)
			}
			s.sup.ResumeHandoff()
		}
	}()
	guardState, err = s.sup.CaptureGuardState()
	if err != nil {
		return err
	}
	syscall.ForkLock.RLock()
	pairs, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_STREAM, 0)
	if err != nil {
		syscall.ForkLock.RUnlock()
		return err
	}
	unix.CloseOnExec(pairs[0])
	unix.CloseOnExec(pairs[1])
	syscall.ForkLock.RUnlock()
	parent := os.NewFile(uintptr(pairs[0]), "handoff-control")
	child := os.NewFile(uintptr(pairs[1]), "handoff-control")
	defer child.Close()
	control, err := net.FileConn(parent)
	parent.Close()
	if err != nil {
		return err
	}
	defer control.Close()
	deadline, _ := ctx.Deadline()
	_ = control.SetDeadline(deadline)
	enc, dec := gob.NewEncoder(control), gob.NewDecoder(control)
	apiFile, err := exportListener(apiListener)
	if err != nil {
		return err
	}
	defer apiFile.Close()
	clientFile, err := exportListener(clientListener)
	if err != nil {
		return err
	}
	defer clientFile.Close()
	cmd := childenv.Command(exe, "--session", s.session, "server", "--handoff-import")
	cmd.Env = childenv.Scrub(os.Environ())
	cmd.Dir = s.cwd
	cmd.Stdout = os.Stderr
	cmd.Stderr = os.Stderr
	cmd.ExtraFiles = append([]*os.File{child, apiFile, clientFile, s.lock}, files...)
	if err = cmd.Start(); err != nil {
		var errno syscall.Errno
		if errors.As(err, &errno) {
			message := errno.Error()
			return fmt.Errorf("failed to spawn handoff import server at %s: %s (os error %d)", exe, strings.ToUpper(message[:1])+message[1:], uintptr(errno))
		}
		return fmt.Errorf("failed to spawn handoff import server at %s: %w", exe, err)
	}
	child.Close()
	processDone := make(chan error, 1)
	go func() { processDone <- cmd.Wait() }()
	defer func() {
		if !transferred {
			_ = cmd.Process.Kill()
			<-processDone //nolint:errcheck // a killed import server exits with an error by design
		}
	}()
	var identity handoffIdentity
	if err = dec.Decode(&identity); err != nil {
		return handoffStreamError(err)
	}
	times.done("start new server")
	if p.ExpectedProtocol != nil && identity.Protocol != int(*p.ExpectedProtocol) || p.ExpectedVersion != nil && identity.Version != *p.ExpectedVersion || identity.Protocol != api.Protocol {
		return fmt.Errorf("handoff stream closed while reading line")
	}
	useCompact := identity.CompactHistoryVersion == vt.CompactHandoffVersion
	s.sup.OnHandoffStage(times.done)
	panes, err := s.sup.PackHandoffContext(ctx, paneIDs, useCompact)
	s.sup.OnHandoffStage(nil)
	if err != nil {
		return err
	}
	for _, pane := range panes {
		times.record.TerminalBytes += len(pane.Terminal)
	}
	state := handoffState{App: s.app.HandoffState(), Panes: panes, PaneMetadata: s.paneMetadata, WorkspaceMetadata: s.workspaceMetadata, ReportSources: s.reportSources, PluginPanes: s.pluginPanes, ObservedStart: s.observedStart, LastStatus: s.lastStatus, LastAgent: s.lastAgent, NotifyLast: s.notifyLast, LastAttention: s.lastAttention, Journal: s.journal, Browser: s.browser.handoffSnapshot()}
	s.pluginQueueMu.Lock()
	state.PluginEvents = append([]pluginEventWork(nil), s.pluginQueue...)
	s.pluginQueueMu.Unlock()
	s.guardBridgeMu.Lock()
	pruneGuardBridgeProcesses(s.guardBridges)
	state.GuardBridges = maps.Clone(s.guardBridges)
	state.GuardPaneEntered = maps.Clone(s.guardPaneEntered)
	s.guardBridgeMu.Unlock()
	state.PendingClipboard = s.pendingClipboard
	state.AgentLaunches = map[int]launchTransfer{}
	for id, l := range s.agentLaunches {
		state.AgentLaunches[id] = launchTransfer{l.started, l.readySince}
	}
	if handoffTestBeforeSendState != nil {
		handoffTestBeforeSendState(&state)
	}
	if err = enc.Encode(state); err != nil {
		return err
	}
	times.done("send state")
	var result handoffResult
	if err = dec.Decode(&result); err != nil {
		return handoffStreamError(err)
	}
	times.done("restore panes in new server")
	if result.State != "ready" {
		return fmt.Errorf("handoff import failed: %s", result.Error)
	}
	// Stop accepting on old descriptors; File duplicates remain available for rollback.
	apiListener.SetUnlinkOnClose(false)
	clientListener.SetUnlinkOnClose(false)
	s.apiLn.Close()
	s.clientLn.Close()
	restartListeners := func() {
		s.apiLn, _ = net.FileListener(apiFile)
		s.clientLn, _ = net.FileListener(clientFile)
		if s.apiLn != nil {
			go s.apiLoop()
		}
		if s.clientLn != nil {
			go s.clientLoop()
		}
	}
	if err = enc.Encode(handoffResult{State: "commit"}); err != nil {
		restartListeners()
		return err
	}
	if handoffTestAfterCommit != nil {
		handoffTestAfterCommit(files)
	}
	if err = dec.Decode(&result); err != nil {
		restartListeners()
		return handoffStreamError(err)
	}
	times.done("run new server")
	if result.State != "running" {
		restartListeners()
		return fmt.Errorf("handoff import failed: %s", result.Error)
	}
	if handoffTestAfterRunning != nil {
		handoffTestAfterRunning(s, control)
	}
	// The final message must not inherit the transfer deadline: a send
	// that fails because "running" came just before it would drop the
	// accepted input (FixFinalDeadline). The fresh deadline ends before the
	// importer stops waiting for this message (handoffFinalWait), so a
	// failure below is seen while the importer still waits and can be
	// killed before it serves.
	_ = control.SetDeadline(time.Now().Add(handoffWait))
	// Direct attachments and delayed pane input use s.mu while admitting
	// keys; closing stops new admissions, so the copy sent below is all
	// the pending input. Hold s.mu until it is taken.
	// Mail writes the PTY writers accepted are carried to the importer,
	// which acknowledges them once written there (FixHandoffAck). Resolve
	// them before holding s.mu; mailDelivery is held, so no completion can
	// acknowledge one here in between.
	mail, mailPending := s.handOffMailLocked(handoffMailResolveWait)
	s.keepMailAcksForLegacyImporterLocked(identity, mailPending)
	s.mu.Lock()
	closing := s.closing.Swap(2)
	inputTimes := s.sup.MailInputTimes()
	idleActivities := s.sup.IdleActivities()
	pendingInputs := s.sup.PendingInputs()
	if handoffTestBeforeFinal != nil {
		handoffTestBeforeFinal(control)
	}
	if err = enc.Encode(handoffResult{State: "mail_input_times", MailInputTimes: inputTimes, IdleActivities: idleActivities, PendingInputs: pendingInputs, Mail: mail}); err != nil {
		// The importer never got its go; it is killed before the control
		// socket closes, and this server keeps the input and writes it,
		// and acknowledges its own mail writes again.
		s.undoMailHandOffLocked(mailPending)
		s.closing.Store(closing)
		s.mu.Unlock()
		restartListeners()
		return fmt.Errorf("handoff final message: %w", err)
	}
	for id, taken := range s.sup.TakePendingInputs() {
		if len(taken) != len(pendingInputs[id]) {
			fmt.Fprintf(os.Stderr, "ikesu: live handoff: pane %d accepted %d input bytes after the final message\n", id, len(taken)-len(pendingInputs[id]))
		}
	}
	s.mu.Unlock()
	transferred = true
	s.saveClosed = true
	s.handedOff = true
	s.handoffReplied = make(chan struct{})
	s.stopDecisions()
	// Runs on the app loop: queue and detach only; liveHandoff waits for the
	// writes after the loop is released.
	s.closeClientsAsync("restart")
	s.sup.ReleaseHandoff()
	s.app.RetireHandoff()
	return nil
}
func handoffStreamError(err error) error {
	if os.IsTimeout(err) {
		return fmt.Errorf("timed out waiting for handoff import connection")
	}
	return fmt.Errorf("handoff stream closed while reading line")
}

// A legacy sender checkpoints only the current link. The importer must put
// the on-disk protection in place before rebinding any of the imported panes.
func (in *handoffImport) holdGuardPruning() (func(), error) {
	for _, pane := range in.State.Panes {
		if g := pane.Guard; g != nil && g.Injected && !g.ConfigDisabled && g.Config.Active() {
			return guard.HoldGenerationPruning(g.Root)
		}
	}
	return func() {}, nil
}

func (s *Server) restoreLive(in *handoffImport, socket string) error {
	if err := s.sup.ImportHandoff(in.State.Panes, in.Files); err != nil {
		return err
	}
	// Older gob reports omit Source; restore it without treating this as a new report.
	for pid, report := range in.State.App.Reported {
		if report.Source == "" {
			report.Source = in.State.ReportSources[pid]
			in.State.App.Reported[pid] = report
		}
	}
	s.app.RestoreHandoff(in.State.App)
	s.guardBridges = in.State.GuardBridges
	s.guardPaneEntered = in.State.GuardPaneEntered
	s.paneMetadata, s.workspaceMetadata, s.reportSources = in.State.PaneMetadata, in.State.WorkspaceMetadata, in.State.ReportSources
	for pid := range s.paneMetadata {
		if s.sup.Get(pid) != nil {
			s.app.InvalidatePaneMetadata(pid)
		}
	}
	s.pluginQueueMu.Lock()
	s.pluginQueue = append(s.pluginQueue, in.State.PluginEvents...)
	s.pluginQueueMu.Unlock()
	s.pluginPanes, s.observedStart = in.State.PluginPanes, in.State.ObservedStart
	s.lastStatus, s.lastAgent, s.notifyLast, s.lastAttention = in.State.LastStatus, in.State.LastAgent, in.State.NotifyLast, in.State.LastAttention
	s.journal = in.State.Journal
	s.browser.restoreHandoff(in.State.Browser, s.app.State().BrowserOpen)
	s.pendingClipboard = in.State.PendingClipboard
	s.agentLaunches = map[int]*agentLaunch{}
	for id, l := range in.State.AgentLaunches {
		s.agentLaunches[id] = &agentLaunch{l.Started, l.ReadySince}
	}
	if err := in.Encoder.Encode(handoffResult{State: "ready"}); err != nil {
		return err
	}
	var result handoffResult
	if err := in.Decoder.Decode(&result); err != nil {
		return err
	}
	if result.State != "commit" {
		return fmt.Errorf("handoff not committed")
	}
	// The PTY pumps start after the retiring server accepted "running"
	// (runEndpointWithClock); a rollback before that must find every byte
	// of output still unread.
	return s.sup.RebindGuardSocket(socket)
}
