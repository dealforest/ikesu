package server

import (
	"bytes"
	"errors"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/charmbracelet/x/ansi"

	"github.com/kazuph/ikesu/internal/agyview"
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/dispatch"
	"github.com/kazuph/ikesu/internal/runtime"
	"github.com/kazuph/ikesu/internal/screenprompt"
)

// Durable mail is persisted by global pane ID and acknowledged after PTY writes.
// The jobs room batches notifications; ordinary mail submits each body in order.

// mailWrite is one unit of work for the serialized delivery worker.
type mailWrite struct {
	pane    int
	owner   *runtime.Pane
	payload []byte
	// regular mail: mark this dispatch delivered on write completion.
	msgID        int64
	codexSession string
	// job mail batch: mark exactly the message ids whose bodies were
	// written. Marking by room+recipient would race a completion that
	// arrives between payload assembly and write completion — it would
	// be flagged delivered without ever reaching the pane.
	msgIDs  []int64
	room    string
	toAgent string
}

type mailDeferredPane struct {
	owner    *runtime.Pane
	sequence uint64
}

// deferMailForPane records work that must be retried without sweeping other panes.
func (s *Server) deferMailForPane(pid int, pane *runtime.Pane) {
	if pane == nil {
		return
	}
	s.mailMu.Lock()
	defer s.mailMu.Unlock()
	if s.mailDeferred == nil {
		s.mailDeferred = make(map[int]mailDeferredPane)
	}
	s.mailDeferredSeq++
	s.mailDeferred[pid] = mailDeferredPane{owner: pane, sequence: s.mailDeferredSeq}
}

func (s *Server) readyDeferredMailPanes() []int {
	s.mailMu.Lock()
	snapshot := make(map[int]mailDeferredPane, len(s.mailDeferred))
	for pid, entry := range s.mailDeferred {
		snapshot[pid] = entry
	}
	s.mailMu.Unlock()
	var ready []int
	for pid, entry := range snapshot {
		current := s.sup.Get(pid)
		if current == entry.owner && current.MailInputActive() {
			continue
		}
		s.mailMu.Lock()
		if s.mailDeferred[pid] == entry {
			delete(s.mailDeferred, pid)
			if current == entry.owner {
				ready = append(ready, pid)
			}
		}
		s.mailMu.Unlock()
	}
	return ready
}

// mailWorker serializes all mailbox PTY writes so message order and
// write-completion tracking stay consistent even when several API
// requests flush the same pane concurrently.
func (s *Server) mailWorker() {
	tick := time.NewTicker(jobActiveRefresh)
	defer tick.Stop()
	pending := make(map[int][]mailWrite)
	finish := func(w mailWrite, written bool, err error) bool {
		if errors.Is(err, runtime.ErrMailInputActive) {
			s.deferMailForPane(w.pane, w.owner)
			return false
		}
		if written && err == nil {
			return true // completeMailWrite finishes it
		}
		if written && err != nil {
			fmt.Fprintf(os.Stderr, "ikesu mail acknowledgement: %v\n", err)
			return true
		}
		if err != nil {
			s.failMissingJobWrite(w)
		}
		s.mailDone(w)
		return true
	}
	deliver := func(w mailWrite) bool {
		written, err := s.deliverMailWrite(w)
		return finish(w, written, err)
	}
	for {
		select {
		case w, ok := <-s.mailCh:
			if !ok {
				return
			}
			if len(pending[w.pane]) > 0 || !deliver(w) {
				pending[w.pane] = append(pending[w.pane], w)
			}
		case <-tick.C:
			s.mailDelivery.Lock()
			hadPending := len(s.mailAwaitingAck) > 0
			err := s.retryMailAcknowledgementsLocked()
			s.mailDelivery.Unlock()
			if err != nil {
				fmt.Fprintf(os.Stderr, "ikesu mail acknowledgement: %v\n", err)
			}
			for pane, writes := range pending {
				if len(writes) > 0 && s.sup.Get(pane) == writes[0].owner && writes[0].owner.MailInputActive() {
					continue
				}
				for len(writes) > 0 {
					w := writes[0]
					var allowed bool
					s.app.Do(func() {
						if s.sup.Get(pane) == w.owner {
							status := s.app.PaneStatusKey(pane)
							if w.codexSession != "" {
								status = s.app.PaneAgentStatusKey(pane)
							}
							if !regularMailCanSubmit(status) {
								return
							}
						}
						allowed = true
					})
					if !allowed || !deliver(w) {
						break
					}
					writes = writes[1:]
				}
				if len(writes) == 0 {
					delete(pending, pane)
				} else {
					pending[pane] = writes
				}
			}
			if hadPending && err == nil {
				s.app.Do(s.flushAllMail)
			} else {
				for _, pid := range s.readyDeferredMailPanes() {
					s.app.Do(func() { s.flushMailForPane(pid) })
				}
			}
		}
	}
}

