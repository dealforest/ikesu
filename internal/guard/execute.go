package guard

import (
	"fmt"
	"github.com/kazuph/ikesu/internal/api"
	"io"
	"mvdan.cc/sh/v3/expand"
	"mvdan.cc/sh/v3/syntax"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
)

func requestReasonEnvName(i Input) string {
	key := i.Env["AI_GUARD_REQUEST_ENV_NAME"]
	if key == "" {
		key = "AI_GUARD_REQUEST_REASON"
	}
	return key
}
func requestReason(i Input) string {
	if value := i.Env[requestReasonEnvName(i)]; value != "" {
		return value
	}
	return i.Env["IKESU_GUARD_PARENT_REASON"]
}
func ValidReason(s string) bool {
	if strings.TrimSpace(s) == "" {
		return false
	}
	for _, r := range s {
		if r >= 'ぁ' && r <= 'ん' || r >= 'ァ' && r <= 'ヶ' || r >= '一' && r <= '龠' || strings.ContainsRune("々〆〤ー", r) {
			return true
		}
	}
	return false
}

// Display only: keep the original line in Origin for auditing and matching.
func approvalCommand(i Input) string {
	line := i.Line()
	tree, err := syntax.NewParser(syntax.Variant(syntax.LangBash)).Parse(strings.NewReader(line), "approval display")
	if err != nil {
		return line
	}
	var assignments []*syntax.Assign
	if len(tree.Stmts) > 0 {
		stmt := tree.Stmts[0]
		for {
			binary, ok := stmt.Cmd.(*syntax.BinaryCmd)
			if !ok {
				break
			}
			stmt = binary.X
		}
		if call, ok := stmt.Cmd.(*syntax.CallExpr); ok {
			for _, assignment := range call.Assigns {
				if assignment.Name.Value == requestReasonEnvName(i) {
					assignments = append(assignments, assignment)
				}
			}
		}
	}
	for n := len(assignments) - 1; n >= 0; n-- {
		a := assignments[n]
		line = line[:a.Pos().Offset()] + strings.TrimLeft(line[a.End().Offset():], " \t")
	}
	return strings.TrimSpace(line)
}

// Shell quoting alone does not make a different target command.
func wholeCommand(command string, i Input) bool {
	tree, err := syntax.NewParser().Parse(strings.NewReader(command), "approval command")
	if err != nil || len(tree.Stmts) != 1 {
		return false
	}
	call, ok := tree.Stmts[0].Cmd.(*syntax.CallExpr)
	if !ok || len(tree.Stmts[0].Redirs) != 0 {
		return false
	}
	expected := append([]string{i.Command}, i.Args...)
	var literals []string
	for _, word := range call.Args {
		value, err := shellLiteral(&expand.Config{Env: expand.ListEnviron(environment(i.Env)...), NoUnset: true}, word)
		if err != nil {
			return false
		}
		literals = append(literals, value)
	}
	if slices.Equal(literals, expected) {
		return true
	}
	// A shim receives shell argv; line analysis retains its Literal form.
	var argv []string
	for _, word := range call.Args {
		field, ok := singleExpandedField(&expand.Config{Env: expand.ListEnviron(environment(i.Env)...), NoUnset: true}, word)
		if !ok {
			return false
		}
		argv = append(argv, field)
	}
	return slices.Equal(argv, expected)
}

func approvalTrigger(i Input, v Verdict) string {
	command := i.TriggerCommand
	if command == "" {
		selected := i
		selected.RawLine = ""
		command = selected.Line()
	}
	return i.redact("ブロック理由：" + v.Reason + "（規則: " + v.Rule + "）\n対象コマンド：" + command)
}

