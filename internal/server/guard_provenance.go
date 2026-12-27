package server

import (
	"fmt"
	"os"
	"slices"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/childenv"
	"github.com/kazuph/ikesu/internal/dispatch"
	"github.com/kazuph/ikesu/internal/guard"
	"github.com/kazuph/ikesu/internal/platform"
	"golang.org/x/sys/unix"
)

// guardProvenance は、API の相手（peer）のプロセスが、どこから来たか（2026-12-14、BUG-1・BUG-2）。
//
// 親の pid の鎖だけでは、ペインから離れたプロセスを見分けられない。`( cmd & )` で離れた
// プロセスは親が launchd（pid 1）になり、鎖にペインのシェルが現れないため。そこで、カーネルの
// 見せる次の3つも使う。
//   - セッション: ペインのシェルはセッションの先頭（pty を開くとき setsid する）。離れたプロセスも
//     setsid しない限り、ペインのセッションに残る。
//   - job: このサーバーが走らせている job（ikesu run）のプロセス。job の command は、監視役が
//     setsid したセッションで走る。二重 fork で親が launchd になった孫も、setsid しない限りその
//     セッションに残る。そこで、鎖の各プロセスのセッションとプロセスグループを、job のセッションと
//     runner のプロセスグループに照らす。job のセッションは、job の行が終わった後も、生きた
//     プロセスが残る間は覚えておく（2026-12-14 レビュー、重大）。
//   - 制御端末: 人が打つ CLI は端末を持つ。job・daemon・ssh のコマンド実行（-t なし）は持たない。
//
// どれかを読めないときは err を返す。呼び出し側は「外」とは見なさない（fail closed）。
type guardProvenance struct {
	chain []processIdentity
	// pane は、鎖のどれかのプロセスの祖先か、同じセッションの先頭にいるペインの番号（無ければ 0）。
	// job のセッションにいるプロセスは、その job を頼んだ guard の効いたペインの番号。
	pane int
	// inJob は、鎖のどれかが、このサーバーの job のプロセス（job のセッション・runner の
	// プロセスグループにいるもの）であること。
	inJob bool
	// hasTTY は、peer が制御端末を持つこと。
	hasTTY bool
}

// guardJobSession は、job の command が走るセッション（番号は監視役の pid）の覚え書き。
type guardJobSession struct {
	runner int // command（runner）の pid。そのプロセスグループの番号でもある。
	pane   int // job を頼んだ guard の効いたペイン（無い・分からなければ 0）。
	// identity は、セッションの先頭（監視役）の開始時刻（分からなければ空）。同じ番号の先頭が
	// 別の開始時刻で生きていれば、元のセッションは無くなり番号が使い回された（人の端末やペインの
	// シェルかもしれない）ので、覚え書きを消す。
	identity string
}

// guardJobRecoverRows は、サーバーを引き継いだ後に、前のサーバーが始めた job のセッションを
// 拾い直すときに見る job の行の数（新しい順）。
const guardJobRecoverRows = 512

func (s *Server) guardProvenance(peer int) (guardProvenance, error) {
	chain, err := guardAncestry(peer)
	if err != nil {
		return guardProvenance{}, err
	}
	if s.sup == nil || s.app == nil {
		return guardProvenance{}, fmt.Errorf("pane state unavailable")
	}
	out := guardProvenance{chain: chain}
	sessions := make([]int, len(chain))
	groups := make([]int, len(chain))
	for n, process := range chain {
		sid, tty, ok := platform.ProcSession(process.pid)
		if !ok {
			return guardProvenance{}, fmt.Errorf("cannot inspect process session")
		}
		pgid, err := unix.Getpgid(process.pid)
		if err != nil || pgid <= 0 {
			return guardProvenance{}, fmt.Errorf("cannot inspect process group")
		}
		sessions[n], groups[n] = sid, pgid
		if n == 0 {
			out.hasTTY = tty
		}
	}
	state := s.app.State()
	for _, ws := range state.Workspaces {
		for _, id := range state.WorkspacePaneIDs(ws) {
			pane := s.sup.Get(id)
			if pane == nil {
				continue
			}
			shell := pane.ShellPID()
			if shell <= 1 {
				continue
			}
			for n, process := range chain {
				if process.pid == shell || sessions[n] == shell {
					out.pane = id
				}
			}
		}
	}
	store, err := s.db()
	if err != nil {
		return guardProvenance{}, err
	}
	jobs, err := store.ActiveRunnerPIDs()
	if err != nil {
		return guardProvenance{}, err
	}
	s.guardJobMu.Lock()
	defer s.guardJobMu.Unlock()
	if err := s.refreshGuardJobSessionsLocked(store, jobs); err != nil {
		return guardProvenance{}, err
	}
	for n, process := range chain {
		job, inSession := s.guardJobSessions[sessions[n]]
		inGroup := slices.Contains(jobs, groups[n])
		for _, j := range s.guardJobSessions {
			inGroup = inGroup || j.runner == groups[n]
		}
		if inSession || inGroup || slices.Contains(jobs, process.pid) {
			out.inJob = true
			if inSession && job.pane != 0 && out.pane == 0 {
				// guard の効いたペインから頼まれた job の中のプロセスは、そのペインのもの。
				out.pane = job.pane
			}
		}
	}
	return out, nil
}

