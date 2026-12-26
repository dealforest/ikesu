package guard

import (
	"math/rand"
	"os"
	"slices"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

// decide の入力を全部の組み合わせで流し、権限の性質を確かめる（2026-12-14、監査 06-permissions §2）。
//
// 数え方: decide は、答えに要る事実だけを Need で求める。そこで、最初に決まる入力（判定・ティア・
// 方針・ペインの内外・申請文など）を全部の値で始め、decide が求めた事実だけをその場で全部の値に
// 分けて進める（深さ優先）。こうして、答えに効く入力の組み合わせを1つ残らず通る。
// 求められなかった事実が答えを変えないことは、葉ごとに残りの事実へ値を入れて確かめる
// （既定は乱数で1通り、IKESU_DECIDE_EXHAUSTIVE=1 なら1つずつ全部の値と乱数8通り）。

// decideAnswerKinds は返事の種類。Approval は、選んだ id が出した選択肢の中の approve の役割の
// ときだけ真（サーバーは選択肢に無い id を受け付けない）。
var decideAnswerKinds = []string{"await-err", "await-err-created", "expired", "cancelled", "pending", "empty", "text", "approve", "day_allow", api.GuardSpace10m, api.GuardSpace20m, api.GuardSpace30m, api.GuardSpace1h, api.GuardSpace3h, api.GuardSpace6h, api.GuardSpace12h, api.GuardSpace24h, "reject"}

func decideAnswerOf(kind string, options []string) *decideAnswer {
	switch kind {
	case "await-err":
		return &decideAnswer{AwaitErr: true}
	case "await-err-created":
		return &decideAnswer{AwaitErr: true, Created: true}
	case "expired", "cancelled", "pending":
		return &decideAnswer{Status: kind}
	case "empty":
		return &decideAnswer{Status: "answered", Empty: true}
	case "text":
		return &decideAnswer{Status: "answered"}
	}
	return &decideAnswer{Status: "answered", Choice: kind, Approval: kind != "reject" && slices.Contains(options, kind)}
}

type decideLeaf struct {
	in     decideInput
	r      decideResult
	answer string
	asked  map[decideNeed]bool
}

// walkDecide は、in から decide が求める事実を全部の値に分けて進め、最後の答えごとに leaf を呼ぶ。
func walkDecide(t *testing.T, in decideInput, answer string, asked map[decideNeed]bool, leaf func(decideLeaf)) {
	r := decide(in)
	if r.Need == needNone {
		leaf(decideLeaf{in, r, answer, asked})
		return
	}
	if asked[r.Need] {
		// 調べた事実をもう一度求めたら、authorize は止まらない。
		t.Fatalf("decide asked for %d twice: %+v", r.Need, in)
	}
	next := func(set func(*decideInput)) {
		a := map[decideNeed]bool{r.Need: true}
		for k := range asked {
			a[k] = true
		}
		in := in
		set(&in)
		walkDecide(t, in, answer, a, leaf)
	}
	facts := []fact{factNo, factYes}
	switch r.Need {
	case needVerdict:
		t.Fatal("verdict is enumerated up front")
	case needOuter:
		for _, f := range facts {
			next(func(in *decideInput) { in.Outer = f })
		}
	case needSpace:
		for _, f := range facts {
			next(func(in *decideInput) { in.Space = f })
		}
	case needSpaceImpact:
		for _, f := range facts {
			next(func(in *decideInput) { in.SpaceImpact = f })
		}
	case needSpaceRecord:
		for _, f := range facts {
			next(func(in *decideInput) { in.SpaceRecorded = f })
		}
	case needGrant:
		for _, g := range []grantFact{grantNone, grantTemporary, grantDay} {
			next(func(in *decideInput) { in.Grant = g })
		}
	case needL1Seen:
		for _, f := range facts {
			next(func(in *decideInput) { in.L1Seen = f })
		}
	case needLog:
		for _, f := range facts {
			next(func(in *decideInput) { in.Logged = f })
		}
	case needCount:
		for _, f := range facts {
			for _, classes := range []int{0, 1, 2} {
				next(func(in *decideInput) { in.Counted, in.Classes = f, classes })
			}
		}
	case needAnswer:
		// 判断待ちに出す選択肢は、返事の前に決まっている。
		if r.Options == nil {
			t.Fatalf("asked a human without options: %+v", in)
		}
		for _, kind := range decideAnswerKinds {
			next(func(in *decideInput) {
				in.Answer = decideAnswerOf(kind, r.Options)
				answer = kind
			})
		}
		answer = ""
	case needChanged:
		if in.Answer == nil || !in.Answer.Approval {
			t.Fatalf("recounted the impact before an approval: %+v", in)
		}
		for _, f := range facts {
			next(func(in *decideInput) { in.Changed = f })
		}
	case needWrite:
		// 許可を書くのは、承認の返事があり、対象が変わっていないときだけ。
		if in.Answer == nil || !in.Answer.Approval || in.Changed != factNo || r.Tier == TierL3 || r.Write == grantUnknown {
			t.Fatalf("grant write before approval or at L3: %+v %+v", in, r)
		}
		for _, f := range facts {
			next(func(in *decideInput) { in.Written = f })
		}
	case needNone:
		t.Fatal("a finished result is a leaf, not a question")
	default:
		t.Fatalf("unknown need %d", r.Need)
	}
}

// fillUnasked は、decide が求めなかった事実に値を入れる（答えを変えないことを確かめる）。
func fillUnasked(in decideInput, asked map[decideNeed]bool, rng *rand.Rand, only decideNeed, value int) decideInput {
	pickFact := func(n decideNeed) fact {
		if only != needNone {
			if n != only {
				return factUnknown
			}
			return []fact{factNo, factYes}[value%2]
		}
		return []fact{factNo, factYes}[rng.Intn(2)]
	}
	set := func(n decideNeed, f *fact) {
		if !asked[n] {
			if v := pickFact(n); v != factUnknown {
				*f = v
			}
		}
	}
	set(needOuter, &in.Outer)
	set(needSpace, &in.Space)
	set(needSpaceImpact, &in.SpaceImpact)
	set(needSpaceRecord, &in.SpaceRecorded)
	set(needL1Seen, &in.L1Seen)
	set(needLog, &in.Logged)
	set(needCount, &in.Counted)
	set(needChanged, &in.Changed)
	set(needWrite, &in.Written)
	if !asked[needGrant] && (only == needNone || only == needGrant) {
		in.Grant = []grantFact{grantNone, grantTemporary, grantDay}[value%3]
		if only == needNone {
			in.Grant = []grantFact{grantNone, grantTemporary, grantDay}[rng.Intn(3)]
		}
	}
	if !asked[needAnswer] && (only == needNone || only == needAnswer) {
		kind := decideAnswerKinds[value%len(decideAnswerKinds)]
		if only == needNone {
			kind = decideAnswerKinds[rng.Intn(len(decideAnswerKinds))]
		}
		in.Answer = decideAnswerOf(kind, decideOptions(TierL2, 1))
	}
	return in
}

func checkDecideLeaf(t *testing.T, l decideLeaf) {
	in, r := l.in, l.r
	fail := func(what string) {
		t.Helper()
		t.Fatalf("%s\n in=%+v answer=%q\n  r=%+v", what, in, l.answer, r)
	}
	ask := in.Decision == "ask"
	tier := in.Tier
	if ask && (tier < TierL1 || tier > TierL3) {
		tier = TierL3
	}
	approval := in.Answer != nil && in.Answer.Approval
	human := r.Options != nil // 人に聞いた
	if r.Allow == (r.Stop != "") {
		fail("exactly one of allow/stop must hold")
	}
	// 範囲外のティアの ask は L3 として扱う。
	if ask && r.Tier != tier {
		fail("ask tier not normalised to L3")
	}
	// 印を読めなければ通さない。
	if in.MarkerErr && r.Allow {
		fail("marker error allowed")
	}
	// スペースの中の確認には必ず「任せる」を出し、L3 では30分までの長さだけにする（2026-12-25
	// 店長の決定）。通さない答えも含め、人に聞いた全部の葉で確かめる。
	if r.Options != nil {
		var want []string
		danger := r.Tier < TierL1 || r.Tier > TierL2
		switch {
		case in.Classes > 0 && danger:
			want = []string{"approve", api.GuardSpace10m, api.GuardSpace20m, api.GuardSpace30m, "reject"}
		case in.Classes > 0:
			want = append(append([]string{"approve"}, api.GuardSpaceOptions...), "reject")
		case danger:
			want = []string{"approve", "reject"}
		default:
			want = []string{"approve", "day_allow", "reject"}
		}
		if !slices.Equal(r.Options, want) {
			fail("wrong options for this tier")
		}
	}
	if !r.Allow {
		return
	}
	// 以下、通した答え。
	enforced := in.Active && in.PolicyActive && !in.MarkerErr && !in.Record
	if !enforced {
		return // 印が無い・方針が無効・record は、判定を強制しない（仕様）
	}
	if in.Logged == factNo {
		fail("allowed although decisions.jsonl could not be written")
	}
	if human {
		// 人に聞くのは、日本語の申請文があり、判断待ちのサーバーと正しい待ち時間があるときだけ。
		if !in.ReasonValid || !in.AwaitAvailable || !in.TimeoutPositive {
			fail("asked a human without a valid request reason, server or timeout")
		}
		// P-b: 返事が無い・空・却下・文だけ・期限切れ・キャンセル・通信失敗では通さない。
		if !approval || !slices.Contains([]string{"approve", "day_allow", api.GuardSpace10m, api.GuardSpace20m, api.GuardSpace30m, api.GuardSpace1h, api.GuardSpace3h, api.GuardSpace6h, api.GuardSpace12h, api.GuardSpace24h}, l.answer) {
			fail("allowed without an approval answer")
		}
		// 承認の選択肢は、出した選択肢の中のものだけ。
		if !slices.Contains(r.Options, l.answer) {
			fail("allowed by an option that was not offered")
		}
		// P-d: 承認のあとで対象が変われば止める。
		if in.Changed != factNo {
			fail("allowed although the target changed after approval")
		}
		// L3 に1日許可は出さず、承認の後も一時許可・1日許可を書かない。
		if r.Tier == TierL3 && (slices.Contains(r.Options, "day_allow") || r.Write != grantUnknown) {
			fail("L3 offered day_allow or wrote a grant")
		}
		if r.Tier != TierL3 && in.Written != factYes {
			fail("allowed although the grant could not be written")
		}
		return
	}
	// 人に聞かずに通した。元の判定が allow 以外なら、通した理由の事実が必ずある。
	if in.Decision == "allow" && r.AllowedBy == in.AllowedBy {
		return
	}
	if !ask {
		fail("non-ask verdict (block/deny/unknown) auto-allowed")
	}
	switch r.AllowedBy {
	case "outer-command":
		if in.Outer != factYes {
			fail("outer-command without an approved claim")
		}
	case "l1-default":
		if tier != TierL1 || in.OutsidePane {
			fail("l1-default outside L1 in a pane")
		}
	case "space-grant":
		if in.Space != factYes || in.SpaceImpact != factYes || in.SpaceRecorded != factYes {
			fail("space-grant without a matching, counted and recorded grant")
		}
	case string(grantTemporary), string(grantDay):
		// P-a: L3 は一時許可・1日許可では通さない。
		if tier == TierL3 {
			fail("L3 auto-allowed by a temporary/day grant")
		}
		if string(in.Grant) != r.AllowedBy {
			fail("grant allow without that grant")
		}
	default:
		fail("auto-allowed without a traceable grant")
	}
}

func TestDecideExhaustive(t *testing.T) {
	started := time.Now()
	exhaustive := os.Getenv("IKESU_DECIDE_EXHAUSTIVE") == "1"
	rng := rand.New(rand.NewSource(20261214))
	bools := []bool{false, true}
	leaves, l3Space, l3Classes, l2Space, perturbed := 0, 0, 0, 0, 0
	for _, markerErr := range bools {
		for _, active := range bools {
			for _, policy := range bools {
				for _, decision := range []string{"allow", "ask", "block", "deny", "", "weird"} {
					for _, tier := range []int{-1, 0, 1, 2, 3, 4} {
						for _, record := range bools {
							for _, outside := range bools {
								for _, runtime := range bools {
									for _, reason := range bools {
										for _, await := range bools {
											for _, timeout := range bools {
												for _, by := range []string{"", "default"} {
													in := decideInput{MarkerErr: markerErr, Active: active, PolicyActive: policy}
													if r := decide(in); r.Need == needVerdict {
														in = decideInput{MarkerErr: markerErr, Active: active, PolicyActive: policy, Evaluated: true,
															Decision: decision, Tier: tier, AllowedBy: by, Record: record, OutsidePane: outside, RuntimeLine: runtime,
															ReasonValid: reason, AwaitAvailable: await, TimeoutPositive: timeout}
													} else if decision != "allow" || tier != -1 || record || outside || runtime || reason || await || timeout || by != "" {
														continue // 判定の前に答えが出る組は1回だけ
													}
													walkDecide(t, in, "", map[decideNeed]bool{}, func(l decideLeaf) {
														leaves++
														checkDecideLeaf(t, l)
														if l.r.Allow && l.r.AllowedBy == "space-grant" {
															if l.r.Tier == TierL3 {
																l3Space++
															} else {
																l2Space++
															}
														}
														if l.r.Options != nil && l.r.Tier == TierL3 && l.in.Classes > 0 {
															l3Classes++
														}
														check := func(other decideInput) {
															perturbed++
															got := decide(other)
															if got.Need != needNone || got.Allow != l.r.Allow || got.Stop != l.r.Stop || got.AllowedBy != l.r.AllowedBy || got.Write != l.r.Write {
																t.Fatalf("an unasked fact changed the answer:\n in=%+v\nother=%+v\n r=%+v\ngot=%+v", l.in, other, l.r, got)
															}
														}
														check(fillUnasked(l.in, l.asked, rng, needNone, 0))
														if exhaustive {
															for _, n := range []decideNeed{needOuter, needSpace, needSpaceImpact, needSpaceRecord, needGrant, needL1Seen, needLog, needCount, needAnswer, needChanged, needWrite} {
																for v := 0; v < len(decideAnswerKinds); v++ {
																	check(fillUnasked(l.in, l.asked, rng, n, v))
																}
															}
															for k := 0; k < 8; k++ {
																check(fillUnasked(l.in, l.asked, rng, needNone, 0))
															}
														}
													})
												}
											}
										}
									}
								}
							}
						}
					}
				}
			}
		}
	}
	// 性質が空振りしていないこと: L3 で class のある確認と、L3・L2 のスペース許可で通る道を、
	// どれも通っている。
	if leaves == 0 || l3Space == 0 || l3Classes == 0 || l2Space == 0 {
		t.Fatalf("enumeration did not reach the expected paths: leaves=%d l3Space=%d l3Classes=%d l2Space=%d", leaves, l3Space, l3Classes, l2Space)
	}
	t.Logf("decide: %d answer paths, %d perturbation checks, %d L3 asks with grant classes, %d L1/L2 asks allowed by a space grant, %v", leaves, perturbed, l3Classes, l2Space, time.Since(started))
}

// L3（と、L3 として扱う決められないティア）には、1日許可も、30分より長いスペース許可も出さない。
// ティアと class の数の全部の組。
func TestDecideOptionsNoGrantsAtL3(t *testing.T) {
	t.Parallel()
	for _, tier := range []int{-1, 0, 1, 2, 3, 4} {
		for classes := 0; classes <= 3; classes++ {
			got := decideOptions(tier, classes)
			var want []string
			for _, o := range decisionOptions(Verdict{Tier: tier}, make([]string, classes)...) {
				want = append(want, o.ID)
			}
			if !slices.Equal(got, want) {
				t.Fatalf("decideOptions(%d,%d)=%v, decisionOptions=%v", tier, classes, got, want)
			}
			if tier < TierL1 || tier > TierL2 {
				want := []string{"approve", "reject"}
				if classes > 0 {
					want = []string{"approve", "space_10m", "space_20m", "space_30m", "reject"}
				}
				if !slices.Equal(got, want) {
					t.Fatalf("L3 options with %d classes: %v", classes, got)
				}
				for _, id := range got {
					if api.GuardSpaceDuration(id) > 30*time.Minute {
						t.Fatalf("L3 offers more than 30 minutes: %v", got)
					}
				}
			}
			if (tier == TierL1 || tier == TierL2) && slices.Contains(got, api.GuardSpace12h) != (classes > 0) {
				t.Fatalf("L%d space grant options with %d classes: %v", tier, classes, got)
			}
			// Every space duration, or none of them: 1h・3h・6h・12h・24h in order after 承認.
			if (tier == TierL1 || tier == TierL2) && classes > 0 && !slices.Equal(got[1:len(got)-1], api.GuardSpaceOptions) {
				t.Fatalf("L%d space grant durations: %v", tier, got)
			}
			for _, id := range api.GuardSpaceOptions {
				if (tier < TierL1 || tier > TierL2 || classes == 0) && slices.Contains(got, id) {
					t.Fatalf("tier %d with %d classes offers %s: %v", tier, classes, id, got)
				}
			}
			if got[0] != "approve" || got[len(got)-1] != "reject" {
				t.Fatalf("options order: %v", got)
			}
		}
	}
}

// スペース許可の照合（matchSpaceGrants）を、ask の並び（1〜3件・ティア・class）×許可（class・期限）の
// 全部の組で流す。通すのは、L1 以外の ask の class が全部、期限内の同じ class の許可で覆われる
// ときだけ（L2 の一時許可・1日許可は、この試験の状態のフォルダには無い）。行のティアは ask の最大。
// L2 までの許可は、同じ規則の L3 の ask を覆わない（L3 用の許可は TestDangerousGrant で確かめる）。
func TestMatchSpaceGrantsProduct(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	now := time.Now()
	classes := []string{"rm", "delegate", "mv"}
	type askSpec struct {
		tier  int
		class string
	}
	var askSets [][]askSpec
	var one []askSpec
	for _, tier := range []int{TierL1, TierL2, TierL3} {
		for _, class := range classes {
			one = append(one, askSpec{tier, class})
		}
	}
	for n := 1; n <= 3; n++ {
		var rec func(prefix []askSpec)
		rec = func(prefix []askSpec) {
			if len(prefix) == n {
				askSets = append(askSets, slices.Clone(prefix))
				return
			}
			for _, a := range one {
				rec(append(prefix, a))
			}
		}
		rec(nil)
	}
	// 許可は class ごとに {無・期限内・期限切れ}。
	states := []string{"none", "valid", "expired"}
	checked := 0
	for _, asks := range askSets {
		for s0 := range states {
			for s1 := range states {
				for s2 := range states {
					state := []int{s0, s1, s2}
					var grants []api.GuardSpaceGrant
					for k, class := range classes {
						switch states[state[k]] {
						case "valid":
							grants = append(grants, api.GuardSpaceGrant{Class: class, Expires: now.Add(time.Hour)})
						case "expired":
							grants = append(grants, api.GuardSpaceGrant{Class: class, Expires: now.Add(-time.Second)})
						}
					}
					i := Input{SpaceIdentity: &api.GuardIdentityResult{Match: true, WorkspaceID: "w1", WorkspaceGeneration: "g1", SpaceGrants: grants}}
					v := Verdict{Decision: "ask", Tier: TierL1}
					var askClasses []string
					want := true
					nonL1 := 0
					for _, a := range asks {
						v.spaceAsks = append(v.spaceAsks, spaceAsk{tier: a.tier, class: a.class, rule: a.class})
						v.Tier = max(v.Tier, a.tier)
						if a.tier == TierL1 {
							continue
						}
						if a.tier == TierL3 {
							want = false
						}
						nonL1++
						if !slices.Contains(askClasses, a.class) {
							askClasses = append(askClasses, a.class)
						}
						if states[state[slices.Index(classes, a.class)]] != "valid" {
							want = false
						}
					}
					if nonL1 == 0 {
						want = false
					}
					slices.Sort(askClasses)
					got := matchSpaceGrants(root, i, v, askClasses, now)
					if (len(got) != 0) != want {
						t.Fatalf("asks=%v grants=%v: matched=%v want %v", asks, grants, got, want)
					}
					// 行のティアが L3 なら、ask の並びにかかわらず覆わない（決められないティアも L3）。
					for _, lineTier := range []int{TierL3, 0, 4} {
						l3 := v
						l3.Tier = lineTier
						if got := matchSpaceGrants(root, i, l3, askClasses, now); len(got) != 0 {
							t.Fatalf("L3 line (tier %d) matched long space grants: asks=%v grants=%v matched=%v", lineTier, asks, grants, got)
						}
					}
					for _, g := range got {
						if !g.Expires.After(now) || !slices.Contains(askClasses, g.Class) {
							t.Fatalf("matched an expired or foreign grant: %+v (asks %v)", g, asks)
						}
					}
					checked++
				}
			}
		}
	}
	t.Logf("matchSpaceGrants: %d combinations", checked)
}

// L1・L2 のスペース許可は 1・3・6・12・24時間の5つを1つの組（Group "space"）で出し、答える画面は
// 「任せる」のボタン1つと時間のプルダウンにする（2026-12-16 店長の依頼）。先頭（1時間）が既定。
// L3 は10・20・30分の3つ（2026-12-25 店長の決定）。
func TestDecisionOptionsSpaceDurationGroup(t *testing.T) {
	t.Parallel()
	for _, tier := range []int{TierL1, TierL2} {
		got := decisionOptions(Verdict{Tier: tier}, "http-write", "aws-profile.team-ro")
		if len(got) != 2+len(api.GuardSpaceOptions) || got[0].ID != "approve" || got[len(got)-1].ID != "reject" {
			t.Fatalf("L%d options: %+v", tier, got)
		}
		button := "任せる（このスペースの http-write・aws-profile.team-ro）"
		for i, id := range api.GuardSpaceOptions {
			o := got[1+i]
			hours := []string{"1時間", "3時間", "6時間", "12時間", "24時間"}[i]
			if o.ID != id || o.Role != "approve" || o.Group != api.GuardSpaceGroup || o.GroupLabel != button ||
				o.Label != hours+button || o.ChoiceLabel() != hours {
				t.Fatalf("L%d option %d: %+v", tier, i, o)
			}
		}
		if slots := api.DecisionOptionSlots(got); len(slots) != 3 || got[slots[1][0]].ID != api.GuardSpace1h {
			t.Fatalf("L%d slots %v: the grouped durations are not one control defaulting to 1h", tier, slots)
		}
		for _, o := range []api.DecisionOption{got[0], got[len(got)-1]} {
			if o.Group != "" || o.GroupLabel != "" {
				t.Fatalf("承認・却下 joined a group: %+v", o)
			}
		}
	}
	for _, tier := range []int{-1, 0, TierL3, 4} {
		got := decisionOptions(Verdict{Tier: tier}, "l3.rm-paths")
		var labels []string
		for _, o := range got[1 : len(got)-1] {
			if o.Group != api.GuardSpaceGroup || o.GroupLabel != "任せる（このスペースの rm-paths）" {
				t.Fatalf("tier %d: %+v", tier, o)
			}
			labels = append(labels, o.ChoiceLabel())
		}
		if !slices.Equal(labels, []string{"10分", "20分", "30分"}) {
			t.Fatalf("tier %d durations: %v", tier, labels)
		}
	}
}
