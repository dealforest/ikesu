package server

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/kazuph/ikesu/internal/guard"
	"io"
	"net"
	"os"
	"slices"
	"sync"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/approver"
	"github.com/kazuph/ikesu/internal/dispatch"
)

// The app loop owns records, expiry scheduling and notification order.
// Waiters observe a replace-on-change channel, without polling SQLite.
type decisionHub struct {
	guardBindings           map[string]guardExecutionBinding
	pendingCache            []api.Decision
	pendingCacheValid       bool
	pendingCacheDataVersion int64
	boot                    string
	revision                uint64
	changed                 chan struct{}
	timer                   *time.Timer
	close                   sync.Once
	stopped                 chan struct{}
}

func (s *Server) initDecisionHub() {
	if s.decisions.changed == nil {
		s.decisions.changed = make(chan struct{})
		s.decisions.stopped = make(chan struct{})
	}
}
func (s *Server) stopDecisions() {
	s.stopScreenPromptTimer()
	s.decisions.close.Do(func() {
		if s.decisions.stopped != nil {
			close(s.decisions.stopped)
		}
	})
	if s.decisions.timer != nil {
		s.decisions.timer.Stop()
	}
}
func decisionFailure(id string, err error) api.Response {
	var e *api.Error
	if errors.As(err, &e) {
		return api.Failure(id, e.Code, e.Message)
	}
	return api.Failure(id, "decision_store_error", err.Error())
}
func decisionResult(id string, d api.Decision) api.Response {
	return api.Success(id, api.DecisionResult{Type: "decision", Decision: d})
}
func (s *Server) decisionChanged(kind string, d api.Decision) {
	s.invalidatePendingDecisions()
	if d.Status != "pending" && !d.IsApproval() {
		delete(s.decisions.guardBindings, d.DecisionID)
	} else {
		s.markGuardLineApproved(d, time.Now())
	}
	s.syncDecisionAttention()
	close(s.decisions.changed)
	s.decisions.changed = make(chan struct{})
	s.emitEvent(kind, d)
	s.pushDecisionProjection()
}
func (s *Server) expireDecisions(store *dispatch.Store) error {
	pending, err := s.pendingDecisionsCached()
	if err != nil {
		return err
	}
	if s.decisions.timer != nil {
		s.decisions.timer.Stop()
		s.decisions.timer = nil
	}
	now := time.Now()
	var next *int64
	for _, d := range pending {
		if d.ExpiresUnixMS == nil {
			continue
		}
		if *d.ExpiresUnixMS <= now.UnixMilli() {
			expired, err := store.ExpireDecision(d.DecisionID, now)
			if err != nil {
				s.invalidatePendingDecisions()
				var decisionErr *api.Error
				if errors.As(err, &decisionErr) && (decisionErr.Code == api.ErrDecisionResolved || decisionErr.Code == api.ErrDecisionNotFound) {
					// Another connection resolved this row after the pending read.
					continue
				}
				return err
			}
			s.decisionChanged("decision_resolved", expired)
		} else if next == nil || *d.ExpiresUnixMS < *next {
			v := *d.ExpiresUnixMS
			next = &v
		}
	}
	if next != nil {
		s.decisions.timer = time.AfterFunc(time.Until(time.UnixMilli(*next)), func() {
			select {
			case <-s.decisions.stopped:
				return
			default:
			}
			s.app.Do(func() {
				select {
				case <-s.decisions.stopped:
					return
				default:
				}
				if err := s.expireDecisions(store); err != nil {
					s.app.SetConfigWarning("decision expiry: " + err.Error())
				}
			})
		})
	}
	return nil
}

