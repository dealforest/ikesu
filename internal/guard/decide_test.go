package guard

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"math/rand"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

// equivScenario は、authorize と authorizeLegacy に同じに渡す入力。
type equivScenario struct {
	decision  string // ask・allow・block・deny・その他
	tier      int    // 0〜4（ask の範囲外は L3 になる）
	marker    string // pane・outside・pane-record・outside-record・disabled・broken・none
	space     string // none・valid・expired・empty
	grant     string // none・temp・day
	outer     bool   // 外側のコマンドの承認（ApprovedInvocation）が真を返す
	reason    string // valid・none・english
	timeout   bool   // ask_timeout_seconds が正
	answer    string // nil・err・err-created・expired・cancelled・pending・empty・text・approve・day_allow・space_12h・reject
	runtime   bool
	grantKind string // GrantClass（空・delegate）
}

func (s equivScenario) String() string {
	type plain equivScenario
	return fmt.Sprintf("%+v", plain(s))
}

var (
	equivDecisions = []string{"ask", "allow", "block", "deny", "weird"}
	equivTiers     = []int{0, 1, 2, 3, 4}
	equivMarkers   = []string{"pane", "outside", "pane-record", "outside-record", "disabled", "broken", "none"}
	equivSpaces    = []string{"none", "valid", "expired", "empty"}
	equivGrants    = []string{"none", "temp", "day"}
	equivReasons   = []string{"valid", "none", "english"}
	equivAnswers   = []string{"nil", "err", "err-created", "expired", "cancelled", "pending", "empty", "text", "approve", "day_allow", "space_12h", "reject"}
	equivClasses   = []string{"", "delegate"}
)

// equivOutcome は、1回の authorize の外から見える結果（時刻を除く）。
type equivOutcome struct {
	Allowed   bool
	Out       string
	Asks      []map[string]any
	Decisions []map[string]any
	Grants    []string
	Asked     int
	Options   []string
}

func runEquivScenario(t *testing.T, root string, env map[string]string, now time.Time, memo *probeMemo, s equivScenario, impl func(Config, string, Input, string, *bytes.Buffer, Await, *Verdict) bool) [2]equivOutcome {
	t.Helper()
	for _, p := range []string{tempApprovalFile(root), AsksPath(root), filepath.Join(root, "guard", "decisions.jsonl"), filepath.Join(root, "guard", "undetermined-seen.json")} {
		_ = os.Remove(p)
	}
	work := filepath.Join(root, "work")
	e := map[string]string{}
	for k, v := range env {
		e[k] = v
	}
	// git を探さない PATH にする（許可の鍵は作業フォルダから作られる）。場面ごとに git を起こすと
	// 1件に数十ミリ秒かかり、組み合わせを流しきれないため。
	e["PATH"] = filepath.Join(root, "nobin")
	switch s.reason {
	case "valid":
		e["AI_GUARD_REQUEST_REASON"] = "試験のために確認する"
	case "english":
		e["AI_GUARD_REQUEST_REASON"] = "for the test"
	default:
		delete(e, "AI_GUARD_REQUEST_REASON")
	}
	i := Input{Command: "git", Args: []string{"clean", "-fd"}, Cwd: work, Env: e, runtimeLine: s.runtime, probes: memo}
	timeout := 300
	if !s.timeout {
		timeout = 0
	}
	policy := &Config{AskTimeoutSeconds: &timeout}
	mk := func(outside bool, mode string) *Marker {
		p := *policy
		p.Mode = mode
		return &Marker{OutsidePane: outside, Pane: "p1", Agent: "codex", Workspace: "w1", Cwd: work, Socket: filepath.Join(root, "socket"), Mode: "enforce", Policy: &p}
	}
	switch s.marker {
	case "pane":
		i.VerifiedOutside = mk(false, "")
	case "outside":
		i.VerifiedOutside = mk(true, "")
	case "pane-record":
		i.VerifiedOutside = mk(false, "record")
	case "outside-record":
		i.VerifiedOutside = mk(true, "record")
	case "disabled":
		m := mk(false, "")
		off := false
		m.Policy.Enabled = &off
		i.VerifiedOutside = m
	case "broken":
		e["IKESU_GUARD_MARKER"] = filepath.Join(root, "no-such-marker")
	case "none":
		delete(e, "IKESU_GUARD_MARKER")
	}
	switch s.space {
	case "valid", "expired", "empty":
		identity := &api.GuardIdentityResult{Match: true, WorkspaceID: "w1", WorkspaceGeneration: "g1"}
		expires := now.Add(time.Hour)
		if s.space == "expired" {
			expires = now.Add(-time.Hour)
		}
		if s.space != "empty" {
			identity.SpaceGrants = []api.GuardSpaceGrant{{Class: "delegate", Expires: expires}, {Class: "dangerous", Expires: expires}}
		}
		i.SpaceIdentity = identity
	}
	if s.outer {
		i.ApprovedInvocation = func(string, string) bool { return true }
	}
	ov := Verdict{Decision: s.decision, Rule: "dangerous", Reason: "試験の判定", Tier: s.tier, GrantClass: s.grantKind}
	keys := evaluateVerdict(Config{}, i, ov)
	switch s.grant {
	case "temp":
		if err := WriteApproval(tempApprovalFile(root), keys.TempKey, now.Add(time.Hour)); err != nil {
			t.Fatal(err)
		}
	case "day":
		if err := WriteApproval(tempApprovalFile(root), keys.DayKey, now.Add(time.Hour)); err != nil {
			t.Fatal(err)
		}
	}
	var out [2]equivOutcome
	for run := range out {
		o := &out[run]
		var await Await
		if s.answer != "nil" {
			await = func(p api.DecisionCreateParams, _ time.Duration) (api.Decision, error) {
				o.Asked++
				for _, opt := range p.Options {
					o.Options = append(o.Options, opt.ID)
				}
				d := api.Decision{DecisionID: "d1", Options: p.Options, Status: "answered"}
				pick := func(id string) { d.Answer = &api.DecisionAnswer{OptionID: &id} }
				switch s.answer {
				case "err":
					return api.Decision{}, errors.New("切断")
				case "err-created":
					return api.Decision{DecisionID: "d1"}, errors.New("切断")
				case "expired", "cancelled", "pending":
					d.Status = s.answer
				case "empty":
					d.Answer = &api.DecisionAnswer{}
				case "text":
					text := "文だけ"
					d.Answer = &api.DecisionAnswer{Text: &text}
				default:
					pick(s.answer)
				}
				return d, nil
			}
		}
		var buf bytes.Buffer
		over := ov
		o.Allowed = impl(Config{}, root, i, "shim", &buf, await, &over)
		o.Out = strings.ReplaceAll(buf.String(), root, "{ROOT}")
		o.Asks = readJSONLines(t, AsksPath(root), "ts", "ts_epoch", "wait_ms", "decision_latency_ms")
		o.Decisions = readJSONLines(t, filepath.Join(root, "guard", "decisions.jsonl"), "ts", "ts_epoch")
		if b, err := os.ReadFile(tempApprovalFile(root)); err == nil {
			for _, line := range strings.Split(strings.TrimSpace(string(b)), "\n") {
				if f := strings.Fields(line); len(f) > 0 {
					o.Grants = append(o.Grants, f[0])
				}
			}
		}
	}
	return out
}

