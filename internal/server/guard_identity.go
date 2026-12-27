package server

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/guard"
)

type processIdentity struct {
	pid, parent int
	start       string
}

func guardStartBefore(parent, child string) bool {
	parse := func(value string) ([]uint64, bool) {
		parts := strings.Split(value, ":")
		if len(parts) < 1 || len(parts) > 2 {
			return nil, false
		}
		result := make([]uint64, len(parts))
		for n, part := range parts {
			v, err := strconv.ParseUint(part, 10, 64)
			if err != nil {
				return nil, false
			}
			result[n] = v
		}
		return result, true
	}
	a, ok := parse(parent)
	if !ok {
		return false
	}
	b, ok := parse(child)
	if !ok || len(a) != len(b) {
		return false
	}
	for n := range a {
		if a[n] != b[n] {
			return a[n] < b[n]
		}
	}
	return true
}

// guardAncestry checks each generation twice, including parent links. An
// unreadable or changing process is indeterminate, never an outside result.
func guardAncestry(peer int) ([]processIdentity, error) {
	return readAncestry(peer, processIdentity{}, guard.ApprovalProcess)
}

var (
	errNotUnder = errors.New("the process is not under this server")
	errNotPeer  = errors.New("the process that asked has ended")
)

// ancestryUnder is guardAncestry for the processes between peer and top, which
// it must lead to: the same pid with the same start. What is above top is not
// looked at, so it may change meanwhile.
// peer must be the process that connected: by the time of another look its pid
// may belong to a new one.
func ancestryUnder(peer, top processIdentity, process func(int) (int, string, error)) ([]processIdentity, error) {
	if top.pid <= 1 || top.start == "" {
		return nil, fmt.Errorf("this server's own identity is unavailable")
	}
	chain, err := readAncestry(peer.pid, top, process)
	if err == nil && chain[0].start != peer.start {
		return nil, errNotPeer
	}
	return chain, err
}

func readAncestry(peer int, top processIdentity, process func(int) (int, string, error)) ([]processIdentity, error) {
	seen := map[int]bool{}
	var chain []processIdentity
	reached := false
	for pid := peer; pid > 1; {
		if seen[pid] {
			return nil, fmt.Errorf("process ancestry is cyclic or too deep")
		}
		seen[pid] = true
		parent, start, err := process(pid)
		if err != nil || parent < 1 || start == "" {
			return nil, fmt.Errorf("cannot inspect process ancestry")
		}
		if len(chain) > 0 && !guardStartBefore(start, chain[len(chain)-1].start) {
			return nil, fmt.Errorf("process ancestry generation order is inconsistent")
		}
		if pid == top.pid {
			if start != top.start {
				return nil, errNotUnder
			}
			reached = true
			break
		}
		chain = append(chain, processIdentity{pid, parent, start})
		pid = parent
	}
	if top.pid != 0 && !reached {
		return nil, errNotUnder
	}
	if len(chain) == 0 {
		return nil, fmt.Errorf("missing peer identity")
	}
	for _, p := range chain {
		parent, start, err := process(p.pid)
		if err != nil || parent != p.parent || start != p.start {
			return nil, fmt.Errorf("process identity changed during verification")
		}
	}
	if reached {
		if _, start, err := process(top.pid); err != nil || start != top.start {
			return nil, fmt.Errorf("process identity changed during verification")
		}
	}
	return chain, nil
}

// ancestryToBridge checks the ancestry from peer up to (and including) a
// registered bridge in bridges. When peerStart is non-empty, peer itself must
// still belong to that process generation. What is above the matched bridge
// (such as the job supervisor or a retiring server ending right after a live
// handoff) is not inspected, so reparenting above the bridge does not break
// verification. Every process strictly below the bridge must keep both parent
// and start across two looks, and the matched bridge itself must keep its
// registered start.
func ancestryToBridge(peer int, peerStart string, bridges map[int]guardBridgeProcess, process func(int) (int, string, error)) (guardBridgeProcess, int, error) {
	if peer <= 1 || len(bridges) == 0 {
		return guardBridgeProcess{}, 0, errNotUnder
	}
	seen := map[int]bool{}
	var below []processIdentity
	var matched guardBridgeProcess
	matchedPID := 0
	for pid := peer; pid > 1; {
		if seen[pid] {
			return guardBridgeProcess{}, 0, fmt.Errorf("process ancestry is cyclic or too deep")
		}
		seen[pid] = true
		parent, start, err := process(pid)
		if err != nil || parent < 1 || start == "" {
			return guardBridgeProcess{}, 0, fmt.Errorf("cannot inspect process ancestry")
		}
		if pid == peer && peerStart != "" && start != peerStart {
			return guardBridgeProcess{}, 0, errNotPeer
		}
		if len(below) > 0 && !guardStartBefore(start, below[len(below)-1].start) {
			return guardBridgeProcess{}, 0, fmt.Errorf("process ancestry generation order is inconsistent")
		}
		if b, ok := bridges[pid]; ok && b.Start != "" && start == b.Start {
			matched = b
			matchedPID = pid
			break
		}
		below = append(below, processIdentity{pid, parent, start})
		pid = parent
	}
	if matchedPID == 0 {
		return guardBridgeProcess{}, 0, errNotUnder
	}
	for _, p := range below {
		parent, start, err := process(p.pid)
		if err != nil || parent != p.parent || start != p.start {
			return guardBridgeProcess{}, 0, fmt.Errorf("process identity changed during verification")
		}
	}
	if _, start, err := process(matchedPID); err != nil || start != matched.Start {
		return guardBridgeProcess{}, 0, fmt.Errorf("process identity changed during verification")
	}
	return matched, matchedPID, nil
}