// No app-loop callback is allowed while holding the delivery fence: handoff
// acquires it on that loop. Failure handling runs after this method returns.
func (s *Server) deliverMailWrite(w mailWrite) (bool, error) {
	s.mailDelivery.Lock()
	defer s.mailDelivery.Unlock()
	if s.closing.Load() == 2 {
		return false, nil
	} // importer owns the still-queued notice
	p := s.sup.Get(w.pane)
	if p == nil || p != w.owner {
		return false, fmt.Errorf("mail destination missing")
	}
	if w.codexSession != "" {
		// Generation alone cannot distinguish two Codex conversations in one pane.
		// Recheck at the last write, including a delayed or restored mailbox flush.
		current := currentCodexSession(p)
		if current == "" && foregroundAgent(p) == "codex" {
			return false, runtime.ErrMailInputActive
		}
		if current != w.codexSession {
			store, err := s.db()
			if err != nil {
				return false, err
			}
			if err = store.FailMessage(w.msgID, "元の Codex セッションが変わりました"); err != nil {
				return false, err
			}
			return false, fmt.Errorf("Codex session changed")
		}
		visible, _ := p.ReadLines("visible", true)
		if screenprompt.Parse("codex", visible) != nil {
			return false, runtime.ErrMailInputActive
		}
	}
	// Codex-session mail is bound to its session above; everything else needs
	// a live agent foreground at the moment of the write. Read foregroundAgent
	// once so agy never bypasses HasInputBox on a transient second lookup.
	if w.codexSession == "" {
		agent := foregroundAgent(p)
		if agent == "" {
			return false, errMailTargetNotAgent
		}
		if agent == "agy" {
			visible, _ := p.ReadLines("visible", true)
			if !agyview.HasInputBox(visible) {
				return false, runtime.ErrMailInputActive
			}
		}
	}
	done, err := p.WriteMail(w.payload)
	if err != nil {
		return false, err
	}
	// The pane writer reports when every byte reached the PTY. The message is
	// marked delivered only then, outside this fence, and stays in flight
	// meanwhile so no flush writes it twice.
	// written=true with no error means accepted: completeMailWrite records
	// delivery and releases the in-flight markers when the bytes are written.
	u := s.trackUnackedMail(w)
	s.mailAckWG.Add(1)
	go func() {
		defer s.mailAckWG.Done()
		err := <-done
		u.resolve(err)
		s.completeMailWrite(w, err, u)
	}()
	return true, nil
}

// unackedMailWrite is a write the PTY writer accepted. result is set once
// the writer reports it (written, handed to the next server, or not written).
type unackedMailWrite struct {
	w        mailWrite
	resolved chan struct{}
	result   error
	// ackedAtHandoff is set under mailDelivery when a handoff to a legacy
	// importer acknowledged this write; its completion only clears markers.
	ackedAtHandoff bool
}

func (u *unackedMailWrite) resolve(err error) {
	u.result = err
	close(u.resolved)
}

func (s *Server) trackUnackedMail(w mailWrite) *unackedMailWrite {
	u := &unackedMailWrite{w: w, resolved: make(chan struct{})}
	s.mailMu.Lock()
	if s.mailUnacked == nil {
		s.mailUnacked = make(map[*unackedMailWrite]struct{})
	}
	s.mailUnacked[u] = struct{}{}
	s.mailMu.Unlock()
	return u
}

func (s *Server) untrackUnackedMail(u *unackedMailWrite) {
	if u == nil {
		return
	}
	s.mailMu.Lock()
	delete(s.mailUnacked, u)
	s.mailMu.Unlock()
}

// handedOffMail is one accepted but unacknowledged mail write given to the
// importer of a live handoff. Transferred writes were still unwritten and
// move with the pane's pending input; the others were written here.
type handedOffMail struct {
	Pane         int
	MsgID        int64
	MsgIDs       []int64
	Room         string
	ToAgent      string
	CodexSession string
	Transferred  bool
}

// handOffMailLocked runs with mailDelivery held, after the pane writers gave
// their unwritten input to the importer (TakePendingInputs). From now on this
// server acknowledges none of its accepted writes: the importer marks each one
// delivered only once it is written (in the importer for transferred bytes),
// so a pane that closes first leaves the message undelivered.
func (s *Server) handOffMailLocked(wait time.Duration) ([]handedOffMail, []*unackedMailWrite) {
	s.mailHandedOff = true
	s.mailMu.Lock()
	pending := make([]*unackedMailWrite, 0, len(s.mailUnacked))
	for u := range s.mailUnacked {
		pending = append(pending, u)
	}
	s.mailUnacked = nil
	s.mailMu.Unlock()
	// One deadline for all writes: a channel closed when it passes, so every
	// later wait sees it (a timer's channel fires once, which left the
	// second unresolved write waiting forever with the app loop held).
	expired := make(chan struct{})
	deadline := time.AfterFunc(wait, func() { close(expired) })
	defer deadline.Stop()
	var out []handedOffMail
	for _, u := range pending {
		transferred := true // unresolved: its bytes cannot have been written here
		resolved := false
		select {
		case <-u.resolved: // prefer a known result over an expired wait
			resolved = true
		default:
			select {
			case <-u.resolved:
				resolved = true
			case <-expired:
			}
		}
		if resolved {
			if u.result != nil && !errors.Is(u.result, runtime.ErrPTYInputTransferred) {
				continue // not written anywhere; it stays queued
			}
			transferred = u.result != nil
		}
		out = append(out, handedOffMail{Pane: u.w.pane, MsgID: u.w.msgID, MsgIDs: u.w.msgIDs, Room: u.w.room, ToAgent: u.w.toAgent, CodexSession: u.w.codexSession, Transferred: transferred})
	}
	return out, pending
}

// undoMailHandOffLocked reverses handOffMailLocked when the final handoff
// message could not be sent: this server keeps serving, so it acknowledges
// its own writes again. It runs with mailDelivery held, so no completion
// has observed mailHandedOff in between.
func (s *Server) undoMailHandOffLocked(pending []*unackedMailWrite) {
	s.mailHandedOff = false
	s.mailMu.Lock()
	if s.mailUnacked == nil {
		s.mailUnacked = make(map[*unackedMailWrite]struct{})
	}
	for _, u := range pending {
		s.mailUnacked[u] = struct{}{}
	}
	s.mailMu.Unlock()
}

