package runtime

import (
	"context"
	"fmt"
	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/guard"
	"github.com/kazuph/ikesu/internal/kitty"
	"golang.org/x/sys/unix"
	"maps"
	"os"
	"sort"
	"sync"
	"sync/atomic"
	"time"
)

type PaneTransfer struct {
	Graphics                    *kitty.Store
	GraphicsEnabled             bool
	CellWidth, CellHeight       int
	ID, PID                     int
	ShellStart                  string
	Cwd                         string
	Argv                        []string
	Terminal                    []byte
	Snapshot                    Snapshot
	AgentOverride, GuardStarted string
	Modes                       map[ansi.Mode]bool
	Guard                       *guard.Transfer
	Read                        *readTransfer
	TapState                    int
	TapBody                     []byte
	Clipboard                   []string
	LastMailExternalInput       int64
	IdleActivityAt              time.Time
	IdleActivitySeq             uint64
}

func (p *Pane) startPump() {
	p.startPumpWithTiming(pumpBatchWait, pumpStreamGap)
}

// Timing belongs to this pump: a terminated supervisor's reader may still
// be draining while another pane starts with different test timings.
func (p *Pane) startPumpWithTiming(batchWait, streamGap time.Duration) {
	p.pumpDone = make(chan struct{})
	p.pauseSignal = make(chan struct{})
	go func() {
		defer close(p.pumpDone)
		p.mu.Lock()
		pending := p.clipboard
		p.clipboard = nil
		p.mu.Unlock()
		p.deliverClipboard(pending, true)
		p.pumpPTYToEmu(batchWait, streamGap)
		if p.importedPID != 0 && !p.pausing.Load() && !p.retired.Load() {
			p.importedExited.Store(true)
			p.mu.Lock()
			p.dead = true
			p.mu.Unlock()
			p.endProcessWatch()
			if p.guard != nil {
				_ = p.guard.Close()
			}
			p.notify(EventExited)
			p.closeExited()
		}
	}()
}
func (s *Supervisor) PauseHandoff() ([]PaneTransfer, []*os.File, error) {
	return s.PauseHandoffContext(context.Background())
}

func (s *Supervisor) PauseHandoffContext(ctx context.Context) ([]PaneTransfer, []*os.File, error) {
	ids, files, err := s.PauseAndDupHandoffContext(ctx)
	if err != nil {
		return nil, nil, err
	}
	states, err := s.PackHandoffContext(ctx, ids, false)
	if err != nil {
		for _, f := range files {
			f.Close()
		}
		s.ResumeHandoff()
		return nil, nil, err
	}
	return states, files, nil
}

// PauseAndDupHandoffContext pauses all pane pumps and PTY writers and
// duplicates each pane's PTY descriptor, allowing the caller to spawn the
// importer and negotiate handoff capabilities before serializing terminal data.
func (s *Supervisor) PauseAndDupHandoffContext(ctx context.Context) ([]int, []*os.File, error) {
	if err := s.flushGuardSync(ctx); err != nil {
		return nil, nil, err
	}
	s.mu.Lock()
	ids := make([]int, 0, len(s.panes))
	for id := range s.panes {
		ids = append(ids, id)
	}
	s.mu.Unlock()
	sort.Ints(ids)
	var files []*os.File
	fail := func(err error) ([]int, []*os.File, error) {
		for _, f := range files {
			f.Close()
		}
		s.ResumeHandoff()
		return nil, nil, err
	}
	for _, id := range ids {
		if err := ctx.Err(); err != nil {
			return fail(err)
		}
		p := s.Get(id)
		if !p.pausing.CompareAndSwap(false, true) {
			return fail(fmt.Errorf("pane %d is already pausing", id))
		}
		close(p.pauseSignal)
		if _, err := p.wakeWrite.Write([]byte{1}); err != nil {
			return fail(fmt.Errorf("pause PTY: %w", err))
		}
		select {
		case <-p.pumpDone:
		case <-ctx.Done():
			return fail(ctx.Err())
		}
	}
	// The app loop cannot consume queued clipboard events while it is handing
	// off. Move them ahead of each pane's unsent events before snapshotting.
	queued := make(map[*Pane][]string)
	var other []Event
	for n := len(s.events); n > 0; n-- {
		e := <-s.events
		if e.Kind == EventClipboard && s.Get(e.Pane) == e.Source {
			queued[e.Source] = append(queued[e.Source], e.Data)
		} else {
			other = append(other, e)
		}
	}
	for p, values := range queued {
		p.mu.Lock()
		p.clipboard = append(values, p.clipboard...)
		p.mu.Unlock()
	}
	for _, e := range other {
		select {
		case s.events <- e:
		default:
			if e.Source != nil && (e.Kind == EventChanged || e.Kind == EventExited) {
				e.Source.keepMissedChange(e.Kind)
			}
		}
	}
	for _, id := range ids {
		if err := ctx.Err(); err != nil {
			return fail(err)
		}
		p := s.Get(id)
		if err := p.pauseWriterForHandoff(); err != nil {
			return fail(err)
		}
		fd, err := unix.FcntlInt(uintptr(p.ptyFD), unix.F_DUPFD_CLOEXEC, 0)
		if err != nil {
			return fail(err)
		}
		files = append(files, os.NewFile(uintptr(fd), "handoff-pty"))
	}
	s.handoffStage("pause panes")
	return ids, files, nil
}