func readJSONLines(t *testing.T, path string, drop ...string) []map[string]any {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	var out []map[string]any
	for _, line := range strings.Split(strings.TrimSpace(string(b)), "\n") {
		if line == "" {
			continue
		}
		m := map[string]any{}
		if err := json.Unmarshal([]byte(line), &m); err != nil {
			t.Fatalf("%s: %v", path, err)
		}
		for _, k := range drop {
			delete(m, k)
		}
		out = append(out, m)
	}
	return out
}

// decide へ切り出した authorize は、切り出す前の authorize（authorizeLegacy）と、同じ入力で
// 返り値・表示・asks.jsonl・decisions.jsonl・書いた許可・判断待ちの選択肢が全部同じになる。
// 同じ入力を2回続けて流し、1回目に書いた許可・記録が2回目に効く経路も比べる。
// 既定では ask の全ティア×マーカー×返事（420件）と、固定の種で選んだ120件を流す（5秒前後。
// 1件あたり記録のファイルを書く authorize を4回流すため、これより減らすと次元の組が抜ける）。
// IKESU_DECIDE_EXHAUSTIVE=1 なら選ぶ数を20000件に増やす。
func TestDecideEquivalentToLegacyAuthorize(t *testing.T) {
	t.Parallel()
	newImpl := func(c Config, root string, i Input, via string, out *bytes.Buffer, await Await, ov *Verdict) bool {
		return authorize(c, root, i, via, out, await, ov)
	}
	oldImpl := func(c Config, root string, i Input, via string, out *bytes.Buffer, await Await, ov *Verdict) bool {
		return authorizeLegacy(c, root, i, via, out, await, ov)
	}
	var cases []equivScenario
	// 人に聞く経路は、ask の全ティア×マーカー×返事を全部流す。
	for _, tier := range equivTiers {
		for _, marker := range equivMarkers {
			for _, answer := range equivAnswers {
				cases = append(cases, equivScenario{decision: "ask", tier: tier, marker: marker, space: "none", grant: "none", reason: "valid", timeout: true, answer: answer})
			}
		}
	}
	// ほかの次元は固定の種で選ぶ。
	n := 120
	if os.Getenv("IKESU_DECIDE_EXHAUSTIVE") == "1" {
		n = 20000
	}
	rng := rand.New(rand.NewSource(20261214))
	pick := func(xs []string) string { return xs[rng.Intn(len(xs))] }
	for k := 0; k < n; k++ {
		cases = append(cases, equivScenario{
			decision: pick(equivDecisions), tier: equivTiers[rng.Intn(len(equivTiers))], marker: pick(equivMarkers),
			space: pick(equivSpaces), grant: pick(equivGrants), outer: rng.Intn(2) == 0, reason: pick(equivReasons),
			timeout: rng.Intn(4) != 0, answer: pick(equivAnswers), runtime: rng.Intn(2) == 0, grantKind: pick(equivClasses),
		})
	}
	// 1件あたり authorize を4回（新旧×2回）流し、ファイルの記録もするので、状態のフォルダを
	// 分けて同時に流す。
	const shards = 8
	now := time.Now()
	for shard := 0; shard < shards; shard++ {
		t.Run(fmt.Sprint(shard), func(t *testing.T) {
			t.Parallel()
			root, env := tierAuthorizeRoot(t)
			if err := os.MkdirAll(filepath.Join(root, "work"), 0o700); err != nil {
				t.Fatal(err)
			}
			// git の問い合わせ（作業ツリーの一番上）の答えは全部の場面で同じなので、覚えた答えを使い回す。
			memo := withProbeMemo(Input{}).probes
			for k := shard; k < len(cases); k += shards {
				s := cases[k]
				got := runEquivScenario(t, root, env, now, memo, s, newImpl)
				want := runEquivScenario(t, root, env, now, memo, s, oldImpl)
				if !reflect.DeepEqual(got, want) {
					t.Fatalf("%s\n got %+v\nwant %+v", s, got, want)
				}
			}
		})
	}
	t.Logf("%d scenarios × 2 runs × (new, legacy)", len(cases))
}