// keepMailAcksForLegacyImporterLocked runs with mailDelivery held, right
// after handOffMailLocked. An importer that does not announce CarriedMail
// (released up to 0.4.318) ignores handoffResult.Mail, so it would type every
// accepted write again from the ledger. This server then keeps acknowledging
// its own writes as those releases do: written here, and transferred bytes
// that the importer writes before its own input. Writes already reported are
// acknowledged now, before the final message lets the importer sweep mail.
func (s *Server) keepMailAcksForLegacyImporterLocked(importer handoffIdentity, pending []*unackedMailWrite) {
	if importer.CarriedMail {
		return
	}
	s.undoMailHandOffLocked(pending)
	for _, u := range pending {
		select {
		case <-u.resolved:
		default:
			continue // its completion acknowledges it once the writer reports
		}
		if u.result != nil && !errors.Is(u.result, runtime.ErrPTYInputTransferred) {
			continue // not written anywhere; it stays queued
		}
		if err := s.acknowledgeMailWrite(u.w); err != nil {
			fmt.Fprintf(os.Stderr, "ikesu mail acknowledgement: %v\n", err)
			continue // its completion retries it
		}
		u.ackedAtHandoff = true
	}
}

// adoptHandedOffMail runs in the importer before its first mail sweep: the
// carried writes stay in flight so no flush stages them again, and each is
// acknowledged once written (at once when the retiring server wrote it).
func (s *Server) adoptHandedOffMail(mail []handedOffMail, dones map[int]<-chan error) {
	byPane := map[int][]mailWrite{}
	for _, m := range mail {
		w := mailWrite{pane: m.Pane, owner: s.sup.Get(m.Pane), msgID: m.MsgID, msgIDs: m.MsgIDs, room: m.Room, toAgent: m.ToAgent, codexSession: m.CodexSession}
		s.mailMu.Lock()
		if w.msgID != 0 {
			s.mailInFlight[w.msgID] = true
		}
		for _, id := range w.msgIDs {
			s.mailInFlight[id] = true
		}
		if w.room != "" {
			s.jobInFlight[jobKey(w.room, w.toAgent)] = true
		}
		s.mailMu.Unlock()
		if !m.Transferred {
			s.mailAckWG.Add(1)
			go func() { defer s.mailAckWG.Done(); s.completeMailWrite(w, nil, nil) }()
			continue
		}
		byPane[m.Pane] = append(byPane[m.Pane], w)
	}
	for pane, writes := range byPane {
		done := dones[pane]
		s.mailAckWG.Add(1)
		go func() {
			defer s.mailAckWG.Done()
			err := errors.New("carried mail input was not restored")
			if done != nil {
				err = <-done
			}
			for _, w := range writes {
				s.completeMailWrite(w, err, nil)
			}
		}()
	}
}

func (s *Server) completeMailWrite(w mailWrite, err error, u *unackedMailWrite) {
	if err == nil || errors.Is(err, runtime.ErrPTYInputTransferred) {
		s.mailDelivery.Lock()
		if u != nil && u.ackedAtHandoff {
			s.untrackUnackedMail(u)
			s.mailDelivery.Unlock()
			s.mailDone(w)
			return
		}
		if s.mailHandedOff {
			// The importer of the committed handoff acknowledges it.
			s.mailDelivery.Unlock()
			return
		}
		s.untrackUnackedMail(u)
		ackErr := s.acknowledgeMailWrite(w)
		if ackErr != nil {
			s.mailAwaitingAck = append(s.mailAwaitingAck, w)
		}
		s.mailDelivery.Unlock()
		if ackErr != nil {
			fmt.Fprintf(os.Stderr, "ikesu mail acknowledgement: %v\n", ackErr)
			return
		}
		s.mailDone(w)
		return
	}
	// Not written: the message stays queued in the ledger for redelivery.
	s.untrackUnackedMail(u)
	s.failMissingJobWrite(w)
	s.mailDone(w)
}

// mailAckShutdownWait bounds how long shutdown waits for acknowledgements.
// The panes are killed first, so every waiter already has its result; the
// bound only guards a database that stopped answering.
const mailAckShutdownWait = 5 * time.Second

// closeStoreAfterMailAcks closes the store once every write the PTY writers
// finished is acknowledged, so the next server does not deliver it again.
func (s *Server) closeStoreAfterMailAcks(wait time.Duration) {
	acked := make(chan struct{})
	go func() { s.mailAckWG.Wait(); close(acked) }()
	select {
	case <-acked:
	case <-time.After(wait):
		fmt.Fprintln(os.Stderr, "ikesu mail acknowledgement: shutdown did not wait for every acknowledgement")
	}
	if s.store != nil {
		s.store.Close()
	}
}

func (s *Server) acknowledgeMailWrite(w mailWrite) error {
	store, err := s.db()
	if err != nil {
		return err
	}
	if w.msgID != 0 {
		_, err = store.MarkMessageDelivered(w.msgID)
	} else if len(w.msgIDs) > 0 {
		_, err = store.MarkDeliveredByIDs(w.msgIDs)
	}
	return err
}

// Caller holds mailDelivery. Pending writes retain their in-flight keys so
// neither a periodic flush nor another batch may write their payload again.
func (s *Server) retryMailAcknowledgementsLocked() error {
	var pending []mailWrite
	var failures []error
	for _, w := range s.mailAwaitingAck {
		if err := s.acknowledgeMailWrite(w); err != nil {
			pending = append(pending, w)
			failures = append(failures, err)
		} else {
			s.mailDone(w)
		}
	}
	s.mailAwaitingAck = pending
	return errors.Join(failures...)
}

func jobKey(room, toAgent string) string { return room + "\x00" + toAgent }