// PackHandoffContext serializes the paused panes identified by ids. When
// compactHistory is true, scrollback rows are encoded in compact binary form.
func (s *Supervisor) PackHandoffContext(ctx context.Context, ids []int, compactHistory bool) ([]PaneTransfer, error) {
	states := make([]PaneTransfer, len(ids))
	err := eachPaneAtOnce(len(ids), func(i int) (err error) {
		if err := ctx.Err(); err != nil {
			return err
		}
		states[i], err = s.Get(ids[i]).packStateForHandoff(compactHistory)
		return err
	})
	if err == nil {
		err = ctx.Err() // canceled while the last panes were packed
	}
	if err != nil {
		return nil, err
	}
	s.handoffStage("pack panes")
	return states, nil
}

// handoffPanesAtOnce bounds how many panes are packed or restored together.
// Four take 40% of the time of one after another; more hardly help and hold
// more unfinished copies (44 panes with 62,582 full rows, 10 cores).
const handoffPanesAtOnce = 4

// eachPaneAtOnce runs do for every index, a few together. After a failure no
// further one starts, and the error is the first in pane order.
func eachPaneAtOnce(n int, do func(i int) error) error {
	errs := make([]error, n)
	var next atomic.Int64
	var failed atomic.Bool
	var workers sync.WaitGroup
	for range min(n, handoffPanesAtOnce) {
		workers.Go(func() {
			for !failed.Load() {
				i := int(next.Add(1)) - 1
				if i >= n {
					return
				}
				if errs[i] = do(i); errs[i] != nil {
					failed.Store(true)
				}
			}
		})
	}
	workers.Wait()
	for _, err := range errs {
		if err != nil {
			return err
		}
	}
	return nil
}

// packStateForHandoff copies one paused pane's state. The caller has already
// paused the pane's PTY writer and duplicated its PTY descriptor.
func (p *Pane) packStateForHandoff(compactHistory bool) (PaneTransfer, error) {
	p.mu.Lock()
	var terminal []byte
	var err error
	if compactHistory {
		terminal, err = p.emu.MarshalHandoffCompact()
	} else {
		terminal, err = p.emu.MarshalHandoff()
	}
	if err != nil {
		p.mu.Unlock()
		return PaneTransfer{}, err
	}
	v := PaneTransfer{ID: p.ID, PID: p.ShellPID(), Cwd: p.cwd, Argv: p.spawnArgv, Terminal: terminal, AgentOverride: p.agentOverride, GuardStarted: p.guardStarted, Modes: p.modes, Read: p.read.transfer()}
	v.ShellStart = p.shellStart
	v.Graphics, v.GraphicsEnabled, v.CellWidth, v.CellHeight = p.graphics, p.graphicsEnabled, p.cellWidth, p.cellHeight
	v.TapState, v.TapBody, v.Clipboard = int(p.tap.state), p.tap.body, p.clipboard
	if p.guard != nil {
		g := p.guard.Transfer()
		v.Guard = &g
	}
	p.mu.Unlock()
	v.LastMailExternalInput = p.lastMailExternalInput.Load()
	v.IdleActivityAt, v.IdleActivitySeq = p.IdleActivity()
	v.Snapshot = p.Snapshot()
	return v, nil
}

// OnHandoffStage, when set, is told the name of each finished stage.
func (s *Supervisor) OnHandoffStage(report func(string)) { s.handoffReport = report }

func (s *Supervisor) handoffStage(name string) {
	if s.handoffReport != nil {
		s.handoffReport(name)
	}
}

