package server

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/guard"
	"github.com/kazuph/ikesu/internal/plugin"
)

type guardBridgeProcess struct {
	Kind, Start, Binary string

	begun time.Time // when the server started the process; only of an ensure
}

// Replaced only by tests.
var (
	guardBridgeLog          io.Writer = os.Stderr
	lookAtBridgeProcess               = guard.ApprovalProcess
	bridgeExecutableMatches           = matchingExecutable
	bridgeProcArgs                    = guardProcArgs
	guardWaitEntryArgv                = guardEntryArgv
)

// logGuardBridge leaves the steps of a bridge's start in the server's log. A
// bridge is registered once, when it starts, or never.
func logGuardBridge(kind, format string, args ...any) {
	fmt.Fprintf(guardBridgeLog, "ikesu: %s: %s bridge: %s\n", time.Now().Format("2006-01-02T15:04:05.000"), kind, fmt.Sprintf(format, args...))
}

var officialBridgePlugins = map[string]struct{ kind, wrapper string }{
	"kazuph.slack-decisions":      {"slack", "0a875c9f873eae80967683d56c48ca22a0e70c60bf12fb7cd61021b28b054a51"},
	"kazuph.mac-dialog-decisions": {"mac-dialog", "d0ff2ff23f6b4ca929bba19c8c106cd4d130dea0d216c1ba42855e5e2361c32e"},
	"kazuph.android":              {"android", "26c8fd6344f18f0cdac67f3d8e1bc89c3b11aa2b99f803394b86a9f18c68b788"},
}

func officialBridge(p plugin.Installed, argv []string) string {
	if !slices.Equal(argv, []string{"./ensure-daemon"}) {
		return ""
	}
	bridge := officialBridgePlugins[p.ID]
	if bridge.kind == "" {
		return ""
	}
	// Even for a linked developer checkout, match the shipped wrapper.
	// The server then runs its own executable instead of the writable file.
	body, err := os.ReadFile(filepath.Join(p.Root, "ensure-daemon"))
	if err != nil || fmt.Sprintf("%x", sha256.Sum256(body)) != bridge.wrapper {
		return ""
	}
	return bridge.kind
}

func (s *Server) startGuardPlugin(p plugin.Installed, argv []string, cmd *exec.Cmd) error {
	kind := officialBridge(p, argv)
	if kind == "" || s.executable == "" {
		return cmd.Start()
	}
	cmd.Path = s.executable
	cmd.Args = []string{s.executable, "bridge", kind, "ensure"}
	path := os.Getenv("PATH")
	for _, entry := range cmd.Env {
		if value, ok := strings.CutPrefix(entry, "PATH="); ok {
			path = value
		}
	}
	cmd.Env = append(cmd.Env, "IKESU_BIN_PATH="+s.executable,
		"PATH="+filepath.Join(os.Getenv("HOME"), ".local/bin")+":/opt/homebrew/bin:/usr/local/bin:"+path)
	started := guardBridgeProcess{Kind: kind, Binary: s.executable, begun: time.Now()}
	pid, readErr, err := s.startGuardEnsure(cmd, started)
	switch {
	case err != nil:
		return err
	case readErr != nil:
		logGuardBridge(kind, "ensure started (pid %d), its bridge will not be registered: it cannot be read: %v", pid, readErr)
	default:
		logGuardBridge(kind, "ensure started (pid %d)", pid)
	}
	return nil
}

// startGuardEnsure keeps the lock until the ensure is known, because the ensure
// may ask to run its bridge at once.
func (s *Server) startGuardEnsure(cmd *exec.Cmd, started guardBridgeProcess) (pid int, readErr, err error) {
	s.guardBridgeMu.Lock()
	defer s.guardBridgeMu.Unlock()
	if err := cmd.Start(); err != nil {
		return 0, nil, err
	}
	pid = cmd.Process.Pid
	if readErr = lookAgain(func() (bool, error) {
		_, start, err := lookAtBridgeProcess(pid)
		if err == nil && start == "" {
			err = errors.New("no start time")
		}
		started.Start = start
		return err != nil, err
	}); readErr != nil {
		return pid, readErr, nil
	}
	if s.guardBridgeEnsures == nil {
		s.guardBridgeEnsures = map[int]guardBridgeProcess{}
	}
	pruneGuardBridgeProcesses(s.guardBridgeEnsures)
	s.guardBridgeEnsures[pid] = started
	return pid, nil, nil
}

