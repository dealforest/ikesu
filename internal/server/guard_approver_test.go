package server

import (
	"crypto/ed25519"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/creack/pty"
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/approver"
)

type approverFixture struct {
	guardPaneFixture
	dir      approver.Dir
	machine  string
	seed     []byte
	detached int // setsid した端末の無いプロセス（ssh のコマンド実行と同じ形）
}

func newApproverFixture(t *testing.T) approverFixture {
	t.Helper()
	f := newGuardPaneFixture(t)
	f.s.guardApproverDir = filepath.Join(t.TempDir(), "guard-approver")
	d := f.s.approverDir()
	machine, err := d.MachineID()
	if err != nil {
		t.Fatal(err)
	}
	seed, public, err := approver.GenerateSeed()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := d.Trust(public, "mac", time.Now()); err != nil {
		t.Fatal(err)
	}
	detached := exec.Command("/bin/sleep", "30")
	detached.SysProcAttr = detachedAttr()
	if err := detached.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = detached.Process.Kill(); _ = detached.Wait() })
	return approverFixture{guardPaneFixture: f, dir: d, machine: machine, seed: seed, detached: detached.Process.Pid}
}

func (f approverFixture) create(t *testing.T) api.Decision {
	t.Helper()
	store, err := f.s.db()
	if err != nil {
		t.Fatal(err)
	}
	d, err := store.CreateDecision(api.DecisionCreateParams{Kind: "command_guard", Title: "試験", Origin: &api.DecisionOrigin{PaneID: "p1"}, Options: []api.DecisionOption{
		{ID: "approve", Label: "承認", Role: "approve"}, {ID: "reject", Label: "却下", Role: "reject"},
	}}, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	return d
}

func (f approverFixture) claim(t *testing.T, decision, option string) approver.Claim {
	t.Helper()
	nonce, err := approver.NewNonce()
	if err != nil {
		t.Fatal(err)
	}
	return approver.Claim{Machine: f.machine, Decision: decision, Option: option, IssuedAt: time.Now().UnixMilli(), Nonce: nonce}
}

func signClaim(t *testing.T, seed []byte, c approver.Claim) string {
	t.Helper()
	blob, err := approver.Sign(seed, c)
	if err != nil {
		t.Fatal(err)
	}
	return blob
}

func (f approverFixture) answer(decision string, peer int, option, signed string) *api.Error {
	req := &api.Request{ID: "answer", Method: api.MethodDecisionAnswer, PeerPID: peer, Params: api.MarshalParams(api.DecisionAnswerParams{DecisionID: decision, OptionID: &option, Responder: "slack", Signed: signed})}
	var resp api.Response
	f.do(func() { resp = f.s.decisionRequestFromDisplay(req, nil) })
	return resp.Err
}

// 2026-12-14: ほかのマシンの登録済みブリッジが署名した承認は、端末の無いプロセス（ssh のコマンド
// 実行）からでも受ける。署名の無い承認・確かめられない署名の承認は断る。
func TestGuardSignedApprovalRelay(t *testing.T) {
	f := newApproverFixture(t)
	// 署名の無い承認は、今までどおり断る。
	unsigned := f.create(t)
	if err := f.answer(unsigned.DecisionID, f.detached, "approve", ""); err == nil || err.Code != "permission_denied" {
		t.Fatalf("unsigned approval from a process without a terminal accepted: %+v", err)
	}
	// 署名した承認は通る。
	d := f.create(t)
	if err := f.answer(d.DecisionID, f.detached, "approve", signClaim(t, f.seed, f.claim(t, d.DecisionID, "approve"))); err != nil {
		t.Fatalf("signed approval refused: %+v", err)
	}
	store, _ := f.s.db()
	got, err := store.Decision(d.DecisionID)
	if err != nil || got.Status != "answered" || got.Answer == nil || got.Answer.OptionID == nil || *got.Answer.OptionID != "approve" {
		t.Fatalf("signed approval not recorded: %+v %v", got, err)
	}

	otherSeed, _, _ := approver.GenerateSeed()
	refuse := func(name, want string, blob func(api.Decision) string, decision func(api.Decision) string, peer int, option string) {
		t.Helper()
		d := f.create(t)
		target := d.DecisionID
		if decision != nil {
			target = decision(d)
		}
		err := f.answer(target, peer, option, blob(d))
		if err == nil || err.Code != "permission_denied" || !strings.Contains(err.Message, want) {
			t.Fatalf("%s: got %+v, want permission_denied containing %q", name, err, want)
		}
		if after, _ := store.Decision(d.DecisionID); after.Status != "pending" {
			t.Fatalf("%s: decision changed to %s", name, after.Status)
		}
	}
	other := f.create(t)
	refuse("wrong decision", "another decision", func(d api.Decision) string { return signClaim(t, f.seed, f.claim(t, other.DecisionID, "approve")) }, nil, f.detached, "approve")
	refuse("wrong machine", "another machine", func(d api.Decision) string {
		c := f.claim(t, d.DecisionID, "approve")
		c.Machine = strings.Repeat("0", 32)
		return signClaim(t, f.seed, c)
	}, nil, f.detached, "approve")
	refuse("untrusted key", "not trusted", func(d api.Decision) string { return signClaim(t, otherSeed, f.claim(t, d.DecisionID, "approve")) }, nil, f.detached, "approve")
	refuse("expired", "too long ago", func(d api.Decision) string {
		c := f.claim(t, d.DecisionID, "approve")
		c.IssuedAt = time.Now().Add(-approver.MaxAge - time.Second).UnixMilli()
		return signClaim(t, f.seed, c)
	}, nil, f.detached, "approve")
	refuse("option not offered", "not offered", func(d api.Decision) string { return signClaim(t, f.seed, f.claim(t, d.DecisionID, "day_allow")) }, nil, f.detached, "day_allow")
	refuse("option differs from the signed one", "another option", func(d api.Decision) string { return signClaim(t, f.seed, f.claim(t, d.DecisionID, "reject")) }, nil, f.detached, "approve")
	refuse("replayed nonce", "already used", func(d api.Decision) string {
		c := f.claim(t, d.DecisionID, "approve")
		if err := f.dir.UseNonce(c.Nonce, c.NonceExpiry(), time.Now()); err != nil {
			t.Fatal(err)
		}
		return signClaim(t, f.seed, c)
	}, nil, f.detached, "approve")
	// ペインの中（子・離れた孤児）からは、正しい署名でも受けない。
	for name, peer := range map[string]int{"pane child": f.child, "pane orphan": f.orphan} {
		refuse("signed from "+name, "outside all panes", func(d api.Decision) string { return signClaim(t, f.seed, f.claim(t, d.DecisionID, "approve")) }, nil, peer, "approve")
	}
	// 却下は、署名が確かめられなくても、今までどおりペインの外なら受ける。
	r := f.create(t)
	if err := f.answer(r.DecisionID, f.detached, "reject", signClaim(t, otherSeed, f.claim(t, r.DecisionID, "reject"))); err != nil {
		t.Fatalf("rejection with an unverifiable signature refused: %+v", err)
	}
}

func (f approverFixture) approverOp(peer int, p api.GuardApproverParams) api.Response {
	var resp api.Response
	f.do(func() {
		resp = f.s.guardApprover(&api.Request{ID: "approver", Method: api.MethodGuardApprover, PeerPID: peer, Params: api.MarshalParams(p)})
	})
	return resp
}

// 2026-12-14: approver の鍵を信頼するのは、ペイン・job の外の端末からだけ。ペインの子・孤児・
// 端末の無いプロセス（ssh のコマンド実行）からは断る。
func TestGuardApproverTrustRequiresTerminal(t *testing.T) {
	f := newApproverFixture(t)
	_, public, err := approver.GenerateSeed()
	if err != nil {
		t.Fatal(err)
	}
	key := approver.FormatPublicKey(public)
	for name, peer := range map[string]int{"pane child": f.child, "pane orphan": f.orphan, "no terminal": f.detached} {
		if resp := f.approverOp(peer, api.GuardApproverParams{Op: "trust", Key: key}); resp.Err == nil || resp.Err.Code != "permission_denied" {
			t.Fatalf("trust from %s accepted: %+v", name, resp.Err)
		}
	}
	trusted, err := f.dir.TrustedPublicKeys()
	if err != nil || len(trusted) != 1 || trusted[0].Equal(public) {
		t.Fatalf("key enrolled from a refused channel: %v %v", trusted, err)
	}
	// ペインの外の端末（pty の先頭）からは信頼できる。
	terminal := exec.Command("/bin/sleep", "30")
	tty, err := pty.Start(terminal)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = terminal.Process.Kill(); _ = terminal.Wait(); _ = tty.Close() })
	// 受付後に PID が外部端末プロセスへ再利用された場合は PeerStart 不一致で断る。
	var staleResp api.Response
	f.do(func() {
		staleResp = f.s.guardApprover(&api.Request{ID: "approver-stale", Method: api.MethodGuardApprover, PeerPID: terminal.Process.Pid, PeerStart: "1:1", Params: api.MarshalParams(api.GuardApproverParams{Op: "trust", Key: key, Label: "stale"})})
	})
	if staleResp.Err == nil || staleResp.Err.Code != "permission_denied" {
		t.Fatalf("trust with stale PeerStart accepted: %+v", staleResp.Err)
	}
	if resp := f.approverOp(terminal.Process.Pid, api.GuardApproverParams{Op: "trust", Key: key, Label: "mac"}); resp.Err != nil {
		t.Fatalf("trust from a terminal refused: %+v", resp.Err)
	}
	trusted, err = f.dir.TrustedPublicKeys()
	if err != nil || len(trusted) != 2 || !trusted[1].Equal(ed25519.PublicKey(public)) {
		t.Fatalf("trusted = %v %v", trusted, err)
	}
	// 外すのは、ペインの中からは断り、ペインの外なら端末が無くてもよい。
	if resp := f.approverOp(f.child, api.GuardApproverParams{Op: "remove", Key: key}); resp.Err == nil {
		t.Fatal("remove from a pane child accepted")
	}
	if resp := f.approverOp(f.detached, api.GuardApproverParams{Op: "remove", Key: key}); resp.Err != nil {
		t.Fatalf("remove refused: %+v", resp.Err)
	}
	// 登録済みブリッジでないプロセスは、署名を認められない。
	for _, peer := range []int{f.child, f.detached, terminal.Process.Pid} {
		resp := f.approverOp(peer, api.GuardApproverParams{Op: "attest"})
		if resp.Err != nil || strings.Contains(string(resp.Result), `"bridge":true`) {
			t.Fatalf("attest for %d = %s %+v", peer, resp.Result, resp.Err)
		}
	}
	resp := f.approverOp(f.detached, api.GuardApproverParams{Op: "machine-id"})
	if resp.Err != nil || !strings.Contains(string(resp.Result), f.machine) {
		t.Fatalf("machine-id = %s %+v", resp.Result, resp.Err)
	}
}