func (s *Server) guardIdentity(req *api.Request) api.Response {
	var p api.GuardIdentityParams
	if err := req.DecodeParams(&p); err != nil {
		return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
	}
	if p.PID <= 1 || p.PID != req.PeerPID || p.StartTime == "" {
		return api.Failure(req.ID, "guard_identity_unknown", "guard process identity does not match peer")
	}
	_, start, err := guard.ApprovalProcess(p.PID)
	if err != nil || start != p.StartTime {
		return api.Failure(req.ID, "guard_identity_unknown", "guard process generation is unavailable or changed")
	}
	n, err := strconv.Atoi(strings.TrimPrefix(p.PaneID, "p"))
	if err != nil || n <= 0 || p.PaneID != "p"+strconv.Itoa(n) {
		return api.Failure(req.ID, api.ErrInvalidRequest, "invalid guard pane")
	}
	if p.LineStart {
		// 対話のシェルで新しい行が来た。その行より前に、このシェルが持ち主だった行の承認を消す。
		if parent, _, err := guard.ApprovalProcess(p.PID); err == nil && parent > 1 {
			s.clearGuardLineBindings(parent)
		}
	}
	chain, err := guardAncestry(req.PeerPID)
	if err != nil {
		return api.Failure(req.ID, "guard_identity_unknown", err.Error())
	}
	match := false
	if _, _, _, exists := s.findPane(p.PaneID); exists {
		pane := s.sup.Get(n)
		if pane == nil {
			return api.Failure(req.ID, "guard_identity_unknown", "pane process unavailable")
		}
		pid, start := pane.ShellIdentity()
		if pid <= 1 || start == "" {
			return api.Failure(req.ID, "guard_identity_unknown", "pane generation unavailable")
		}
		for _, process := range chain {
			if process.pid == pid {
				if process.start != start {
					return api.Failure(req.ID, "guard_identity_unknown", "pane generation changed")
				}
				match = true
				break
			}
		}
	}
	if match {
		marker := s.sup.Get(n).GuardMarkerPath()
		if marker == "" {
			marker = filepath.Join(s.guardRoot(), "guard", "agent-panes", "p_"+strconv.Itoa(n)+".json")
		}
		if _, err := os.Lstat(marker); os.IsNotExist(err) {
			match = false
		} else if err != nil {
			return api.Failure(req.ID, "guard_identity_unknown", "cannot inspect pane marker")
		}
	}
	policy := api.MarshalParams(s.cfg.GuardConfig())
	digest := sha256.Sum256(policy)
	result := api.GuardIdentityResult{Type: "guard_identity", Match: match, Policy: policy, PolicyDigest: hex.EncodeToString(digest[:])}
	if match {
		if ws := s.spaceWorkspace(p.PaneID); ws != nil && ws.Generation != "" {
			result.WorkspaceID = fmtWorkspaceID(ws.ID)
			result.WorkspaceGeneration = ws.Generation
			if guardEntryArgv(req.PeerPID) == nil {
				return api.Success(req.ID, result) // only the guard itself learns of the grants
			}
			result.SpaceGrants = s.workspaceGrants(result.WorkspaceID, result.WorkspaceGeneration, time.Now(), s.guardPaneEntered[s.app.State().PaneGeneration(n)])
		}
	}
	return api.Success(req.ID, result)
}

// guardRoot は、このサーバーが新しいペインの guard の作業フォルダを置く場所。default のセッションは
// 今までどおり状態のフォルダの直下（動いているペインと同じ場所）、ほかのセッションはそのセッションの
// フォルダの下にする。試験用のセッションが本番の p_N のフォルダを作り直し合わないため（Issue #67）。
func (s *Server) guardRoot() string {
	if s.session == "" || s.session == "default" || s.dir == "" {
		return api.StateDir()
	}
	return s.dir
}