func pruneGuardBridgeProcesses(processes map[int]guardBridgeProcess) {
	for pid, p := range processes {
		_, start, err := lookAtBridgeProcess(pid)
		// One that cannot be read now may still be there.
		if err == nil && start != p.Start || err != nil && syscall.Kill(pid, 0) == syscall.ESRCH {
			delete(processes, pid)
		}
	}
}

func matchingExecutable(pid int, path string) bool {
	exe, err := guard.ApprovalExecutable(pid)
	if err != nil {
		return false
	}
	actual, err := os.Stat(exe)
	if err != nil {
		return false
	}
	expected, err := os.Stat(path)
	return err == nil && os.SameFile(actual, expected)
}

// A look at processes that start and end can fail for a moment. The checks below
// are then made again from the beginning, on the app loop, so only for a moment.
const (
	bridgeLooks    = 4
	bridgeLookWait = 10 * time.Millisecond
)

// lookAgain calls check until it does not ask for another look.
func lookAgain(check func() (again bool, err error)) error {
	var err error
	for i := range bridgeLooks {
		if i > 0 {
			time.Sleep(bridgeLookWait)
		}
		var again bool
		if again, err = check(); !again {
			return err
		}
	}
	return fmt.Errorf("%w (looked %d times)", err, bridgeLooks)
}

// guardBridgeLaunch returns the ensure of this server that peer is under, when
// peer asks to run that bridge.
func (s *Server) guardBridgeLaunch(peer processIdentity, argv []string) guardBridgeProcess {
	if len(argv) < 4 {
		return guardBridgeProcess{}
	}
	cmd := argv[len(argv)-4:]
	if cmd[1] != "bridge" || cmd[3] != "run" {
		return guardBridgeProcess{}
	}
	var launch guardBridgeProcess
	if err := lookAgain(func() (again bool, err error) {
		launch, again, err = s.guardBridgeEnsureOf(peer, cmd[2], cmd[0])
		return again, err
	}); err != nil {
		logGuardBridge(cmd[2], "asked to run by pid %d, not registered: %v", peer.pid, err)
		return guardBridgeProcess{}
	}
	logGuardBridge(launch.Kind, "asked to run by its ensure, %d ms after that started", time.Since(launch.begun).Milliseconds())
	return launch
}

// guardBridgeEnsureOf looks once. again says that a process could not be read or
// changed meanwhile; without it the answer is final.
func (s *Server) guardBridgeEnsureOf(peer processIdentity, kind, binary string) (launch guardBridgeProcess, again bool, err error) {
	s.guardBridgeMu.Lock()
	defer s.guardBridgeMu.Unlock()
	if s.guardSelf.start == "" {
		if _, start, err := lookAtBridgeProcess(os.Getpid()); err == nil {
			s.guardSelf = processIdentity{pid: os.Getpid(), start: start}
		}
	}
	// Right after a handoff this server's parent, the server before it, is about
	// to end. That must not make the ensure unknown, so the look ends here.
	chain, err := ancestryUnder(peer, s.guardSelf, lookAtBridgeProcess)
	if err != nil {
		return guardBridgeProcess{}, !errors.Is(err, errNotUnder) && !errors.Is(err, errNotPeer), err
	}
	for _, entry := range chain {
		p := s.guardBridgeEnsures[entry.pid]
		if p.Start != entry.start || p.Kind != kind || p.Binary != binary {
			continue
		}
		args := guardArgv(guardProcArgs(entry.pid))
		if !matchingExecutable(entry.pid, p.Binary) || len(args) != 4 || !slices.Equal(args[1:], []string{"bridge", p.Kind, "ensure"}) {
			return guardBridgeProcess{}, true, fmt.Errorf("its ensure (pid %d) does not run as it was started", entry.pid)
		}
		return p, false, nil
	}
	return guardBridgeProcess{}, false, errors.New("not under an ensure of this server")
}