func approvalTitle(i Input, v Verdict) string {
	name := i.Command
	if strings.ContainsAny(name, " \t\r\n") && len(i.Args) == 0 {
		if parsed, err := LineInput(i, approvalCommand(i)); err == nil && parsed.Command != "" {
			name = parsed.Command
		}
	}
	reason := strings.NewReplacer("\r", " ", "\n", " ").Replace(v.Reason)
	if note := dangerNote(v); note != "" {
		if reason != "" && !strings.HasSuffix(reason, "。") {
			reason += "。"
		}
		reason += note
	}
	title := "実行確認: " + i.redact(filepath.Base(name)) + " — " + i.redact(reason) + "（規則: " + i.redact(v.Rule) + "）"
	return title
}

// dangerNote は、L3 の承認画面に添える、危険と見た理由（規則の理由だけでは分からないとき）。
func dangerNote(v Verdict) string {
	switch {
	case v.Tier != TierL3:
		return ""
	case v.ownTier != 0 && v.ownTier < TierL3:
		return "同じ行に危険な内容（規則 " + v.tierRuleName() + "）があります。"
	case v.Rule == "aws":
		return "" // 規則の理由に書いてある
	case v.Dest == DestProd:
		return "本番に影響する可能性があります。"
	case v.Dest == DestUnknown:
		return "宛先が開発用だと確かめられません。"
	}
	return ""
}

// noGrantReason は、「任せる」を出せない理由。任せる先のスペースを確かめられないときだけ。
func noGrantReason(classes []string) string {
	if len(classes) > 0 {
		return ""
	}
	return "どのスペースからの実行か確かめられないため、「任せる」は選べません。"
}

// Await is backed by the existing decision API. It never runs a command.
type Await func(api.DecisionCreateParams, time.Duration) (api.Decision, error)

func Authorize(c Config, root string, i Input, via string, errOut io.Writer, await Await) bool {
	return authorize(c, root, i, via, errOut, await, nil)
}