// errMailTargetNotAgent keeps typed mail queued while the pane's foreground
// process group is not a recognised agent.
var errMailTargetNotAgent = errors.New("mail destination foreground is not an agent")

// mailForegroundReady applies agent.prompt's liveness check at delivery time:
// typed mail and job notices reach only a pane whose current foreground job is
// an identified agent, never a shell left behind by an exited agent.
func mailForegroundReady(p *runtime.Pane) bool {
	return p != nil && foregroundAgent(p) != ""
}

// mailDone releases the in-flight markers of a completed write.
func (s *Server) mailDone(w mailWrite) {
	s.mailMu.Lock()
	defer s.mailMu.Unlock()
	if w.msgID != 0 {
		delete(s.mailInFlight, w.msgID)
	}
	for _, id := range w.msgIDs {
		delete(s.mailInFlight, id)
	}
	if w.room != "" {
		delete(s.jobInFlight, jobKey(w.room, w.toAgent))
	}
	s.advanceMailEpochLocked(w.pane)
}

func (s *Server) advanceMailEpochLocked(pid int) {
	if s.mailEpoch == nil {
		s.mailEpoch = make(map[int]uint64)
	}
	s.mailEpoch[pid]++
}

// enqueueMail stages one message or job batch for delivery. It returns
// false when the delivery queue is full — the message stays queued and a
// later flush retries it.
func (s *Server) enqueueMail(w mailWrite) bool {
	ok, _ := s.enqueueMailAtEpoch(w, nil)
	return ok
}

// enqueueMailAtEpoch reserves the message IDs atomically with the snapshot check.
func (s *Server) enqueueMailAtEpoch(w mailWrite, epoch *uint64) (bool, bool) {
	s.mailMu.Lock()
	if epoch != nil && s.mailEpoch[w.pane] != *epoch {
		s.mailMu.Unlock()
		return false, true
	}
	if w.msgID != 0 {
		if s.mailInFlight[w.msgID] {
			s.markMailSendLocked(w)
			s.mailMu.Unlock()
			return true, false // already staged
		}
		s.mailInFlight[w.msgID] = true
	}
	if w.room != "" {
		k := jobKey(w.room, w.toAgent)
		if s.jobInFlight[k] {
			s.markMailSendLocked(w)
			s.mailMu.Unlock()
			s.deferMailForPane(w.pane, w.owner)
			return true, false // batch for this recipient already staged
		}
		s.jobInFlight[k] = true
		for _, id := range w.msgIDs {
			s.mailInFlight[id] = true
		}
	}
	s.mailMu.Unlock()
	select {
	case s.mailCh <- w:
		s.mailMu.Lock()
		s.markMailSendLocked(w)
		s.mailMu.Unlock()
		return true, false
	default:
		s.mailDone(w)
		s.deferMailForPane(w.pane, w.owner)
		return false, false
	}
}

func (s *Server) markMailSendLocked(w mailWrite) {
	if pending := s.mailSendPending[w.msgID]; pending != nil {
		*pending = true
	}
	for _, id := range w.msgIDs {
		if pending := s.mailSendPending[id]; pending != nil {
			*pending = true
		}
	}
}

func (s *Server) mailInFlightSet() map[int64]bool {
	s.mailMu.Lock()
	defer s.mailMu.Unlock()
	out := make(map[int64]bool, len(s.mailInFlight))
	for id := range s.mailInFlight {
		out[id] = true
	}
	return out
}

// db lazily opens the shared dispatch store. After a failure the next use tries again.
func (s *Server) db() (*dispatch.Store, error) {
	if s.isPaneStarting() && !s.store.Opened() {
		return nil, dispatch.ErrNotYet // openDB would find out only after opening it
	}
	return s.openDB()
}

func (s *Server) openDB() (*dispatch.Store, error) {
	s.dbOnce.Do(func() {
		s.store = dispatch.Later(dispatch.DBPath(s.session), s.checkUncheckedPanes)
	})
	if err := s.store.EnsureOpen(); err != nil {
		return nil, err
	}
	return s.store, nil
}

// --- target resolution ---

// paneTarget is a resolved pane inside the model.
type paneTarget struct {
	pid, wsIdx, tabIdx int
}

// isAgentPane reports whether the pane has a detected or reported agent
// identity (mirrors herdr's is_agent_terminal).
func (s *Server) isAgentPane(pid int) bool {
	if rep, _, ok := s.app.Reported(pid); ok && rep != "" {
		return true
	}
	if p := s.sup.Get(pid); p != nil && p.Snapshot().AgentID != "" {
		return true
	}
	return false
}

// agentNameOf returns the pane's user-facing agent name: the manual label
// when set (pane rename / agent rename), else the detected/reported agent
// kind (herdr's effective_agent_label).
func (s *Server) agentNameOf(pid int) string {
	if label := s.app.State().PaneLabels[pid]; label != "" {
		return label
	}
	if rep, _, ok := s.app.Reported(pid); ok && rep != "" {
		return rep
	}
	if p := s.sup.Get(pid); p != nil {
		return p.Snapshot().AgentID
	}
	return ""
}

// mailboxName is the durable recipient for the jobs room: the pane's
// label if any, else its pane id when it hosts an agent. A pane with no
// reported agent identity has no mailbox.
func (s *Server) mailboxName(pid int) (string, bool) {
	if label := s.app.State().PaneLabels[pid]; label != "" {
		return label, true
	}
	if s.isAgentPane(pid) {
		return fmtPaneID(pid), true
	}
	return "", false
}

// eachPane iterates live panes with their model location.
func (s *Server) eachPane(fn func(pid, wsIdx, tabIdx int)) {
	st := s.app.State()
	for i, ws := range st.Workspaces {
		for j, t := range ws.Tabs {
			for _, pid := range t.Layout.PaneIDs() {
				fn(pid, i, j)
			}
		}
	}
}

