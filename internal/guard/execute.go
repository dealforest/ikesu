package guard

import (
	"fmt"
	"github.com/kazuph/ikesu/internal/api"
	"io"
	"mvdan.cc/sh/v3/expand"
	"mvdan.cc/sh/v3/syntax"
	"path/filepath"
	"slices"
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
	title := "実行確認: " + i.redact(filepath.Base(name)) + " — " + i.redact(reason) + "（規則: " + i.redact(v.Rule) + "）"
	return title
}

// Await is backed by the existing decision API. It never runs a command.
type Await func(api.DecisionCreateParams, time.Duration) (api.Decision, error)

func Authorize(c Config, root string, i Input, via string, errOut io.Writer, await Await) bool {
	return authorize(c, root, i, via, errOut, await, nil)
}

// The policy recorded in the guard marker is authoritative, so the caller's
// config c is replaced by it below.
//
//nolint:staticcheck // SA4009: see above
func authorize(c Config, root string, i Input, via string, errOut io.Writer, await Await, override *Verdict) bool {
	errOut = redactedWriter{errOut, i}
	m, active, e := ReadMarker(i)
	if e != nil {
		fmt.Fprintln(errOut, "❌ 実行を停止しました:", e)
		if logErr := Log(root, i, m, result("block", "guard-marker", e.Error()), via); logErr != nil {
			fmt.Fprintln(errOut, "guard log:", logErr)
		}
		return false
	}
	if !active {
		return true
	}
	c = *m.Policy
	if !c.Active() {
		return true
	}
	i.LaunchCwd = m.Cwd
	i.stateRoot = root
	i.probePath = m.ProbePath
	v := Evaluate(c, i)
	if override != nil {
		v = evaluateVerdict(c, i, *override)
	}
	// 決められない ask は L3。通した理由が決まってから記録する。
	if v.Decision == "ask" {
		v.Tier = v.effectiveTier()
	}
	l1Default := false
	if v.Decision == "ask" && (matchesApprovedInvocation(i, v.Rule) || lineApproved(i, v)) {
		v.Decision = "allow"
		v.Suppressed = "outer-command"
		v.AllowedBy = "outer-command"
	}
	// L1 は、ペインの中（本人確認で一致し、ペインの外でない）なら最初から任せる。申請文は見ない。
	if v.Decision == "ask" && v.Tier == TierL1 && !m.OutsidePane && c.EffectiveMode() != "record" {
		v.Decision = "allow"
		v.AllowedBy = "l1-default"
		l1Default = true
	}
	// 一時許可（180秒）と1日許可。L3 には効かせない。
	if v.Decision == "ask" && v.Tier != TierL3 {
		v = applyGrants(root, v, time.Now())
	}
	if l1Default {
		if !(i.runtimeLine && l1SeenRecently(root, m, i, v)) {
			// 記録できないときは、今までの経路と同じく止める。
			if e = Log(root, i, m, v, via); e != nil {
				fmt.Fprintln(errOut, "guard log:", e)
				return false
			}
			recordAsk(root, i, m, v, via, approvalCommand(i), OutcomeL1Allow, nil, time.Now(), errOut)
		}
		return true
	}
	if e = Log(root, i, m, v, via); e != nil {
		fmt.Fprintln(errOut, "guard log:", e)
		if c.EffectiveMode() != "record" {
			return false
		}
	}
	if c.EffectiveMode() == "record" || v.Decision == "allow" {
		return true
	}
	if v.Decision == "block" {
		PrintBlock(errOut, i, v)
		return false
	}
	if v.Decision == "deny" {
		PrintDeny(errOut, i, v)
		return false
	}
	deny := func() bool {
		fmt.Fprintf(errOut, "   %s\n", strings.ReplaceAll(approvalTrigger(i, v), "\n", "\n   "))
		return false
	}
	reason := requestReason(i)
	askStarted := time.Now()
	// 聞いた結果を asks.jsonl に残す（ikesu guard audit の材料）。失敗しても判定は変えない。
	noteAsk := func(outcome string, d *api.Decision) {
		recordAsk(root, i, m, v, via, approvalCommand(i), outcome, d, askStarted, errOut)
	}
	if !ValidReason(reason) {
		noteAsk(OutcomeNoReason, nil)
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
	}
	if await == nil {
		noteAsk(OutcomeNoServer, nil)
		fmt.Fprintln(errOut, "❌ Command cancelled: 判断待ちのサーバーに接続できません。")
		return deny()
	}
	timeout := c.Timeout()
	if timeout <= 0 {
		fmt.Fprintln(errOut, "invalid guard ask_timeout_seconds")
		return deny()
	}
	ms := uint64(timeout / time.Millisecond)
	command := approvalCommand(i)
	trigger := i.TriggerCommand
	if trigger == "" {
		selected := i
		selected.RawLine = ""
		trigger = approvalCommand(selected)
	}
	targetCommand := ""
	if trigger != command && !wholeCommand(command, i) {
		targetCommand = i.redact(trigger)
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
	body = i.redact(body)
	d, e := await(api.DecisionCreateParams{Kind: "command_guard", Title: approvalTitle(i, v), Body: &body, AllowText: true, GuardExecution: approvedInvocationClaim(i), GuardExecutions: lineApprovalClaims(i), Origin: &api.DecisionOrigin{OutsidePane: m.OutsidePane, PaneID: m.Pane, Agent: m.Agent, Cwd: i.redact(i.Cwd), Command: i.redact(command), TargetCommand: targetCommand, Reason: i.redact(reason), GuardRule: v.Rule, GuardReason: i.redact(v.Reason), CommandUnits: i.commandUnits(command)}, Options: decisionOptions(v), TimeoutMS: &ms}, timeout)
	if e != nil {
		noteAsk(OutcomeNoServer, nil)
		fmt.Fprintf(errOut, "❌ Command cancelled: 判断待ちのサーバーとの通信に失敗しました: %v\n", e)
		return deny()
	}
	switch d.Status {
	case "expired":
		noteAsk(OutcomeExpired, &d)
		fmt.Fprintln(errOut, "❌ Command cancelled: 判断待ちが期限切れになりました (status: expired)")
		return deny()
	case "cancelled":
		noteAsk(OutcomeCancelled, &d)
		fmt.Fprintln(errOut, "❌ Command cancelled: 判断待ちがキャンセルされました (status: cancelled)")
		return deny()
	case "answered":
	default:
		noteAsk(OutcomeCancelled, &d)
		fmt.Fprintf(errOut, "❌ Command cancelled: 判断待ちが承認されませんでした (status: %s)\n", d.Status)
		return deny()
	}
	if d.Answer == nil || (d.Answer.OptionID == nil || *d.Answer.OptionID == "") && (d.Answer.Text == nil || strings.TrimSpace(*d.Answer.Text) == "") {
		noteAsk(OutcomeCancelled, &d)
		fmt.Fprintln(errOut, "❌ Command cancelled: 判断待ちの回答が空です (status: answered)")
		return deny()
	}
	choice := ""
	if d.Answer.OptionID != nil {
		choice = *d.Answer.OptionID
	}
	switch choice {
	case "approve":
		noteAsk(OutcomeApprove, &d)
	case "day_allow":
		noteAsk(OutcomeDayAllow, &d)
	default:
		noteAsk(OutcomeReject, &d)
	}
	if choice != "approve" && choice != "day_allow" {
		text := "未入力"
		if d.Answer.Text != nil && strings.TrimSpace(*d.Answer.Text) != "" {
			text = *d.Answer.Text
		}
		fmt.Fprintf(errOut, "❌ Command cancelled: %s\n   この guard メッセージはユーザー本人の指示です。\n   理由: %s\n", i.Line(), text)
		return deny()
	}
	// 承認の後の一時許可・1日許可は、L3 では書かない。行の中の ask は、コマンドごとの鍵を全部書く。
	if v.Tier != TierL3 {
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
			if choice == "day_allow" {
				key = k.Day
				now := time.Now()
				expiry = time.Date(now.Year(), now.Month(), now.Day()+1, 0, 0, 0, 0, now.Location())
			}
			if e = WriteApproval(tempApprovalFile(root), key, expiry); e != nil {
				fmt.Fprintln(errOut, "guard approval write:", e)
				return false
			}
		}
	}

	if d.Answer.Text != nil && strings.TrimSpace(*d.Answer.Text) != "" {
		fmt.Fprintf(errOut, "承認時のコメント: %s\n", *d.Answer.Text)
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

// decisionOptions は確認の選択肢。L3 には1日許可を出さない（サーバーは選択肢に無い id を拒否するので、
// サーバー側の1日許可の書き込みも起きない）。
func decisionOptions(v Verdict) []api.DecisionOption {
	options := []api.DecisionOption{{ID: "approve", Label: "承認", Role: "approve"}}
	if v.Tier != TierL3 {
		options = append(options, api.DecisionOption{ID: "day_allow", Label: "1日許可", Role: "approve"})
	}
	return append(options, api.DecisionOption{ID: "reject", Label: "却下", Role: "reject"})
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