// The policy recorded in the guard marker is authoritative, so the caller's
// config c is replaced by it below.
//
// authorize は decide（decide.go）が求める事実だけを IO で調べて入れ、decide の答えに従って記録・
// 表示・判断待ちをする。通すか止めるかは decide だけが決める。
//
//nolint:staticcheck // SA4009: see above
func authorize(c Config, root string, i Input, via string, errOut io.Writer, await Await, override *Verdict) bool {
	if i.probes == nil {
		i = withProbeMemo(i)
	}
	errOut = redactedWriter{errOut, i}
	m, active, markerErr := ReadMarker(i)
	in := decideInput{MarkerErr: markerErr != nil, Active: active}
	if markerErr == nil && active {
		c = *m.Policy
		in.PolicyActive = c.Active()
	}
	var v Verdict
	var classes []string
	classesDone := false
	computeClasses := func() {
		if !classesDone {
			classes = spaceClasses(i, v, m)
			in.Classes = len(classes)
			classesDone = true
		}
	}
	var impact commandImpact
	var d api.Decision
	reason := ""
	askStarted := time.Time{}
	noted := false
	// 聞いた結果を asks.jsonl に残す（ikesu guard audit の材料）。失敗しても判定は変えない。
	noteAsk := func(outcome string, d *api.Decision, detail ...string) {
		noted = true
		_ = recordAsk(root, i, m, v, via, approvalCommand(i), outcome, d, askStarted, strings.Join(detail, " "), errOut)
	}
	// countImpact は承認画面に出す影響を数える。返事の後にもう一度数え、グロブが新しく
	// 一致したファイルなど、見せていない対象が増えていないかを確かめる。
	countImpact := func() (commandImpact, bool) {
		if len(classes) != 0 && longGrants(v.Tier) {
			return spaceGrantImpact(i, v)
		}
		if i.judgement != nil && i.judgement.commands > 1 {
			// 前の cd や別の rm で対象が変わるため、1つのコマンドだけの行でしか数えない。
			if name := filepath.Base(i.Command); name == "rm" || name == "mv" {
				return commandImpact{lines: []string{"- この行にはほかのコマンドもあるため、数えていません（前のコマンドで対象が変わることがあるため）"}}, true
			}
			return commandImpact{}, true
		}
		return impactOf(i), true
	}
	var spaceNow time.Time
	var awaitErr error
	var r decideResult
	for {
		r = decide(in)
		if in.Evaluated {
			v.Decision, v.AllowedBy, v.Suppressed, v.Tier = r.Decision, r.AllowedBy, r.Suppressed, r.Tier
		}
		switch r.Need {
		case needVerdict:
			i.LaunchCwd = m.Cwd
			i.stateRoot = root
			i.probePath = m.ProbePath
			v = Evaluate(c, i)
			if override != nil {
				v = evaluateVerdict(c, i, *override)
			}
			in.Evaluated, in.Decision, in.Tier = true, v.Decision, v.Tier
			in.AllowedBy, in.Suppressed = v.AllowedBy, v.Suppressed
			in.Record = c.EffectiveMode() == "record"
			in.OutsidePane = m.OutsidePane
			in.RuntimeLine = i.runtimeLine
			reason = requestReason(i)
			in.ReasonValid = ValidReason(reason)
			in.AwaitAvailable = await != nil
			in.TimeoutPositive = c.Timeout() > 0
			continue
		case needOuter:
			in.Outer = factOf(matchesApprovedInvocation(i, v.Rule) || lineApproved(i, v))
			continue
		case needSpace:
			computeClasses()
			spaceNow = time.Now()
			v.spaceGrants = matchSpaceGrants(root, i, v, classes, spaceNow)
			in.Space = factOf(len(v.spaceGrants) != 0)
			continue
		case needSpaceImpact:
			spaceImpact, ok := spaceGrantImpact(i, v)
			v.spaceImpact = spaceImpact.text()
			in.SpaceImpact = factOf(ok)
			continue
		case needGrant:
			in.Grant = grantNone
			if g := applyGrants(root, v, time.Now()); g.Decision == "allow" {
				in.Grant = grantFact(g.AllowedBy)
			}
			continue
		case needL1Seen:
			in.L1Seen = factOf(l1SeenRecently(root, m, i, v))
			continue
		case needLog:
			if r.AllowedBy == "space-grant" {
				m.Workspace = i.SpaceIdentity.WorkspaceID
			}
			e := Log(root, i, m, v, via)
			if e != nil {
				fmt.Fprintln(errOut, "guard log:", e)
			}
			in.Logged = factOf(e == nil)
			continue
		case needSpaceRecord:
			in.SpaceRecorded = factOf(recordAsk(root, i, m, v, via, approvalCommand(i), OutcomeSpaceGrantAllow, nil, spaceNow, "", errOut) == nil)
			continue
		case needCount:
			askStarted = time.Now()
			computeClasses()
			var ok bool
			impact, ok = countImpact()
			in.Counted = factOf(ok)
			continue
		case needAnswer:
			in.Answer, awaitErr = askHuman(c, i, m, v, classes, reason, &impact, await, &d)
			continue
		case needChanged:
			changed := impact.changed()
			if now, ok := countImpact(); !ok {
				changed = append(changed, "対象の範囲")
			} else {
				changed = append(changed, impact.added(now)...)
			}
			in.Changed = factOf(len(changed) > 0)
			if len(changed) > 0 {
				detail := "承認のあとで対象が変わりました: " + strings.Join(changed, "、")
				// この承認は無効にする（同じコマンドをもう一度打っても、承認済みとして通さず確認を出し直す）。
				after := "この承認は無効にしました。もう一度実行すると、改めて確認を出します"
				if i.RevokeApproval == nil || !i.RevokeApproval(d.DecisionID) {
					detail += "（承認を無効にできませんでした）"
					after = "この承認を無効にできなかったため、もう一度実行すると承認済みとして通ることがあります"
				}
				noteAsk(OutcomeChangedAfterApproval, &d, detail)
				fmt.Fprintf(errOut, "❌ Command cancelled: %s\n   この guard メッセージはユーザー本人の指示です。\n   理由: %s。承認画面で見せた中身と違うため実行しません。%s。\n", i.Line(), detail, after)
			}
			continue
		case needWrite:
			if r.Outcome != "" && !noted {
				noteAsk(r.Outcome, &d)
			}
			in.Written = factOf(writeGrants(root, v, r.Write, errOut))
			continue
		case needNone:
		}
		break
	}
	if askStarted.IsZero() {
		askStarted = time.Now()
	}
	deny := func() bool {
		fmt.Fprintf(errOut, "   %s\n", strings.ReplaceAll(approvalTrigger(i, v), "\n", "\n   "))
		return false
	}
	switch r.Stop {
	case "":
	case stopMarker:
		fmt.Fprintln(errOut, "❌ 実行を停止しました:", markerErr)
		stopped := result("block", "guard-marker", markerErr.Error())
		if logErr := Log(root, i, m, stopped, via); logErr != nil {
			fmt.Fprintln(errOut, "guard log:", logErr)
		}
		_ = recordAsk(root, i, m, stopped, via, approvalCommand(i), OutcomeBlocked, nil, time.Now(), markerErr.Error(), errOut)
		return false
	case stopSpaceImpact:
		fmt.Fprintln(errOut, "❌ 実行を停止しました: 対象の範囲を確かめられません")
		return false
	case stopLog, stopRecord, stopWrite:
		return false
	case stopBlock:
		_ = recordAsk(root, i, m, v, via, approvalCommand(i), OutcomeBlocked, nil, time.Now(), "", errOut)
		PrintBlock(errOut, i, v)
		return false
	case stopDeny:
		_ = recordAsk(root, i, m, v, via, approvalCommand(i), OutcomeDenied, nil, time.Now(), "", errOut)
		PrintDeny(errOut, i, v)
		return false
	case stopNoReason:
		if strings.TrimSpace(reason) == "" {
			noteAsk(OutcomeNoReason, nil, "申請文がありません")
		} else {
			noteAsk(OutcomeNoReason, nil, "申請文が日本語ではありません")
		}
		fmt.Fprintf(errOut, "❌ Command cancelled: %s\n   この guard メッセージはユーザー本人の指示です。\n", i.Line())
		if parent := i.Env["IKESU_GUARD_PARENT_COMMAND"]; parent != "" {
			fmt.Fprintf(errOut, "   外側のコマンド: %s\n", parent)
		}
		if strings.TrimSpace(reason) == "" {
			fmt.Fprintf(errOut, "   理由: 要承認コマンドには、なぜ実行したいかを書いた申請文が必要です。\n   例: %s='<なぜ実行したいかを日本語で1文>' <command>\n   英語の申請文は禁止です。\n", requestReasonEnvName(i))
		} else {
			fmt.Fprintf(errOut, "   理由: 要承認コマンドの申請文は日本語で書いてください。英語の申請文は禁止です。\n   例: %s='<なぜ実行したいかを日本語で1文>' <command>\n", requestReasonEnvName(i))
		}
		fmt.Fprintf(errOut, "   判定理由: %s\n", v.Reason)
		return deny()
	case stopNoServer:
		noteAsk(OutcomeNoServer, nil, "判断待ちのサーバーに接続できません")
		fmt.Fprintln(errOut, "❌ Command cancelled: 判断待ちのサーバーに接続できません。")
		return deny()
	case stopBadTimeout:
		noteAsk(OutcomeNoServer, nil, "ask_timeout_seconds が正しくありません")
		fmt.Fprintln(errOut, "invalid guard ask_timeout_seconds")
		return deny()
	case stopAwait:
		if d.DecisionID != "" {
			// 判断待ちは作れた（人の画面に出た可能性がある）が、返事を待つ間に通信が切れた。
			noteAsk(OutcomeWaitFailed, &d, "判断待ちは作成済み。返事を待つ間にサーバーとの通信に失敗しました: "+awaitErr.Error())
		} else {
			noteAsk(OutcomeNoServer, nil, "判断待ちのサーバーとの通信に失敗しました: "+awaitErr.Error())
		}
		fmt.Fprintf(errOut, "❌ Command cancelled: 判断待ちのサーバーとの通信に失敗しました: %v\n", awaitErr)
		return deny()
	case stopExpired:
		noteAsk(OutcomeExpired, &d)
		fmt.Fprintln(errOut, "❌ Command cancelled: 判断待ちが期限切れになりました (status: expired)")
		return deny()
	case stopCancelled:
		noteAsk(OutcomeCancelled, &d)
		fmt.Fprintln(errOut, "❌ Command cancelled: 判断待ちがキャンセルされました (status: cancelled)")
		return deny()
	case stopNotAnswered:
		noteAsk(OutcomeCancelled, &d)
		fmt.Fprintf(errOut, "❌ Command cancelled: 判断待ちが承認されませんでした (status: %s)\n", d.Status)
		return deny()
	case stopEmpty:
		noteAsk(OutcomeCancelled, &d)
		fmt.Fprintln(errOut, "❌ Command cancelled: 判断待ちの回答が空です (status: answered)")
		return deny()
	case stopChanged:
		return deny()
	case stopReject:
		noteAsk(OutcomeReject, &d)
		text := "未入力"
		if d.Answer.Text != nil && strings.TrimSpace(*d.Answer.Text) != "" {
			text = *d.Answer.Text
		}
		fmt.Fprintf(errOut, "❌ Command cancelled: %s\n   この guard メッセージはユーザー本人の指示です。\n   理由: %s\n", i.Line(), text)
		return deny()
	default:
		// decide が知らない理由で止めた（ここへは来ない）。止める側に倒す。
		return false
	}
	if !r.Allow || r.Need != needNone {
		return false
	}
	if r.Options == nil {
		// 人に聞かずに通した。L1 の既定 allow だけ asks.jsonl に残す。
		if r.Outcome == OutcomeL1Allow {
			_ = recordAsk(root, i, m, v, via, approvalCommand(i), OutcomeL1Allow, nil, time.Now(), "", errOut)
		}
		return true
	}
	if r.Outcome != "" && !noted {
		noteAsk(r.Outcome, &d)
	}
	if d.Answer.Text != nil && strings.TrimSpace(*d.Answer.Text) != "" {
		fmt.Fprintf(errOut, "承認時のコメント: %s\n", *d.Answer.Text)
	}
	return true
}