// noteGuardJobSession は、始めた job の command のセッション（session）を覚える。古い監視役が
// セッションを返さないときは、command のセッションを読む。pane は job を頼んだ guard の効いた
// ペイン（無ければ 0）。
func (s *Server) noteGuardJobSession(session, runner, pane int) {
	if session <= 1 {
		if sid, _, ok := platform.ProcSession(runner); ok {
			session = sid
		}
	}
	if session <= 1 {
		return
	}
	identity, _ := jobProcessIdentity(session)
	s.guardJobMu.Lock()
	defer s.guardJobMu.Unlock()
	if s.guardJobSessions == nil {
		s.guardJobSessions = map[int]guardJobSession{}
	}
	job := s.guardJobSessions[session]
	if job.identity != "" && identity != "" && job.identity != identity {
		job = guardJobSession{}
	}
	if identity != "" {
		job.identity = identity
	}
	job.runner = runner
	if pane != 0 {
		job.pane = pane
	}
	s.guardJobSessions[session] = job
}

// recordGuardJob は、ペインの guard を渡して始めた job の runner の pid から、そのセッションを覚える。
func (s *Server) recordGuardJob(pid, pane int) {
	if pid <= 1 || pane == 0 {
		return
	}
	s.noteGuardJobSession(0, pid, pane)
}

// refreshGuardJobSessionsLocked は、job のセッションの覚え書きを今の状態に合わせる。動いている
// job（runners）のセッションを足し、サーバーを引き継いだ直後は前のサーバーが始めた job の
// セッションも記録ファイルから拾う。生きたプロセスの残らないセッションだけを消す。プロセスの
// 一覧を読めないときは何も消さない（fail closed）。
func (s *Server) refreshGuardJobSessionsLocked(store *dispatch.Store, runners []int) error {
	if s.guardJobSessions == nil {
		s.guardJobSessions = map[int]guardJobSession{}
	}
	known := func(runner int) bool {
		for _, j := range s.guardJobSessions {
			if j.runner == runner {
				return true
			}
		}
		return false
	}
	for _, runner := range runners {
		if runner <= 1 || known(runner) {
			continue
		}
		if sid, _, ok := platform.ProcSession(runner); ok && sid > 1 {
			if _, exists := s.guardJobSessions[sid]; !exists {
				identity, _ := jobProcessIdentity(sid)
				s.guardJobSessions[sid] = guardJobSession{runner: runner, identity: identity}
			}
		}
	}
	if !s.guardJobsRecovered {
		rows, err := store.CommandRows(guardJobRecoverRows)
		if err != nil {
			return err
		}
		for _, row := range rows {
			if row.LogPath == "" {
				continue
			}
			record, err := readJobRecord(row.LogPath + ".runner")
			if err != nil || record.MonitorPID <= 1 {
				continue
			}
			if _, exists := s.guardJobSessions[record.MonitorPID]; !exists {
				s.guardJobSessions[record.MonitorPID] = guardJobSession{runner: record.PID, identity: record.MonitorIdentity}
			}
		}
		s.guardJobsRecovered = true
	}
	if len(s.guardJobSessions) == 0 {
		return nil
	}
	sids := make(map[int]bool, len(s.guardJobSessions))
	for sid := range s.guardJobSessions {
		sids[sid] = true
	}
	live, ok := platform.LiveSessions(sids)
	if !ok {
		return nil
	}
	for sid, job := range s.guardJobSessions {
		if !live[sid] {
			delete(s.guardJobSessions, sid)
			continue
		}
		if job.identity != "" {
			if current, err := jobProcessIdentity(sid); err == nil && current != job.identity {
				// 先頭の番号が別のプロセスに使い回された。元の job のセッションはもう無い。
				delete(s.guardJobSessions, sid)
			}
		}
	}
	return nil
}