func (s *Server) registerGuardBridge(pid int, started string, launch guardBridgeProcess) {
	if launch.Kind == "" {
		return
	}
	if err := lookAgain(func() (bool, error) {
		_, start, err := lookAtBridgeProcess(pid)
		if err == nil && start == "" {
			err = errors.New("no start time")
		}
		if err != nil {
			return true, fmt.Errorf("its process cannot be read: %w", err)
		}
		if start != started {
			return false, errors.New("its process is another one now")
		}
		return false, nil
	}); err != nil {
		logGuardBridge(launch.Kind, "started (pid %d), not registered: %v", pid, err)
		return
	}
	logGuardBridge(launch.Kind, "registered (pid %d), %d ms after its ensure started", pid, time.Since(launch.begun).Milliseconds())
	launch.Start = started
	s.guardBridgeMu.Lock()
	defer s.guardBridgeMu.Unlock()
	if s.guardBridges == nil {
		s.guardBridges = map[int]guardBridgeProcess{}
	}
	pruneGuardBridgeProcesses(s.guardBridges)
	s.guardBridges[pid] = launch
}

func (s *Server) guardBridgeMatches(peer int) bool {
	return s.guardBridgeMatchesPeer(peer, "")
}

// guardWaitPeerIsEntry checks that peer is a guard entry process and, when
// peerStart is non-empty, still belongs to that process generation before and
// after inspecting its argv.
func guardWaitPeerIsEntry(peer int, peerStart string) bool {
	if peerStart != "" {
		if _, start, err := lookAtBridgeProcess(peer); err != nil || start != peerStart {
			return false
		}
	}
	if guardWaitEntryArgv(peer) == nil {
		return false
	}
	if peerStart != "" {
		if _, start, err := lookAtBridgeProcess(peer); err != nil || start != peerStart {
			return false
		}
	}
	return true
}

func (s *Server) guardBridgeMatchesPeer(peer int, peerStart string) bool {
	s.guardBridgeMu.Lock()
	if len(s.guardBridges) == 0 {
		s.guardBridgeMu.Unlock()
		return false
	}
	bridges := maps.Clone(s.guardBridges)
	s.guardBridgeMu.Unlock()

	p, pid, err := ancestryToBridge(peer, peerStart, bridges, lookAtBridgeProcess)
	if err != nil {
		return false
	}
	matchesImage := func() bool {
		if !bridgeExecutableMatches(pid, p.Binary) {
			return false
		}
		argv := guardArgv(bridgeProcArgs(pid))
		return len(argv) == 4 && slices.Equal(argv[1:], []string{"bridge", p.Kind, "run"})
	}
	for range 2 {
		if !matchesImage() {
			return false
		}
	}
	_, start, err := lookAtBridgeProcess(pid)
	if err != nil || start != p.Start {
		return false
	}
	if peerStart != "" && pid != peer {
		_, pStart, pErr := lookAtBridgeProcess(peer)
		if pErr != nil || pStart != peerStart {
			return false
		}
	}
	return true
}

func isSpaceOption(o api.DecisionOption) bool {
	return api.GuardSpaceDuration(o.ID) != 0
}

func withoutSpaceOptions(d api.Decision) api.Decision {
	d.Options = slices.DeleteFunc(slices.Clone(d.Options), isSpaceOption)
	return d
}

// guardDayAllowOffered は、command_guard の判断待ちに「1日許可」を出してよいか（BUG-5、2026-12-14）。
// 1日許可は Origin.Cwd の下の木の全部に効くので、選択肢と範囲は作る側に決めさせない。
//   - 本物の guard の入口（binding のある判断待ち）でなければ出さない。生の decision.create は、
//     選択肢と Origin.Cwd を自由に書けるため。
//   - Origin.Cwd が広すぎる範囲（/・HOME・その上など。guard.DayScopeAllowed）なら出さない。
func guardDayAllowOffered(p api.DecisionCreateParams, binding guardExecutionBinding) bool {
	if binding.Owner <= 1 || binding.ProcessStart == "" || p.Origin == nil {
		return false
	}
	return guard.DayScopeAllowed(p.Origin.Cwd)
}

func withoutDayAllow(options []api.DecisionOption) []api.DecisionOption {
	return slices.DeleteFunc(slices.Clone(options), func(o api.DecisionOption) bool { return o.ID == "day_allow" })
}

// guardInsidePane は、peer がペイン・job の中にいるか（確かめられないときも中と見なす）。
func (s *Server) guardInsidePane(peer int) bool {
	return s.guardInsidePanePeer(peer, "")
}

func (s *Server) guardInsidePanePeer(peer int, peerStart string) bool {
	prov, err := s.guardProvenance(peer)
	if err == nil && peerStart != "" && prov.chain[0].start != peerStart {
		return true
	}
	return err != nil || prov.pane != 0 || prov.inJob
}