// resolveTarget maps a user target (pane id or agent/label name) to a
// pane. agentOnly mirrors resolve_agent_target: pane ids must point at an
// agent pane; name matches consider every pane's label/agent name. The
// lookup fails closed on not-found and ambiguity.
func (s *Server) resolveTarget(target string, agentOnly bool) (paneTarget, *api.Error) {
	target = strings.TrimSpace(target)
	if n, ok := parsePaneID(target); ok {
		// Pane ids win for the id syntax; labels in that form are rejected
		// when set. One left over from older saved state makes the target
		// ambiguous rather than silently naming the pane with that id.
		var labelled []string
		for pid, label := range s.app.State().PaneLabels {
			if int(pid) != n && strings.TrimSpace(label) == target {
				labelled = append(labelled, fmtPaneID(int(pid)))
			}
		}
		if len(labelled) > 0 {
			return paneTarget{}, &api.Error{Code: api.ErrAmbiguous,
				Message: fmt.Sprintf("target %q is both pane %s and the label of %s; rename that pane", target, fmtPaneID(n), strings.Join(labelled, ", "))}
		}
		wsIdx, tabIdx := s.app.State().FindPane(n)
		if wsIdx >= 0 {
			if agentOnly && !s.isAgentPane(n) {
				return paneTarget{}, &api.Error{Code: api.ErrAgentNotFound,
					Message: fmt.Sprintf("agent target %s is not an agent pane", target)}
			}
			return paneTarget{pid: n, wsIdx: wsIdx, tabIdx: tabIdx}, nil
		}
		return paneTarget{}, &api.Error{Code: api.ErrAgentNotFound, Message: fmt.Sprintf("pane target not found: %s", target)}
	}
	var matches []paneTarget
	s.eachPane(func(pid, wsIdx, tabIdx int) {
		if s.agentNameOf(pid) == target {
			matches = append(matches, paneTarget{pid, wsIdx, tabIdx})
		}
	})
	switch len(matches) {
	case 0:
		return paneTarget{}, &api.Error{Code: api.ErrAgentNotFound,
			Message: fmt.Sprintf("agent target not found: %s", target)}
	case 1:
		return matches[0], nil
	default:
		panes := make([]string, len(matches))
		for i, m := range matches {
			panes[i] = fmtPaneID(m.pid)
		}
		return paneTarget{}, &api.Error{Code: api.ErrAmbiguous,
			Message: fmt.Sprintf("agent target %q is ambiguous: %s", target, strings.Join(panes, ", "))}
	}
}

// --- msg handlers ---

type mailSendQuery struct {
	pid       int
	target    mailQueryTarget
	recipient string
	room      string
	message   api.MsgMessage
	ready     bool
	nudged    bool
}

func (s *Server) prepareMsgSend(id string, p api.MsgSendParams, query *mailSendQuery) api.Response {
	room := strings.TrimSpace(p.Room)
	if room == "" {
		return api.Failure(id, api.ErrInvalidMsgRoom, "room must not be empty")
	}
	from := strings.TrimSpace(p.FromAgent)
	if from == "" {
		return api.Failure(id, api.ErrInvalidMsgAgent, "from_agent must not be empty")
	}
	if strings.TrimSpace(p.Body) == "" {
		return api.Failure(id, api.ErrInvalidMsgBody, "message body must not be empty")
	}
	if p.To == "*" {
		return api.Failure(id, api.ErrMsgWildcard,
			"wildcard recipient '*' is not supported; specify one agent or pane target")
	}
	store, derr := s.db()
	if derr != nil {
		return api.Failure(id, api.ErrMsgStore, derr.Error())
	}
	recipient, err := s.resolveMsgRecipient(room, p.To)
	if room == dispatch.JobsRoom && p.FromAgent == dispatch.RunShellActor && !dispatch.IsGlobalPaneID(p.To) {
		err = &api.Error{Code: api.ErrInvalidMsgAgent, Message: "job notification requires immutable global caller pane ID"}
	}
	if err != nil {
		if e := store.InsertFailedMessage(room, p.Project, from, p.To, p.Body, err.Message, p.ReplyTo); e != nil {
			return api.Failure(id, api.ErrMsgStore, e.Error())
		}
		return api.Failure(id, err.Code, err.Message)
	}
	pid, _ := parsePaneID(recipient)
	m, derr := store.InsertPaneMessage(room, p.Project, from, recipient, p.Body, p.ReplyTo, false, s.app.State().PaneGeneration(pid))
	if derr != nil {
		return api.Failure(id, api.ErrMsgStore, derr.Error())
	}
	s.invalidateJobCache()
	*query = mailSendQuery{pid: pid, target: mailQueryTarget{owner: s.sup.Get(pid), generation: s.app.State().PaneGeneration(pid)}, recipient: recipient, room: room, message: toWireMessage(m), ready: true}
	s.mailMu.Lock()
	if s.mailSendPending == nil {
		s.mailSendPending = make(map[int64]*bool)
	}
	s.mailSendPending[m.ID] = &query.nudged
	s.mailMu.Unlock()
	return api.Success(id, api.MsgSendResult{Type: "msg_send", Messages: []api.MsgMessage{query.message}})
}

// resolveMsgRecipient resolves the recipient for a message: the pane id
// for regular rooms, the mailbox name for the jobs room.
func (s *Server) resolveMsgRecipient(room, target string) (string, *api.Error) {
	t, err := s.resolveTarget(target, true)
	if err != nil {
		return "", err
	}

	return fmtPaneID(t.pid), nil
}