// decisionReadOffLoop answers decision.list and decision.get. Only the expiry
// of due decisions and the late-delivery overlay run on the app loop; the
// SQLite read, which reads every record for an unfiltered list, runs on the
// caller's goroutine so a slow or locked database never stops the app loop
// (2026-11-09: 13:22-14:05 stalls were inside this read on the app loop).
func (s *Server) decisionReadOffLoop(req *api.Request) api.Response {
	store, err := s.db()
	if err != nil {
		return decisionFailure(req.ID, err)
	}
	// Expiry writes and notifies on the app loop, but it is needed only when a
	// pending decision is already due; finding that out is a read done here.
	pending, err := store.Decisions("pending")
	if err != nil {
		return decisionFailure(req.ID, err)
	}
	due := false
	for _, d := range pending {
		if d.ExpiresUnixMS != nil && *d.ExpiresUnixMS <= time.Now().UnixMilli() {
			due = true
			break
		}
	}
	var expireErr error
	ran := false
	s.app.Do(func() {
		ran = true
		s.initDecisionHub()
		if due {
			expireErr = s.expireDecisions(store)
		}
	})
	if !ran {
		// The app loop has stopped: answer like every other stopped call.
		return api.Response{ID: req.ID}
	}
	if expireErr != nil {
		return decisionFailure(req.ID, expireErr)
	}
	if req.Method == api.MethodDecisionList {
		var p api.DecisionListParams
		if err := req.DecodeParams(&p); err != nil {
			return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
		}
		if p.Brief && p.Status == "" {
			return s.briefDecisionList(req, store)
		}
		ds, err := store.Decisions(p.Status)
		if err != nil {
			return decisionFailure(req.ID, err)
		}
		s.app.Do(func() {
			view := s.guardDecisionViewPeer(req.PeerPID, req.PeerStart)
			for i := range ds {
				ds[i] = view(s.withLateDelivery(ds[i]))
			}
		})
		return api.Success(req.ID, api.DecisionListResult{Type: "decision_list", Decisions: ds})
	}
	var p api.DecisionTargetParams
	if err := req.DecodeParams(&p); err != nil {
		return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
	}
	d, err := store.Decision(p.DecisionID)
	if err != nil {
		return decisionFailure(req.ID, err)
	}
	s.app.Do(func() { d = s.guardDecisionForPeerStart(s.withLateDelivery(d), req.PeerPID, req.PeerStart) })
	return decisionResult(req.ID, d)
}

func (s *Server) briefDecisionList(req *api.Request, store *dispatch.Store) api.Response {
	ds, resolved, err := store.BriefDecisions()
	if err != nil {
		return decisionFailure(req.ID, err)
	}
	return s.completeBriefList(req, store, ds, resolved)
}

// completeBriefList adds the deliveries that the store did not have when it was
// read. A delivery moves from the server to the store and never back, so one
// that is looked for here first and there next is found, whenever it moves.
func (s *Server) completeBriefList(req *api.Request, store *dispatch.Store, ds []api.Decision, resolved map[string]string) api.Response {
	var held map[string]*api.DecisionDelivery
	s.app.Do(func() { held = s.heldDeliveries() })
	at := map[string]int{}
	for i, d := range ds {
		at[d.DecisionID] = i
	}
	for id, delivery := range held {
		i, listed := at[id]
		if !listed && resolved[id] == "" || listed && (ds[i].Status == "pending" || ds[i].Delivery != nil) {
			continue // made since the list was read, still to be told as resolved, or complete
		}
		d, err := store.Decision(id)
		if err != nil {
			return decisionFailure(req.ID, err)
		}
		if d.Delivery == nil {
			d.Delivery = delivery
		}
		if listed {
			ds[i] = d
		} else {
			ds = append(ds, d)
			delete(resolved, id)
		}
	}
	slices.SortFunc(ds, func(a, b api.Decision) int { // as the store does
		return cmp.Or(cmp.Compare(a.CreatedUnixMS, b.CreatedUnixMS), cmp.Compare(a.DecisionID, b.DecisionID))
	})
	ran := false
	s.app.Do(func() {
		ran = true
		view := s.guardDecisionViewPeer(req.PeerPID, req.PeerStart)
		for i := range ds {
			ds[i] = view(ds[i])
		}
	})
	if !ran {
		// The app loop has stopped: answer like every other stopped call.
		return api.Response{ID: req.ID}
	}
	return api.Success(req.ID, api.DecisionListResult{Type: "decision_list", Decisions: ds, Resolved: resolved})
}

func (s *Server) decisionRequest(req *api.Request) api.Response {
	return s.decisionRequestFromDisplay(req, nil)
}