// guardDecisionForPeer は、ペイン・job の中から見た判断待ちでは、任せる選択肢と、任せる返事を
// したことを見せない（AI には、承認されたことだけが分かる。2026-12-25 店長の決定）。
// 返事を待つ guard 自身の decision.wait だけは、これを通さない（Request.GuardWaits）。
func (s *Server) guardDecisionForPeer(d api.Decision, peer int) api.Decision {
	return s.guardDecisionViewPeer(peer, "")(d)
}

func (s *Server) guardDecisionForPeerStart(d api.Decision, peer int, peerStart string) api.Decision {
	return s.guardDecisionViewPeer(peer, peerStart)(d)
}

// guardSeesPane は、peer から任せる選択肢を隠すべきか。テストは、調べた回数を数えるために差し替える。
var guardSeesPane = func(s *Server, peer int) bool { return !s.guardBridgeMatches(peer) && s.guardInsidePane(peer) }

// guardDecisionViewPeer は、1回の返事に載せる判断待ちの全部に使う guardDecisionForPeer。peer の居場所は、
// 要る判断待ちが初めて来た時に1回だけ調べる。一覧の全件で調べ直すと、画面の処理が何秒も止まる。
// 結果を次の要求へ持ち越さないよう、要求のたびに作り直す。
func (s *Server) guardDecisionViewPeer(peer int, peerStart string) func(api.Decision) api.Decision {
	inside := sync.OnceValue(func() bool {
		if peerStart == "" {
			return guardSeesPane(s, peer)
		}
		return !s.guardBridgeMatchesPeer(peer, peerStart) && s.guardInsidePanePeer(peer, peerStart)
	})
	return func(d api.Decision) api.Decision {
		if d.Kind != "command_guard" || !slices.ContainsFunc(d.Options, isSpaceOption) || !inside() {
			return d
		}
		return withoutSpaceGrant(d)
	}
}

// withoutSpaceGrant は、任せる選択肢を外し、任せる返事を「承認」にする。
func withoutSpaceGrant(d api.Decision) api.Decision {
	if a := d.Answer; a != nil && a.OptionID != nil && api.GuardSpaceDuration(*a.OptionID) > 0 {
		answer, approve := *a, "approve"
		answer.OptionID = &approve
		if len(answer.OptionIDs) > 0 {
			answer.OptionIDs = []string{approve}
		}
		d.Answer = &answer
	}
	d.GuardSpace = nil
	return withoutSpaceOptions(d)
}

func (s *Server) guardEventForPeer(env api.EventEnvelope, peer int) api.EventEnvelope {
	return s.guardEventForPeerStart(env, peer, "")
}

func (s *Server) guardEventForPeerStart(env api.EventEnvelope, peer int, peerStart string) api.EventEnvelope {
	if strings.HasPrefix(env.Event, "decision_") {
		var d api.Decision
		if json.Unmarshal(env.Data, &d) == nil && d.Kind == "command_guard" {
			env.Data = api.MarshalParams(s.guardDecisionForPeerStart(d, peer, peerStart))
		}
	}
	return env
}

func (s *Server) guardBridgeEnsure(req *api.Request) api.Response {
	var p api.GuardBridgeEnsureParams
	if err := req.DecodeParams(&p); err != nil {
		return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
	}
	engine := s.ensurePlugins()
	owner, action, _, err := engine.Store.ResolveAction(p.PluginID, "start")
	if err != nil {
		return api.Failure(req.ID, "guard_bridge_unavailable", err.Error())
	}
	if !owner.Enabled || officialBridge(owner, action.Command) == "" {
		return api.Failure(req.ID, "guard_bridge_unavailable", "the official bridge start action is unavailable")
	}
	if !p.CheckOnly {
		if _, _, err := engine.Invoke(p.PluginID, action.ID, s.pluginContext(req.ID, nil)); err != nil {
			return api.Failure(req.ID, "guard_bridge_start", err.Error())
		}
	}
	return api.Success(req.ID, api.OkResult{Type: "ok"})
}

func (s *Server) guardBridgeStatus(req *api.Request) api.Response {
	var p api.GuardBridgeStatusParams
	if err := req.DecodeParams(&p); err != nil || p.PID <= 1 {
		return api.Failure(req.ID, api.ErrInvalidRequest, "bridge process ID is required")
	}
	return api.Success(req.ID, api.GuardBridgeStatusResult{Registered: s.guardBridgeMatches(p.PID)})
}