// recipientAliases expands an inbox query: the pane id always; for the
// jobs room also the mailbox name when it resolves to the same pane.
func (s *Server) recipientAliases(room, toAgent string) []string {
	t, err := s.resolveTarget(toAgent, false)
	if err != nil {
		return []string{toAgent}
	}
	aliases := []string{fmtPaneID(t.pid)}

	return aliases
}

func (s *Server) msgInbox(id string, p api.MsgInboxParams) api.Response {
	room := strings.TrimSpace(p.Room)
	if room == "" {
		return api.Failure(id, api.ErrInvalidMsgRoom, "room must not be empty")
	}
	toAgent := strings.TrimSpace(p.ToAgent)
	if toAgent == "" {
		return api.Failure(id, api.ErrInvalidMsgAgent, "to_agent must not be empty")
	}
	store, err := s.db()
	if err != nil {
		return api.Failure(id, api.ErrMsgStore, err.Error())
	}
	var generation *string
	var resolvedPID int
	if target, resolveErr := s.resolveTarget(toAgent, false); resolveErr == nil {
		resolvedPID = target.pid
		value := s.app.State().PaneGeneration(target.pid)
		generation = &value
	} else if dispatch.IsGlobalPaneID(toAgent) {
		value := ""
		generation = &value
	}
	msgs, err := store.MessagesForInboxRecipients(room,
		s.recipientAliases(room, toAgent), s.mailInFlightSet(), generation)
	if err != nil {
		return api.Failure(id, api.ErrMsgStore, err.Error())
	}
	if resolvedPID != 0 && len(msgs) != 0 {
		s.mailMu.Lock()
		s.advanceMailEpochLocked(resolvedPID)
		s.mailMu.Unlock()
	}
	out := make([]api.MsgMessage, len(msgs))
	for i, m := range msgs {
		out[i] = toWireMessage(m)
	}
	return api.Success(id, api.MsgInboxResult{Type: "msg_inbox", Messages: out})
}

func (s *Server) msgHistory(id string, p api.MsgHistoryParams) api.Response {
	room := strings.TrimSpace(p.Room)
	if room == "" {
		return api.Failure(id, api.ErrInvalidMsgRoom, "room must not be empty")
	}
	store, err := s.db()
	if err != nil {
		return api.Failure(id, api.ErrMsgStore, err.Error())
	}
	limit := int(p.Limit)
	if limit <= 0 || limit > 1000 {
		limit = 1000
	}
	msgs, err := store.History(room, p.Project, limit)
	if err != nil {
		return api.Failure(id, api.ErrMsgStore, err.Error())
	}
	out := make([]api.MsgMessage, len(msgs))
	for i, m := range msgs {
		out[i] = toWireMessage(m)
	}
	return api.Success(id, api.MsgHistoryResult{Type: "msg_history", Messages: out})
}

func (s *Server) msgRooms(id string) api.Response {
	store, err := s.db()
	if err != nil {
		return api.Failure(id, api.ErrMsgStore, err.Error())
	}
	rooms, err := store.Rooms()
	if err != nil {
		return api.Failure(id, api.ErrMsgStore, err.Error())
	}
	return api.Success(id, api.MsgRoomsResult{Type: "msg_rooms", Rooms: rooms})
}

func toWireMessage(m dispatch.Message) api.MsgMessage {
	return api.MsgMessage{
		ID: m.ID, Room: m.Room, Project: m.Project,
		FromAgent: m.FromAgent, ToAgent: m.ToAgent, Body: m.Body,
		CreatedAt: m.CreatedAt, DeliveredAt: m.DeliveredAt, ReadAt: m.ReadAt,
	}
}

// --- delivery flushes (run on the app loop) ---

type paneMailSnapshot struct {
	regular []dispatch.Message
	jobs    []dispatch.Message
	epoch   uint64
}

type mailQueryTarget struct {
	owner      *runtime.Pane
	generation string
}

type mailQueryRequest struct {
	pid       int
	recipient string
	invalid   bool
}

func (s *Server) requestJobMail(recipient string) {
	if pid, ok := parsePaneID(recipient); ok && dispatch.IsGlobalPaneID(recipient) {
		s.requestPaneMail(pid)
		return
	}
	s.mailQueryMu.Lock()
	defer s.mailQueryMu.Unlock()
	if s.mailQueryClosed {
		return
	}
	if s.mailInvalidPending == nil {
		s.mailInvalidPending = make(map[string]struct{})
	}
	if _, exists := s.mailInvalidPending[recipient]; !exists {
		s.mailQueryOrder = append(s.mailQueryOrder, mailQueryRequest{recipient: recipient, invalid: true})
		s.mailInvalidPending[recipient] = struct{}{}
	}
	s.startMailQueryLocked()
}

func (s *Server) requestMailSweep() {
	s.mailQueryMu.Lock()
	defer s.mailQueryMu.Unlock()
	if s.mailQueryClosed {
		return
	}
	s.mailSweepPending = true
	s.startMailQueryLocked()
}

// requestPaneMail coalesces repeated availability changes while a read runs.
// It is called on the app loop and never waits for SQLite.
func (s *Server) requestPaneMail(pid int) {
	target := mailQueryTarget{owner: s.sup.Get(pid), generation: s.app.State().PaneGeneration(pid)}
	s.mailQueryMu.Lock()
	defer s.mailQueryMu.Unlock()
	if s.mailQueryClosed {
		return
	}
	if s.mailQueryPending == nil {
		s.mailQueryPending = make(map[int]mailQueryTarget)
	}
	if _, exists := s.mailQueryPending[pid]; !exists {
		s.mailQueryOrder = append(s.mailQueryOrder, mailQueryRequest{pid: pid})
	}
	s.mailQueryPending[pid] = target
	s.startMailQueryLocked()
}