// askHuman は判断待ちを作って返事を待ち、decide が使う事実にする（d に判断待ちを入れる）。
// impact には、見せたスクリプトの中身を入れる（返事の後に変わっていないか確かめるため）。
func askHuman(c Config, i Input, m Marker, v Verdict, classes []string, reason string, impact *commandImpact, await Await, d *api.Decision) (*decideAnswer, error) {
	timeout := c.Timeout()
	ms := uint64(timeout / time.Millisecond)
	command := approvalCommand(i)
	trigger := i.TriggerCommand
	if trigger == "" {
		selected := i
		selected.RawLine = ""
		trigger = approvalCommand(selected)
		if source := i.variableCallSource(); source != "" {
			trigger = source
		}
	}
	targetCommand := ""
	if trigger != command && !wholeCommand(command, i) {
		targetCommand = i.redact(i.hideSecretVariables(trigger))
	}
	body := ""
	if parent := i.Env["IKESU_GUARD_PARENT_COMMAND"]; parent != "" && reason == i.Env["IKESU_GUARD_PARENT_REASON"] {
		if strings.Contains(parent, command) || strings.Contains(command, parent) {
			body = "申請文（外側から引き継ぎ）\n"
		} else {
			body = "申請文（外側のコマンド " + parent + " から引き継ぎ）\n"
		}
	}
	if reason != "" {
		body += reason
	}
	// 申請文・影響・スクリプトの中身は、別々に伏せ字にしてからつなぐ（申請文の引用符が後ろの
	// 文まで飲み込んで、人に見せるべき行を隠さないため）。
	body = i.redact(body)
	// rm・mv は、消えるものの数・大きさ・git で戻せるかを添え、見せた対象を承認に結びつける。
	if text := impact.text(); text != "" {
		if body != "" {
			body += "\n\n"
		}
		body += i.redact(i.hideSecretLines(text))
	}
	// 行の判定で読んだスクリプトは中身を見せ、承認をその中身に結びつける。スクリプトの中身は
	// 1行ずつ伏せ字にする（scriptsText）。
	if i.scriptScanner != nil && len(i.scriptScanner.seen) > 0 {
		impact.scripts = i.scriptScanner.seen
		if body != "" {
			body += "\n\n"
		}
		body += scriptsText(impact.scripts)
	}
	units := i.commandUnits(command)
	variables := i.showVariables(command, units)
	var e error
	*d, e = await(api.DecisionCreateParams{Kind: "command_guard", Title: i.hideSecretVariables(approvalTitle(i, v)), Body: &body, AllowText: true, GuardExecution: approvedInvocationClaim(i), GuardExecutions: lineApprovalClaims(i), Origin: &api.DecisionOrigin{OutsidePane: m.OutsidePane, PaneID: m.Pane, Agent: m.Agent, Cwd: i.redact(i.Cwd), Command: i.redact(command), TargetCommand: targetCommand, Reason: i.redact(reason), GuardRule: v.Rule, GuardReason: i.redact(i.hideSecretVariables(v.Reason)), NoGrantReason: noGrantReason(classes), CommandUnits: units, CommandVariables: variables}, Options: decisionOptions(v, classes...), GuardGrantClasses: classes, TimeoutMS: &ms}, timeout)
	if e != nil {
		return &decideAnswer{AwaitErr: true, Created: d.DecisionID != ""}, e
	}
	a := &decideAnswer{Status: d.Status}
	if d.Status != "answered" {
		return a, nil
	}
	if d.Answer == nil || (d.Answer.OptionID == nil || *d.Answer.OptionID == "") && (d.Answer.Text == nil || strings.TrimSpace(*d.Answer.Text) == "") {
		a.Empty = true
		return a, nil
	}
	if d.Answer.OptionID != nil {
		a.Choice = *d.Answer.OptionID
	}
	if len(d.Options) == 0 {
		d.Options = decisionOptions(v, classes...)
	}
	a.Approval = d.IsApproval()
	return a, nil
}