func (s *Server) decisionRequestFromDisplay(req *api.Request, display *clientConn) api.Response {
	s.initDecisionHub()
	store, err := s.db()
	if err != nil {
		return decisionFailure(req.ID, err)
	}
	if err := s.expireDecisions(store); err != nil {
		return decisionFailure(req.ID, err)
	}
	switch req.Method {
	case api.MethodDecisionGuardApproved:
		var params api.GuardApprovedParams
		if err := req.DecodeParams(&params); err != nil {
			return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
		}
		return api.Success(req.ID, api.GuardApprovedResult{Approved: s.guardExecutionApproved(req.PeerPID, params)})
	case api.MethodDecisionGuardRevoke:
		var params api.GuardRevokeParams
		if err := req.DecodeParams(&params); err != nil {
			return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
		}
		return api.Success(req.ID, api.GuardRevokeResult{Revoked: s.revokeGuardExecution(req.PeerPID, params)})
	case api.MethodDecisionCreate:
		var p api.DecisionCreateParams
		if err := req.DecodeParams(&p); err != nil {
			return decisionFailure(req.ID, &api.Error{Code: api.ErrInvalidRequest, Message: err.Error()})
		}
		var current api.GuardIdentityResult
		if p.GuardContext != nil {
			if p.Kind != "command_guard" || p.Origin == nil {
				return api.Failure(req.ID, api.ErrInvalidRequest, "invalid guard decision context")
			}
			identityReq := &api.Request{ID: req.ID, PeerPID: req.PeerPID, Params: api.MarshalParams(api.GuardIdentityParams{PaneID: p.GuardContext.PaneID, PID: p.GuardContext.PID, StartTime: p.GuardContext.StartTime})}
			identityResp := s.guardIdentity(identityReq)
			if identityResp.Err != nil {
				return identityResp
			}
			if json.Unmarshal(identityResp.Result, &current) != nil || current.Match != p.GuardContext.Match || current.PolicyDigest == "" || current.PolicyDigest != p.GuardContext.PolicyDigest {
				return api.Failure(req.ID, "guard_identity_changed", "guard identity or policy changed")
			}
			if current.Match {
				if p.Origin.PaneID != p.GuardContext.PaneID || p.Origin.OutsidePane {
					return api.Failure(req.ID, "guard_identity_changed", "guard origin does not match")
				}
			} else {
				p.Origin.PaneID, p.Origin.PaneLabel, p.Origin.TabLabel, p.Origin.WorkspaceLabel, p.Origin.Agent = "", "", "", "", ""
				p.Origin.OutsidePane = true
			}
		}
		s.completeDecisionOrigin(p.Origin)
		binding := guardExecutionOrigin(req.PeerPID, p)
		p.GuardSpace = guardSpaceMetadata(p, binding, current)
		if p.Kind == "command_guard" && p.GuardSpace == nil {
			p.Options = withoutSpaceOptions(api.Decision{Options: p.Options}).Options
		}
		if p.Kind == "command_guard" && !guardDayAllowOffered(p, binding) {
			p.Options = withoutDayAllow(p.Options)
		}
		d, err := store.CreateDecision(p, time.Now())
		if err != nil {
			return decisionFailure(req.ID, err)
		}
		s.storeGuardExecution(d.DecisionID, binding)
		s.decisionChanged("decision_created", d)
		if err := s.expireDecisions(store); err != nil {
			return decisionFailure(req.ID, err)
		}
		return decisionResult(req.ID, d)
	case api.MethodDecisionList:
		var p api.DecisionListParams
		if err := req.DecodeParams(&p); err != nil {
			return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
		}
		ds, err := store.Decisions(p.Status)
		if err != nil {
			return decisionFailure(req.ID, err)
		}
		view := s.guardDecisionViewPeer(req.PeerPID, req.PeerStart)
		for i := range ds {
			ds[i] = view(s.withLateDelivery(ds[i]))
		}
		return api.Success(req.ID, api.DecisionListResult{Type: "decision_list", Decisions: ds})
	case api.MethodDecisionAnswer:
		var p api.DecisionAnswerParams
		if err := req.DecodeParams(&p); err != nil {
			return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
		}
		before, err := store.Decision(p.DecisionID)
		if err != nil {
			return decisionFailure(req.ID, err)
		}
		if before.Kind == "command_guard" {
			s.mu.Lock()
			fromDisplay := display != nil && s.clients[display]
			s.mu.Unlock()
			// 承認は人の窓口からだけ受ける（BUG-2。guardAnswerHuman に理由と限界を書いた）。
			approves := guardAnswerApproves(before, p)
			// ほかのマシンの登録済みブリッジが署名した承認は、署名・期限・宛先・選択肢が確かめられた
			// ときだけ、端末が無くても人の窓口と見なす（guard_approver.go）。ペイン・job の中からは、
			// 署名があっても受けない。確かめられない署名つきの承認は断り、承認でない回答は今までの
			// 決まりで受ける。
			var claim approver.Claim
			signed := false
			if p.Signed != "" {
				var signErr error
				claim, signErr = s.guardSignedAnswer(before, p, time.Now())
				if signErr != nil && approves {
					return api.Failure(req.ID, "permission_denied", "signed approval refused: "+signErr.Error())
				}
				signed = signErr == nil
			}
			if err := s.guardAnswerHumanPeer(req.PeerPID, req.PeerStart, fromDisplay || req.DesktopApp, approves && !signed); err != nil {
				return api.Failure(req.ID, err.Code, err.Message)
			}
			if signed {
				if err := s.useSignedNonce(claim, time.Now()); err != nil && approves {
					return api.Failure(req.ID, "permission_denied", "signed approval refused: "+err.Error())
				}
			}
			wantsSpace := p.OptionID != nil && api.GuardSpaceDuration(*p.OptionID) > 0 ||
				slices.ContainsFunc(p.OptionIDs, func(option string) bool { return api.GuardSpaceDuration(option) > 0 })
			if wantsSpace {
				s.mu.Lock()
				attached := display != nil && s.clients[display]
				s.mu.Unlock()
				if !(attached && matchingExecutable(req.PeerPID, s.executable)) && !req.DesktopApp && !signed && !s.guardBridgeMatchesPeer(req.PeerPID, req.PeerStart) {
					return api.Failure(req.ID, "permission_denied", "space grants require an attached display, Ikesu.app or a registered bridge")
				}
			}
		}
		// Retries after a lost CLI response return the original delivery.
		if sameCodexAnswer(before, p) {
			return decisionResult(req.ID, before)
		}
		var watch *screenPromptWatch
		var pid int
		var lateText string
		late := s.screenPrompts.late[p.DecisionID]
		if late != nil && before.Status == "pending" && !codexScreenQuestion(before) {
			answer, validateErr := dispatch.ValidateDecisionAnswer(before, p)
			if validateErr != nil {
				return decisionFailure(req.ID, validateErr)
			}
			if !before.MultiSelect && len(answer.OptionIDs) > 1 {
				return decisionFailure(req.ID, &api.Error{Code: "screen_prompt_unsupported", Message: "single-choice screen cannot submit multiple options"})
			}
			lateText, err = lateCodexAnswerText(before, answer)
		} else {
			watch, pid, err = s.validateScreenAnswer(before, p)
			if err == nil && watch == nil && pid != 0 {
				d, e := s.queueCodexAnswer(pid, before, &p)
				if e != nil {
					return decisionFailure(req.ID, e)
				}
				_ = s.expireDecisions(store)
				return decisionResult(req.ID, d)
			}
		}
		if err != nil {
			return decisionFailure(req.ID, err)
		}
		now := time.Now()
		var d api.Decision
		if before.Kind == "command_guard" {
			d, err = s.answerGuardDecision(store, before, p, now)
		} else {
			d, err = store.AnswerDecision(p, now)
		}
		if err != nil {
			return decisionFailure(req.ID, err)
		}
		if d.Kind == "command_guard" && d.IsApproval() && *d.Answer.OptionID == "day_allow" && d.Origin != nil {
			root := s.guardRoot()
			if n, ok := parsePaneID(d.Origin.PaneID); ok {
				if pane := s.sup.Get(n); pane != nil && pane.GuardRoot() != "" {
					root = pane.GuardRoot()
				}
			}
			added, err := guard.RecordDayApproval(root, d.Origin.Cwd)
			if err != nil {
				fmt.Fprintln(os.Stderr, "ikesu guard day approval:", err)
			}
			s.noteGuardDayApproval(d.DecisionID, root, d.Origin.Cwd, added && err == nil)
		}
		if lateText != "" {
			late.delivery = &api.DecisionDelivery{Status: "pending", Text: lateText}
			d = s.withLateDelivery(d)
			s.scheduleScreenPrompts()
		}
		if watch != nil {
			s.startScreenAnswer(pid, watch, *d.Answer)
			d = s.withLateDelivery(d)
		}
		s.decisionChanged("decision_resolved", d)
		_ = s.expireDecisions(store)
		return decisionResult(req.ID, d)
	case api.MethodDecisionReach:
		var p api.DecisionReachParams
		if err := req.DecodeParams(&p); err != nil {
			return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
		}
		d, changed, err := store.RecordDecisionReach(p.DecisionID, p.Channel, p.State, time.Now())
		if err != nil {
			return decisionFailure(req.ID, err)
		}
		if changed {
			s.invalidatePendingDecisions()
			// 判断待ちを見ているプラグイン（watch は1秒ごとに内容を比べる）と待ち手に知らせる。
			close(s.decisions.changed)
			s.decisions.changed = make(chan struct{})
			s.pushDecisionProjection()
		}
		return decisionResult(req.ID, s.guardDecisionForPeerStart(s.withLateDelivery(d), req.PeerPID, req.PeerStart))
	case api.MethodDecisionGet, api.MethodDecisionCancel:
		var p api.DecisionTargetParams
		if err := req.DecodeParams(&p); err != nil {
			return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
		}
		var d api.Decision
		if req.Method == api.MethodDecisionCancel {
			d, err = store.CancelDecision(p.DecisionID, time.Now())
		} else {
			d, err = store.Decision(p.DecisionID)
		}
		if err != nil {
			return decisionFailure(req.ID, err)
		}
		if req.Method == api.MethodDecisionCancel {
			s.decisionChanged("decision_resolved", d)
			_ = s.expireDecisions(store)
		}
		d = s.withLateDelivery(d)
		if !req.GuardWaits {
			d = s.guardDecisionForPeerStart(d, req.PeerPID, req.PeerStart)
		}
		return decisionResult(req.ID, d)
	}
	return api.Failure(req.ID, api.ErrUnknownMethod, "unknown decision method")
}
func (s *Server) serveDecisionWait(ctx context.Context, conn net.Conn, req *api.Request) {
	var p api.DecisionWaitParams
	if err := req.DecodeParams(&p); err != nil {
		_ = api.WriteResponse(conn, api.Failure(req.ID, api.ErrInvalidRequest, err.Error()))
		return
	}
	wait, ok := timeoutMS(p.TimeoutMS, 0)
	if !ok {
		_ = api.WriteResponse(conn, api.Failure(req.ID, api.ErrInvalidRequest, timeoutMSTooLarge))
		return
	}
	// Decided once, when the request arrives: the process may become another
	// program while it waits.
	guardWaits := guardWaitPeerIsEntry(req.PeerPID, req.PeerStart)
	done := make(chan struct{})
	go func() { _, _ = io.Copy(io.Discard, conn); close(done) }()
	var timeout <-chan time.Time
	if p.TimeoutMS != nil {
		timer := time.NewTimer(wait)
		defer timer.Stop()
		timeout = timer.C
	}
	for {
		var resp api.Response
		var changed, stopped <-chan struct{}
		if !s.app.DoContext(ctx, func() {
			resp = s.decisionRequest(&api.Request{ID: req.ID, Method: api.MethodDecisionGet, PeerPID: req.PeerPID, PeerStart: req.PeerStart, GuardWaits: guardWaits, Params: api.MarshalParams(api.DecisionTargetParams{DecisionID: p.DecisionID})})
			changed = s.decisions.changed
			stopped = s.decisions.stopped
		}) {
			return
		}
		// Do may skip the callback once the app stops. Close the transport
		// so the caller retries the same decision on the successor server.
		if s.closing.Load() != 0 {
			return
		}
		if resp.Err != nil {
			_ = api.WriteResponse(conn, resp)
			return
		}
		var result api.DecisionResult
		if err := json.Unmarshal(resp.Result, &result); err != nil {
			_ = api.WriteResponse(conn, api.Failure(req.ID, api.ErrInvalidRequest, err.Error()))
			return
		}
		if result.Decision.Status != "pending" {
			_ = api.WriteResponse(conn, resp)
			return
		}
		select {
		case <-done:
			return
		case <-stopped:
			return
		case <-s.sup.Done():
			return
		case <-changed:
			continue
		case <-timeout:
			if !s.app.DoContext(ctx, func() {
				resp = s.decisionRequest(&api.Request{ID: req.ID, Method: api.MethodDecisionGet, PeerPID: req.PeerPID, PeerStart: req.PeerStart, GuardWaits: guardWaits, Params: api.MarshalParams(api.DecisionTargetParams{DecisionID: p.DecisionID})})
			}) {
				return
			}
			_ = api.WriteResponse(conn, resp)
			return
		}
	}
}