func (s *Supervisor) ResumeHandoff() {
	s.mu.Lock()
	for _, p := range s.panes {
		if !p.pausing.Load() {
			continue
		}
		done := p.pumpDone
		select {
		case <-done:
			s.resumePaneLocked(p)
		default:
			go func(p *Pane, done <-chan struct{}) {
				<-done
				s.mu.Lock()
				defer s.mu.Unlock()
				if s.panes[p.ID] == p && p.pumpDone == done && p.pausing.Load() {
					s.resumePaneLocked(p)
				}
			}(p, done)
		}
	}
	s.mu.Unlock()
}

func (s *Supervisor) resumePaneLocked(p *Pane) {
	if ptyReadyNow(p.wakeFD) {
		_, _ = p.wakeRead.Read(make([]byte, 1))
	}
	p.pausing.Store(false)
	p.startPump()
	p.resumeWriterAfterHandoff()
}

func (s *Supervisor) ImportHandoff(states []PaneTransfer, files []*os.File) (err error) {
	if len(states) != len(files) {
		return fmt.Errorf("handoff PTY count mismatch")
	}
	panes := make([]*Pane, len(states))
	defer func() {
		if err == nil {
			return
		}
		for _, p := range panes { // the supervisor does not own them yet
			if p != nil {
				p.closePTY()
			}
		}
	}()
	for i, v := range states {
		panes[i] = s.newPane(v.ID, v.Cwd, 1, 1)
		if err := panes[i].installPTY(files[i]); err != nil {
			return err
		}
	}
	// The packed panes can be hundreds of megabytes: let go of each one once it
	// is restored.
	if err := eachPaneAtOnce(len(states), func(i int) error {
		data := states[i].Terminal
		states[i].Terminal = nil
		return panes[i].emu.UnmarshalHandoff(data)
	}); err != nil {
		return err
	}
	for i, v := range states {
		p := panes[i]
		p.lastMailExternalInput.Store(v.LastMailExternalInput)
		p.RestoreIdleActivity(v.IdleActivityAt, v.IdleActivitySeq)
		p.importedPID = v.PID
		p.shellStart = v.ShellStart
		if p.shellStart == "" && v.PID > 1 {
			// Older handoff payloads did not include a process generation.
			// Establish it only when the live process owns this transferred PTY.
			p.shellStart, _ = legacyShellStart(p.ptyFD, v.PID)
		}
		p.spawnArgv = v.Argv
		p.agentOverride, p.guardStarted, p.modes = v.AgentOverride, v.GuardStarted, v.Modes
		p.graphics, p.graphicsEnabled, p.cellWidth, p.cellHeight = v.Graphics, v.GraphicsEnabled, v.CellWidth, v.CellHeight
		if p.graphics != nil {
			p.emu.SetScrollCallback(p.scrollGraphics)
		}
		p.read = v.Read.restore()
		p.tap = oscTap{state: oscState(v.TapState), body: v.TapBody}
		p.clipboard = v.Clipboard
		if p.read != nil {
			p.emu.Scrollback().OnDrop = p.read.dropHistory
		}
		q := v.Snapshot
		p.fgPID, p.procName, p.agentID, p.procCwd = q.FgPID, q.ProcName, q.AgentID, q.Cwd
		p.oscTitle, p.oscProgress, p.programStatus, p.altScreen = q.OSCTitle, q.OSCProgress, maps.Clone(q.ProgramStatus), q.AltScreen
		p.mouseTracking, p.mouseMotion, p.appCursorKeys = q.MouseTracking, q.MouseMotion, q.AppCursorKeys
		p.cursor, p.scrollbarVisible, p.dead = q.Cursor, q.ScrollbarVisible, q.Dead
		p.importedExited.Store(q.Dead)
		if q.Dead {
			p.closeExited()
		}
		p.revision.Store(q.Revision)
		if v.Guard != nil {
			p.guard = guard.Import(*v.Guard)
		}
		s.panes[v.ID] = p
	}
	return nil
}
func (s *Supervisor) StartImported() {
	for _, p := range s.panes {
		p.beginProcessWatch()
		p.startPump()
		p.startPTYWriter()
	}
}

// ReleaseHandoff drops our copies without signalling processes or deleting markers.
func (s *Supervisor) ReleaseHandoff() {
	s.stopGuardWorker()
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, p := range s.panes {
		p.retired.Store(true)
		p.closePTY()
		p.emu.Close()
	}
	s.panes = map[int]*Pane{}
}