func (s *Server) startMailQueryLocked() {
	if !s.mailQueryRunning {
		s.mailQueryRunning = true
		s.mailQueryWG.Add(1)
		go s.readPendingPaneMail()
	}
}

// beginMailQuery registers an API read before shutdown can wait for readers.
func (s *Server) beginMailQuery() bool {
	s.mailQueryMu.Lock()
	defer s.mailQueryMu.Unlock()
	if s.mailQueryClosed {
		return false
	}
	select {
	case <-s.app.Done():
		return false
	default:
	}
	s.mailQueryWG.Add(1)
	return true
}

func (s *Server) stopMailQueries() {
	s.mailQueryMu.Lock()
	s.mailQueryClosed = true
	s.mailQueryMu.Unlock()
}

func (s *Server) mailQueriesStopped() bool {
	s.mailQueryMu.Lock()
	stopped := s.mailQueryClosed
	s.mailQueryMu.Unlock()
	if stopped {
		return true
	}
	select {
	case <-s.app.Done():
		return true
	default:
		return false
	}
}

func (s *Server) readPendingPaneMail() {
	defer s.mailQueryWG.Done()
	lastWasSweep := false
	for {
		s.mailQueryMu.Lock()
		select {
		case <-s.app.Done():
			s.mailQueryRunning = false
			s.mailQueryMu.Unlock()
			return
		default:
		}
		if len(s.mailQueryPending) == 0 && len(s.mailInvalidPending) == 0 && !s.mailSweepPending || s.mailQueryClosed {
			s.mailQueryRunning = false
			s.mailQueryMu.Unlock()
			return
		}
		if s.mailSweepPending && (!lastWasSweep || len(s.mailQueryOrder) == 0) {
			s.mailSweepPending = false
			s.mailQueryMu.Unlock()
			s.readMailSweep()
			lastWasSweep = true
			continue
		}
		request := s.mailQueryOrder[0]
		s.mailQueryOrder = s.mailQueryOrder[1:]
		if request.invalid {
			delete(s.mailInvalidPending, request.recipient)
			s.mailQueryMu.Unlock()
			s.failJobQueue(dispatch.PendingNudge{Room: dispatch.JobsRoom, ToAgent: request.recipient}, "job notification requires immutable global caller pane ID")
			lastWasSweep = false
			continue
		}
		pid := request.pid
		target := s.mailQueryPending[pid]
		delete(s.mailQueryPending, pid)
		s.mailQueryMu.Unlock()
		lastWasSweep = false
		snapshot := s.readPaneMail(pid)
		failures := make(map[int64]string)
		s.app.Do(func() {
			if _, err := s.resolveTarget(fmtPaneID(pid), false); err != nil {
				for _, m := range append(append([]dispatch.Message(nil), snapshot.regular...), snapshot.jobs...) {
					if reason, gone := s.mailDestinationGone(m); gone {
						failures[m.ID] = reason
					}
				}
				return
			}
			if s.applyPaneMailSnapshot(pid, target, snapshot, nil) {
				s.requestPaneMail(pid)
			}
		})
		s.failMessages(failures)
	}
}

func (s *Server) readMailSweep() {
	if s.mailQueriesStopped() {
		return
	}
	var messages []dispatch.Message
	if dispatch.DBExists(s.session) {
		if store, err := s.db(); err == nil && !s.mailQueriesStopped() {
			messages, _ = store.PendingMessages()
		}
	}
	failed := make(map[int64]string)
	s.app.Do(func() {
		for _, m := range messages {
			if reason, gone := s.mailDestinationGone(m); gone {
				failed[m.ID] = reason
			}
		}
		s.eachPane(func(pid, _, _ int) {
			if regularMailCanSubmit(s.app.PaneAgentStatusKey(pid)) {
				s.requestPaneMail(pid)
			}
		})
	})
	s.failMessages(failed)
}

// mailDestinationGone decides on the app loop whether a queued message can
// never be delivered: its pane was closed, or the pane id now names a newer
// pane generation. Such mail fails instead of staying queued and reserving
// the pane id. A pane that still exists keeps its queue even without a ready
// runtime. Job notices to a target that no longer resolves fail as before.
func (s *Server) mailDestinationGone(m dispatch.Message) (string, bool) {
	if _, err := s.resolveTarget(m.ToAgent, false); err != nil {
		if m.Room == dispatch.JobsRoom || dispatch.IsGlobalPaneID(m.ToAgent) {
			return err.Message, true
		}
		return "", false
	}
	pid, ok := parsePaneID(m.ToAgent)
	if !ok || !dispatch.IsGlobalPaneID(m.ToAgent) {
		return "", false
	}
	if m.PaneGeneration != "" && m.PaneGeneration != s.app.State().PaneGeneration(pid) {
		return "pane was replaced before delivery: " + m.ToAgent, true
	}
	return "", false
}

func (s *Server) failMessages(failed map[int64]string) {
	if len(failed) == 0 {
		return
	}
	if store, err := s.db(); err == nil {
		for id, reason := range failed {
			_ = store.FailMessage(id, reason)
		}
	}
}