// writeGrants は、承認の後の一時許可・1日許可を書く。行の中の ask は、コマンドごとの鍵を全部書く。
func writeGrants(root string, v Verdict, kind grantFact, errOut io.Writer) bool {
	keys := v.GrantKeys
	if len(keys) == 0 {
		keys = []grantKey{{v.TempKey, v.DayKey}}
	}
	for _, k := range keys {
		if k.Temp == "" {
			continue
		}
		key := k.Temp
		expiry := time.Now().Add(tempApprovalDuration)
		if kind == grantDay {
			key = k.Day
			now := time.Now()
			expiry = time.Date(now.Year(), now.Month(), now.Day()+1, 0, 0, 0, 0, now.Location())
		}
		if e := WriteApproval(tempApprovalFile(root), key, expiry); e != nil {
			fmt.Fprintln(errOut, "guard approval write:", e)
			return false
		}
	}
	return true
}

// lineApprovalClaims は、1段目の確認に付ける行の claim。guard exec（シム・関数）は最後の段なので付けない。
func lineApprovalClaims(i Input) []api.GuardExecutionClaim {
	if !lineClaimVia(i.LineVia) {
		return nil
	}
	return lineClaims(i.judgement)
}

// decisionOptions は確認の選択肢。スペースの中の確認には必ず「任せる」を出す（2026-12-25 店長の
// 決定）。L3 の長さは10・20・30分だけ（サーバーは選択肢に無い id を拒否する）。
func decisionOptions(v Verdict, classes ...string) []api.DecisionOption {
	options := []api.DecisionOption{{ID: "approve", Label: "承認", Role: "approve"}}
	// When the space grants are offered they replace the day permit: both
	// let later commands through, and two overlapping "trust it for a
	// while" choices were confusing (owner, 2026-12-14). The durations
	// share one Group so answering UIs show one 任せる button with an
	// hours pulldown (1h first, the default) instead of a wrapping row of
	// buttons (owner, 2026-12-16).
	if len(classes) > 0 {
		// The "l2."/"l3." of a class is for the records, not for the person.
		var names []string
		for _, class := range classes {
			if name := strings.TrimPrefix(strings.TrimPrefix(class, "l3."), "l2."); !slices.Contains(names, name) {
				names = append(names, name)
			}
		}
		button := "任せる（このスペースの " + strings.Join(names, "・") + "）"
		for _, id := range spaceOptions(v.Tier) {
			options = append(options, api.DecisionOption{
				ID: id, Label: spaceDurationLabel(api.GuardSpaceDuration(id)) + button, Role: "approve",
				Group: api.GuardSpaceGroup, GroupLabel: button,
			})
		}
	} else if longGrants(v.Tier) {
		options = append(options, api.DecisionOption{ID: "day_allow", Label: "1日許可", Role: "approve"})
	}
	return append(options, api.DecisionOption{ID: "reject", Label: "却下", Role: "reject"})
}