// ShellPID returns the pid of the pane's shell process, or 0.
func (p *Pane) ShellPID() int {
	if p.importedPID != 0 {
		return p.importedPID
	}
	if p.cmd == nil || p.cmd.Process == nil {
		return 0
	}
	return p.cmd.Process.Pid
}

// ShellIdentity is recorded when the pane is spawned and retained on handoff.
func (p *Pane) ShellIdentity() (int, string) { return p.ShellPID(), p.shellStart }

// GuardMarkerPath と GuardRoot は、このペインの guard の目印ファイルと状態のフォルダ（guard が無ければ空）。
// セッションごとにフォルダが違い、引き継いだ古いペインは前の場所のままなので、ペインから読む。
func (p *Pane) GuardMarkerPath() string {
	if p == nil || p.guard == nil {
		return ""
	}
	_, marker := p.guard.Paths()
	return marker
}

func (p *Pane) GuardRoot() string {
	if p == nil || p.guard == nil {
		return ""
	}
	root, _ := p.guard.Paths()
	return root
}

func (p *Pane) killProcess() {
	if p.cmd != nil && p.cmd.Process != nil {
		_ = unix.Kill(-p.cmd.Process.Pid, unix.SIGHUP)
		_ = p.cmd.Process.Kill()
	} else if p.importedPID != 0 && !p.importedExited.Load() {
		_ = unix.Kill(-p.importedPID, unix.SIGHUP)
		_ = unix.Kill(p.importedPID, unix.SIGKILL)
	}
}

// TakePendingInputs ends this server's input for every pane and returns the
// accepted bytes not yet written, for the next server to write first. It runs
// after the next server is running; input accepted after this is refused.
func (s *Supervisor) TakePendingInputs() map[int][]byte {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := map[int][]byte{}
	for id, p := range s.panes {
		if b := p.takePendingInput(); len(b) > 0 {
			out[id] = b
		}
	}
	return out
}

// PendingInputs copies every accepted byte not yet written, per pane,
// without ending this server's input. A handoff sends the copy first and
// calls TakePendingInputs only once the next server has it.
func (s *Supervisor) PendingInputs() map[int][]byte {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := map[int][]byte{}
	for id, p := range s.panes {
		if b := p.writer.pending(); len(b) > 0 {
			out[id] = b
		}
	}
	return out
}

// RestorePendingInputs writes input carried from the previous server ahead
// of anything this server has accepted since.
func (s *Supervisor) RestorePendingInputs(inputs map[int][]byte) {
	s.RestorePendingInputsDone(inputs)
}

// RestorePendingInputsDone is RestorePendingInputs that also reports, per
// pane, when the carried bytes were written (nil) or why they were not. A
// pane missing here has no entry: its carried bytes are never written.
func (s *Supervisor) RestorePendingInputsDone(inputs map[int][]byte) map[int]<-chan error {
	s.mu.Lock()
	defer s.mu.Unlock()
	dones := make(map[int]<-chan error, len(inputs))
	for id, b := range inputs {
		if p := s.panes[id]; p != nil {
			done := make(chan error, 1)
			p.writer.prepend(b, done)
			dones[id] = done
		}
	}
	return dones
}

// MailInputTimes captures admitted keys after the terminal snapshot.
func (s *Supervisor) MailInputTimes() map[int]int64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	times := make(map[int]int64, len(s.panes))
	for id, pane := range s.panes {
		times[id] = pane.lastMailExternalInput.Load()
	}
	return times
}

// RestoreMailInputTimes conservatively starts the quiet period when a time is missing.
func (s *Supervisor) RestoreMailInputTimes(times map[int]int64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := time.Now().UnixNano()
	for id, pane := range s.panes {
		at := times[id]
		if at == 0 {
			at = now
		}
		pane.lastMailExternalInput.Store(at)
	}
}

// IdleActivityTransfer is the last admitted activity at the handoff barrier.
type IdleActivityTransfer struct {
	At       time.Time
	Sequence uint64
}

func (s *Supervisor) IdleActivities() map[int]IdleActivityTransfer {
	s.mu.Lock()
	defer s.mu.Unlock()
	result := make(map[int]IdleActivityTransfer, len(s.panes))
	for id, p := range s.panes {
		at, seq := p.IdleActivity()
		result[id] = IdleActivityTransfer{At: at, Sequence: seq}
	}
	return result
}

func (s *Supervisor) RestoreIdleActivities(values map[int]IdleActivityTransfer) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for id, p := range s.panes {
		value := values[id]
		p.RestoreIdleActivity(value.At, value.Sequence)
	}
}
