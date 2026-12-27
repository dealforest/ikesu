package server

import (
	"errors"
	"path/filepath"
	"slices"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/approver"
)

// approverDir は、署名つきの承認（internal/approver）の状態のフォルダ。セッションに関係なく、
// マシンに1つ（署名の宛先のマシンの ID・信頼する鍵・使った使い捨ての値を、同じマシンの全サーバーで
// 共有する）。
func (s *Server) approverDir() approver.Dir {
	if s.guardApproverDir != "" {
		return approver.Dir(s.guardApproverDir)
	}
	return approver.Dir(filepath.Join(api.StateDir(), "guard-approver"))
}

// guardHumanTerminal は、相手が人の打つ端末（ペイン・job の外で、制御端末を持つ CLI）か。
// approver の鍵を信頼するのはこの窓口だけ（登録済みブリッジ・画面からは受けない）。
func (s *Server) guardHumanTerminal(peer int, peerStart string) *api.Error {
	prov, err := s.guardProvenance(peer)
	if err == nil && peerStart != "" && prov.chain[0].start != peerStart {
		err = errNotPeer
	}
	if err != nil {
		return &api.Error{Code: "permission_denied", Message: "trusting a guard approver key requires a terminal outside all panes: " + err.Error()}
	}
	if prov.pane != 0 || prov.inJob || !prov.hasTTY {
		return &api.Error{Code: "permission_denied", Message: "trusting a guard approver key requires a terminal outside all panes and jobs (use `ssh -t` from your own terminal)"}
	}
	return nil
}

// guardApprover は api.MethodGuardApprover（アプリのループの中で呼ぶ）。
func (s *Server) guardApprover(req *api.Request) api.Response {
	var p api.GuardApproverParams
	if err := req.DecodeParams(&p); err != nil {
		return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
	}
	d := s.approverDir()
	result := api.GuardApproverResult{Type: "guard_approver"}
	fail := func(err error) api.Response { return api.Failure(req.ID, "guard_approver", err.Error()) }
	switch p.Op {
	case "attest":
		result.Bridge = s.guardBridgeMatchesPeer(req.PeerPID, req.PeerStart)
		if !result.Bridge && p.Ticket != "" && s.guardAnswerHumanPeer(req.PeerPID, req.PeerStart, false, false) == nil {
			if text, ok := s.useGuardTicket(p, time.Now()); ok {
				result.Bridge, result.Text = true, &text
			}
		}
	case "ticket":
		if denied := s.guardAnswerHumanPeer(req.PeerPID, req.PeerStart, false, false); denied != nil {
			return api.Failure(req.ID, denied.Code, denied.Message)
		}
		if !req.DesktopApp {
			return api.Failure(req.ID, "permission_denied", "an approval ticket requires Ikesu.app")
		}
		if p.Decision == "" || p.Option == "" {
			return api.Failure(req.ID, api.ErrInvalidRequest, "a ticket needs a decision and an option")
		}
		result.Ticket = s.issueGuardTicket(p, time.Now())
	case "machine-id":
		id, err := d.MachineID()
		if err != nil {
			return fail(err)
		}
		result.MachineID = id
	case "list":
		keys, err := d.Trusted()
		if err != nil {
			return fail(err)
		}
		for _, k := range keys {
			result.Keys = append(result.Keys, api.GuardApproverKey{Key: k.Key, Label: k.Label, AddedUnixMS: k.AddedMS})
		}
	case "trust", "remove":
		var denied *api.Error
		if p.Op == "trust" {
			denied = s.guardHumanTerminal(req.PeerPID, req.PeerStart)
		} else {
			// 外すのは権限を減らすだけなので、ペイン・job の外であればよい（端末は要らない）。
			denied = s.guardAnswerHumanPeer(req.PeerPID, req.PeerStart, false, false)
		}
		if denied != nil {
			return api.Failure(req.ID, denied.Code, denied.Message)
		}
		key, err := approver.ParsePublicKey(p.Key)
		if err != nil {
			return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
		}
		if p.Op == "trust" {
			result.Changed, err = d.Trust(key, p.Label, time.Now())
		} else {
			result.Changed, err = d.Remove(key)
		}
		if err != nil {
			return fail(err)
		}
	default:
		return api.Failure(req.ID, api.ErrInvalidRequest, "unknown guard approver operation: "+p.Op)
	}
	return api.Success(req.ID, result)
}

// guardSignedAnswer は、command_guard の判断待ち before への回答 p の署名（p.Signed）を確かめる。
// 信頼する鍵の署名で、発行が5分以内（時計のずれは1分まで）で、このマシン宛てで、待っている
// この判断待ちの、出した選択肢1つ（と同じ文字）に対するものでなければ誤りを返す。使い捨ての値は
// まだ記録しない（useSignedNonce）。
func (s *Server) guardSignedAnswer(before api.Decision, p api.DecisionAnswerParams, now time.Time) (approver.Claim, error) {
	d := s.approverDir()
	trusted, err := d.TrustedPublicKeys()
	if err != nil {
		return approver.Claim{}, err
	}
	claim, _, err := approver.Verify(p.Signed, trusted, now)
	if err != nil {
		return approver.Claim{}, err
	}
	machine, err := d.MachineID()
	if err != nil {
		return approver.Claim{}, err
	}
	var option string
	switch {
	case p.OptionID != nil && (len(p.OptionIDs) == 0 || len(p.OptionIDs) == 1 && p.OptionIDs[0] == *p.OptionID):
		option = *p.OptionID
	case p.OptionID == nil && len(p.OptionIDs) == 1:
		option = p.OptionIDs[0]
	default:
		return approver.Claim{}, errors.New("signed answer: exactly one option is required")
	}
	text := ""
	if p.Text != nil {
		text = *p.Text
	}
	if err := approver.CheckTarget(claim, machine, before.DecisionID, option, text); err != nil {
		return approver.Claim{}, err
	}
	if before.Status != "pending" {
		return approver.Claim{}, errors.New("signed answer: the decision is not pending")
	}
	if !slices.ContainsFunc(before.Options, func(o api.DecisionOption) bool { return o.ID == option }) {
		return approver.Claim{}, errors.New("signed answer: the option was not offered")
	}
	return claim, nil
}

// useSignedNonce は、確かめた署名の使い捨ての値を使ったと記録する（2回目は ErrReplay）。
func (s *Server) useSignedNonce(c approver.Claim, now time.Time) error {
	return s.approverDir().UseNonce(c.Nonce, c.NonceExpiry(), now)
}