// applyPaneMailSnapshot returns true when a delivery or inbox read made the
// snapshot stale and the pane needs a fresh read.
func (s *Server) applyPaneMailSnapshot(pid int, target mailQueryTarget, snapshot paneMailSnapshot, delivered *bool) bool {
	if ws, _ := s.app.State().FindPane(pid); ws < 0 || s.sup.Get(pid) != target.owner || s.app.State().PaneGeneration(pid) != target.generation {
		return false
	}
	status := s.app.PaneStatusKey(pid)
	live, liveChecked := false, false
	foregroundReady := func() bool {
		if !liveChecked {
			live, liveChecked = mailForegroundReady(target.owner), true
		}
		return live
	}
	if regularMailCanSubmit(status) || len(snapshot.regular) > 0 && regularMailCanSubmit(s.app.PaneAgentStatusKey(pid)) {
		for _, m := range snapshot.regular {
			if !regularMailCanSubmit(status) && m.CodexSession == "" {
				continue
			}
			// A report can outlive its agent: ordinary mail waits for a live
			// agent foreground instead of being typed into the shell.
			if m.CodexSession == "" && !foregroundReady() {
				continue
			}
			if m.PaneGeneration == "" || m.PaneGeneration != target.generation {
				continue
			}
			if target.owner != nil && target.owner.MailInputActive() {
				s.deferMailForPane(pid, target.owner)
				return false
			}
			body := m.Body
			if m.CodexSession != "" && target.owner != nil && !target.owner.BracketedPasteMode() {
				body = strings.NewReplacer("\n", " / ", "\t", " ").Replace(body)
			}
			ok, stale := s.enqueueMailAtEpoch(mailWrite{pane: pid, owner: target.owner, payload: s.encodeMailFor(pid, body), msgID: m.ID, codexSession: m.CodexSession}, &snapshot.epoch)
			if !ok {
				return stale
			}
			if delivered != nil {
				*delivered = true
			}
		}
	}
	// Job notices wait for a ready, live agent: an unknown or blocked state or
	// a non-agent foreground keeps them queued without typing into a shell.
	if !regularMailCanSubmit(status) || target.owner == nil {
		return false
	}
	var bodies []string
	var ids []int64
	for _, m := range snapshot.jobs {
		if m.PaneGeneration == "" || m.PaneGeneration != target.generation {
			continue
		}
		bodies = append(bodies, m.Body)
		ids = append(ids, m.ID)
	}
	if len(ids) == 0 || !foregroundReady() {
		return false
	}
	if target.owner.MailInputActive() {
		s.deferMailForPane(pid, target.owner)
		return false
	}
	ok, stale := s.enqueueMailAtEpoch(mailWrite{pane: pid, owner: target.owner, payload: s.encodeMailFor(pid, strings.Join(bodies, "\n")), msgIDs: ids, room: dispatch.JobsRoom, toAgent: fmtPaneID(pid)}, &snapshot.epoch)
	if ok && delivered != nil {
		*delivered = true
	}
	return stale
}

// readPaneMail performs database reads without requiring app state.
func (s *Server) readPaneMail(pid int) paneMailSnapshot {
	var snapshot paneMailSnapshot
	if s.mailQueriesStopped() {
		return snapshot
	}
	s.mailMu.Lock()
	snapshot.epoch = s.mailEpoch[pid]
	s.mailMu.Unlock()
	if !dispatch.DBExists(s.session) {
		return snapshot
	}
	store, err := s.db()
	if err != nil || s.mailQueriesStopped() {
		return snapshot
	}
	recipient := fmtPaneID(pid)
	if messages, err := store.PendingForAgentCreationOrder(recipient); err == nil {
		snapshot.regular = messages
	}
	if s.mailQueriesStopped() {
		return snapshot
	}
	if messages, err := store.PendingMessagesForAgent(dispatch.JobsRoom, recipient); err == nil {
		snapshot.jobs = messages
	}
	return snapshot
}

func regularMailCanSubmit(status string) bool {
	return status == "idle" || status == "working" || status == "done"
}

// flushMailForPane flushes regular and job mail for one pane; invoked by
// the app's availability hook on status transitions.
func (s *Server) flushMailForPane(pid int) {
	s.requestPaneMail(pid)
}

// flushAllMail runs once at server start.
func (s *Server) flushAllMail() {
	s.requestMailSweep()
}

// encodeMailBody renders a message body plus a submit Enter as PTY bytes,
// wrapped in bracketed-paste markers when the pane negotiated that mode.
func encodeMailBody(body string, bracketed bool) []byte {
	var b bytes.Buffer
	if bracketed {
		b.WriteString(string(ansi.BracketedPasteStart))
	}
	b.WriteString(body)
	if bracketed {
		b.WriteString(string(ansi.BracketedPasteEnd))
	}
	b.WriteByte('\r')
	return b.Bytes()
}

// encodeMailFor encodes a body for the pane's negotiated input mode.
func (s *Server) encodeMailFor(pid int, body string) []byte {
	if p := s.sup.Get(pid); p != nil {
		return encodeMailBody(body, p.BracketedPasteMode())
	}
	return encodeMailBody(body, false)
}

func (s *Server) failJobQueue(n dispatch.PendingNudge, reason string) {
	if s.mailQueriesStopped() {
		return
	}
	if store, err := s.db(); err == nil && !s.mailQueriesStopped() {
		if msgs, err := store.PendingMessagesForAgent(n.Room, n.ToAgent); err == nil {
			for _, m := range msgs {
				_ = store.FailMessage(m.ID, reason)
			}
		}
	}
}

// A pane closed after enqueue is a failed destination, while a surviving
// owner with no ready runtime must retain its durable queue.
func (s *Server) failMissingJobWrite(w mailWrite) {
	if w.room != dispatch.JobsRoom {
		return
	}
	s.app.Do(func() { s.failMissingJobWriteOnLoop(w) })
}
func (s *Server) failMissingJobWriteOnLoop(w mailWrite) {
	if _, err := s.resolveTarget(fmtPaneID(w.pane), false); err != nil {
		if store, e := s.db(); e == nil {
			for _, id := range w.msgIDs {
				_ = store.FailMessage(id, err.Message)
			}
		}
	}
}