// guardJob は、ikesu run の job を guard に掛ける（BUG-1）。頼んだプロセスがペインと関係する
// （祖先・同じセッション）なら、そのペインの guard で argv を判定し、allow 以外は断る。job の子へ
// そのペインのシムの環境を渡す（job の中で走るコマンドも、ペインの子と同じくシムで判定される）。
// ペインとの関係を確かめられないとき（プロセスを読めない）は、job を始めない（fail closed）。
// ブリッジと版上げの job は対象外（呼び出し側で除く）。
func (s *Server) guardJob(peer processIdentity, cwd string, argv []string) ([]string, *api.Error) {
	env, _, err := s.guardJobPane(peer, cwd, argv)
	return env, err
}

// guardJobPane は guardJob と同じ判定をし、ペインの guard を渡すときはそのペインの番号も返す。
func (s *Server) guardJobPane(peer processIdentity, cwd string, argv []string) ([]string, int, *api.Error) {
	cfg := s.cfg.GuardConfig()
	if !cfg.Active() {
		return nil, 0, nil
	}
	denied := func(v guard.Verdict) *api.Error {
		return &api.Error{Code: "guard_denied", Message: fmt.Sprintf("guard: %s（規則: %s、L%d）。guard の確認が要るコマンドは ikesu run では動かせません。ペインで直接実行して承認を受けてください: %s", v.Decision, v.Rule, v.Tier, v.Reason)}
	}
	prov, err := s.guardProvenance(peer.pid)
	if err == nil && prov.chain[0].start != peer.start {
		// 接続した後に終わり、同じ pid が別のプロセスに使われた。その出所では判定しない。
		err = errNotPeer
	}
	if err != nil {
		// 頼んだプロセスを確かめられない（読めない・すぐ終わった・peer が分からない）。ペインの
		// シムを渡せないので、argv が通っても始めない（2026-12-14 レビュー。fail closed）。
		if v := guard.JobVerdict(cfg, cwd, argv); v.Decision != "allow" {
			return nil, 0, denied(v)
		}
		return nil, 0, &api.Error{Code: "guard_denied", Message: "guard: 頼んだプロセスを確かめられないため job を始めません（すぐ終わるプロセスや離れたプロセスからは頼めません）: " + err.Error()}
	}
	if prov.pane == 0 {
		if prov.inJob {
			// 頼んだペインの分からない job の中からの job は、サーバーの設定で判定する（fail closed）。
			if v := guard.JobVerdict(cfg, cwd, argv); v.Decision != "allow" {
				return nil, 0, denied(v)
			}
		}
		return nil, 0, nil
	}
	pane := s.sup.Get(prov.pane)
	markerPath, root := pane.GuardMarkerPath(), pane.GuardRoot()
	m, active, err := guard.PaneMarker(markerPath, "p"+fmt.Sprint(prov.pane))
	if err != nil {
		return nil, 0, &api.Error{Code: "guard_denied", Message: "guard: ペインの目印を読めないため job を始めません: " + err.Error()}
	}
	if !active || m.Policy == nil {
		// 目印が無い。AI のいないペインなら guard は掛からないが、ペインが閉じた・job を頼んだ
		// guard の効いたペインの目印が消えた・AI のいるペインの目印が消えたときは、サーバーの
		// 設定で判定する（2026-12-14 レビュー、重大。fail closed）。
		if pane == nil || prov.inJob || s.isAgentPane(prov.pane) {
			if v := guard.JobVerdict(cfg, cwd, argv); v.Decision != "allow" {
				return nil, 0, denied(v)
			}
		}
		return nil, 0, nil
	}
	if !m.Policy.Active() {
		return nil, 0, nil
	}
	if m.Policy.EffectiveMode() == "enforce" {
		if v := guard.JobVerdict(*m.Policy, cwd, argv); v.Decision != "allow" {
			return nil, 0, denied(v)
		}
	}
	// job の子の環境は、サーバーの環境を Scrub したもの（job の監督役も同じ環境で起動する）。
	return guard.JobEnv(childenv.Scrub(os.Environ()), root, markerPath, m), prov.pane, nil
}