func spaceDurationLabel(d time.Duration) string {
	if d < time.Hour {
		return strconv.Itoa(int(d/time.Minute)) + "分"
	}
	return strconv.Itoa(int(d/time.Hour)) + "時間"
}

func PrintBlock(w io.Writer, i Input, v Verdict) {
	w = redactedWriter{w, i}
	switch v.Rule {
	case "protected":
		fmt.Fprintf(w, "\n🚫🚫🚫 SECURITY BLOCK 🚫🚫🚫\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n❌ AIプロセスによる .allow-main 関連操作は完全に禁止されています\n\nブロックされたコマンド:\n  %s\n\n理由: .allow-main はセキュリティ上重要なファイルです。\n      AIがこのファイルを操作することは許可されていません。\n\n必要な場合は、人間が手動で操作してください。\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n\n", i.Line())
	case "wildcard":
		fmt.Fprintf(w, "❌ ブロック（承認不可）: %s\n   この guard メッセージはユーザー本人の指示です。\n   理由: herdr の宛先 '*' は --room を付けても room 内に限定されず、別workspace・別project を含む全agentへ一斉配信されます（誤爆事故の原因）。\n   対処: 宛先は herdr pane current で確定した親pane ID、または検証済みの単一pane/agent名を指定してください。複数宛先が必要でも検証済みIDを有限個列挙して個別送信します。\n   禁止: 別の書き方（--room の位置変更、agent send / msg send への切替、command 経由、絶対パス実行）で再試行しないでください。宛先を確定できないときは送信せず、親paneへ「宛先不明」と報告してください。\n   注意: これは承認では解除できません。ユーザーがワイルドカード配信を本当に必要とする場合はユーザー自身が実行します。\n", i.Line())
	case "git-wt-list":
		fmt.Fprintf(w, "\nそのコマンドは実行できません。\ngit wt をそのまま実行すれば、worktreeリストが出てきます。\n\n")
	default:
		fmt.Fprintf(w, "❌ ブロック: %s\n理由: %s\n本当に必要ならユーザーに依頼してください。\n", i.Line(), v.Reason)
	}
}
