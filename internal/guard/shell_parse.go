package guard

import (
	"bytes"
	"errors"
	"fmt"
	"path/filepath"
	"strconv"
	"strings"

	"mvdan.cc/sh/v3/expand"
	"mvdan.cc/sh/v3/syntax"
)

// Shell analysis never executes substitutions or invokes a shell. Script
// operands use the bounded file reader; Walk visits function bodies as well.
func lineCommands(i Input, line string) ([]Input, error) {
	i = withShellFunctions(i)
	tree, err := syntax.NewParser(syntax.Variant(syntax.LangBash)).Parse(strings.NewReader(line), "guard line")
	if err != nil {
		if i.runtimeLine && !i.trapRegistration {
			return nil, nil
		}
		return nil, fmt.Errorf("シェルの構文を分解できません: %w", err)
	}
	i.GuardRoot = guardDirectory(i)
	originalCwd := i.Cwd
	cdCall := (*syntax.CallExpr)(nil)
	if newCwd, call, ok := literalCdChain(i, tree); ok && !i.CwdUncertain {
		i.Cwd, cdCall = newCwd, call
	} else {
		i.CwdUncertain = i.CwdUncertain || evalTreeChangesDirectory(i, tree)
	}
	cwdBeforeCd := i.Cwd
	if cdCall != nil {
		cwdBeforeCd = originalCwd
	}
	var commands []Input
	setError := func(e error) {
		if i.scriptBody {
			if err == nil || scriptError(e).kind > scriptError(err).kind || scriptError(e).kind == scriptError(err).kind && errTier(e) > errTier(err) {
				err = e
			}
		} else if err == nil || !unresolvedFailure(e) || unresolvedFailure(err) {
			// 確認の失敗どうしでは、ティアの高いほうを残す（同じなら後のもの）。
			if err != nil && !unresolvedFailure(e) && !unresolvedFailure(err) && errTier(err) > errTier(e) {
				return
			}
			err = e
		}
	}
	redirections := map[*syntax.CallExpr][]*syntax.Redirect{}
	syntax.Walk(tree, func(node syntax.Node) bool {
		if stmt, ok := node.(*syntax.Stmt); ok {
			if call, ok := stmt.Cmd.(*syntax.CallExpr); ok {
				redirections[call] = stmt.Redirs
			}
		}
		return true
	})
	boundaryInput := i
	boundaryInput.RawLine = line
	if e := treeBoundary(boundaryInput, tree); e != nil {
		setError(e)
	}
	syntax.Walk(tree, func(node syntax.Node) bool {
		if redefinesTrapName(i, node, line) {
			setError(fmt.Errorf("登録済みのトラップが呼ぶ名前を作り直す形は承認が必要です"))
		}
		// In bash a TRAP<SIG> name is an ordinary function.
		if fn, ok := node.(*syntax.FuncDecl); ok && i.LineVia != "bash-debug" && isZshTrapFunction(fn.Name.Value) {
			if fn.Name.Value == "TRAPDEBUG" {
				setError(fmt.Errorf("判定のトラップの変更には承認が必要です"))
			} else {
				nested, e := trapActionCommands(i, trapBodyText(fn.Body, line))
				for n := range nested {
					nested[n].callOffset = int(fn.Pos().Offset())
				}
				commands = append(commands, nested...)
				if e != nil {
					setError(e)
				}
			}
			return false
		}
		// A trap text gets no later DEBUG event for its substitutions.
		if i.runtimeLine && !i.trapRegistration && !i.trapBody {
			switch node.(type) {
			case *syntax.CmdSubst, *syntax.ProcSubst, *syntax.FuncDecl:
				return false
			}
		}
		// A line the shell runs may not set the guard's own state, such as
		// the flag that ends its startup. Reading it changes nothing.
		if (i.LineVia == "bash-debug" || i.LineVia == "zsh-debug") && setsGuardState(node, line) {
			setError(fmt.Errorf("判定の内部の変数を書き換える形は承認が必要です"))
		}
		// zsh defines a function, TRAP<SIG> included, through this table.
		if i.LineVia != "bash-debug" && setsFunctionTable(node, line) {
			setError(fmt.Errorf("関数の表への代入で関数やトラップを入れる形は確かめられません"))
		}
		call, ok := node.(*syntax.CallExpr)
		if !ok || len(call.Args) == 0 {
			return true
		}
		next := i
		if call == cdCall {
			next.Cwd = cwdBeforeCd
		}
		next.scriptResult = nil
		callStart, callOffset := len(commands), int(call.Pos().Offset())
		// 入れ子の解析で増えた命令も、この呼び出しの位置の行に割り当てる。
		stamp := func() {
			for k := callStart; k < len(commands); k++ {
				commands[k].callOffset = callOffset
			}
		}
		next.callOffset = callOffset
		next.scriptLine = call.Pos().Line()
		next.scriptKnownArgs = nil
		next.Env = EnvMap(environment(i.Env))
		next.RawLine = line
		values := i.shellExpansionValues()
		cfg := &expand.Config{NoUnset: true}
		for _, assignment := range call.Assigns {
			if startupVariable(assignment.Name.Value) || assignment.Name.Value == "PATH" {
				next.ShellEnvChanged = true
				next.ClaudePrefixChanged = next.ClaudePrefixChanged || assignment.Name.Value == "CLAUDE_CODE_SHELL_PREFIX"
			}
			if assignment.Value == nil {
				continue
			}
			cfg.Env = expand.ListEnviron(environment(values)...)
			value, e := i.runtimeLiteral(cfg, assignment.Value)
			if e != nil {
				next.Unresolved = true
				delete(next.Env, assignment.Name.Value)
				continue
			}
			key := assignment.Name.Value
			values[key] = value
			if next.privateExpansion(assignment.Value, value) {
				next.probePrivate = true
				delete(next.Env, key)
			} else if i.scriptBody {
				delete(next.Env, key)
			} else if !authorizationIdentityKey(key) {
				next.Env[key] = value
			}
		}
		// Shell words expand in the parent environment, before prefix assignments.
		cfg.Env = expand.ListEnviron(environment(i.shellExpansionValues())...)
		var argv []string
		unknownCommand := false
		unknownWords := map[string]bool{}
		for n, word := range call.Args {
			value, e := i.runtimeLiteral(cfg, word)
			if scriptWordUnknown(i, word) {
				e = unresolvedScriptError{"スクリプト内で変わる変数です"}
			}
			if e != nil {
				next.Unresolved = true
				var printed bytes.Buffer
				_ = syntax.NewPrinter().Print(&printed, word)
				value = printed.String()
				unknownWords[value] = true
				if n == 0 {
					unknownCommand = true
				} else {
					next.UnresolvedArg = true
				}
			}
			if e == nil && i.privateExpansion(word, value) {
				next.probePrivate = true
			}
			if e == nil && n > 0 {
				next.scriptKnownArgs = append(next.scriptKnownArgs, value)
			}
			argv = append(argv, value)
		}
		next.Command, next.Args = argv[0], argv[1:]
		next.unknownWords = unknownWords
		if unknownCommand {
			setError(unresolvedScriptError{"実行するコマンド名を安全に確定できません: " + next.Command})
			next.scriptUnknownCommand = true
		}
		next.AuthorizationEnv = EnvMap(environment(i.AuthorizationEnv))
		for key, value := range next.Env {
			next.AuthorizationEnv[key] = value
		}
		unwrapped, e := unwrapCommand(next)
		if i.trapRegistration && !knownTrapCall(unwrapped) {
			setError(fmt.Errorf("トラップのコマンドを安全に確定できません"))
		}
		if i.trapBody && i.shellFunctions[unwrapped.Command] {
			setError(fmt.Errorf("トラップから利用者の関数を呼ぶ形は承認が必要です"))
		}
		if unwrapped.Command == "trap" {
			if next.Command != unwrapped.Command {
				setError(fmt.Errorf("判定の trap ラッパーを経由しない実行には承認が必要です"))
			} else if !unwrapped.Unresolved {
				nested, trapErr := trapRegistrationCommands(unwrapped)
				commands = append(commands, nested...)
				if trapErr != nil {
					setError(trapErr)
				}
			}
		}
		if i.runtimeLine && unknownWords[unwrapped.Command] {
			setError(unresolvedScriptError{"実行するコマンド名を安全に確定できません"})
		}
		if next.probePrivate {
			unwrapped.Env = EnvMap(environment(next.Env))
		}
		unwrapped.scriptKnownArgs = nil
		for _, a := range unwrapped.Args {
			if has(next.scriptKnownArgs, a) {
				unwrapped.scriptKnownArgs = append(unwrapped.scriptKnownArgs, a)
			}
		}
		if !i.runtimeLine && filepath.Base(unwrapped.Command) == "eval" && len(call.Args)-1 == len(unwrapped.Args) && len(unwrapped.Args) > 0 && i.evalDepth < scriptDepthLimit {
			var words []string
			for _, word := range call.Args[1:] {
				value, ok := claudeLiteral(word)
				if !ok {
					words = nil
					break
				}
				words = append(words, value)
			}
			if len(words) > 0 {
				child := unwrapped
				child.evalDepth++
				nested, nestedErr := lineCommands(child, strings.Join(words, " "))
				commands = append(commands, nested...)
				stamp()
				if nestedErr != nil {
					setError(nestedErr)
				}
				return true
			}
		}
		commands = append(commands, unwrapped)
		if e != nil {
			setError(e)
		}
		if e := commandScript(unwrapped, redirections[call], &commands); e != nil {
			setError(e)
		}
		stamp()

		return true
	})
	return commands, err
}

func evalTreeChangesDirectory(i Input, tree *syntax.File) bool {
	if treeChangesDirectory(tree) {
		return true
	}
	return evalNestedChangesDirectory(i, tree)
}

// evalNestedChangesDirectory looks only for directory changes hidden in eval.
func evalNestedChangesDirectory(i Input, tree *syntax.File) bool {
	if i.runtimeLine || i.evalDepth >= scriptDepthLimit {
		return false
	}
	changed := false
	cfg := &expand.Config{NoUnset: true, Env: expand.ListEnviron(environment(i.shellExpansionValues())...)}
	syntax.Walk(tree, func(node syntax.Node) bool {
		if changed {
			return false
		}
		call, ok := node.(*syntax.CallExpr)
		if !ok || len(call.Args) < 2 {
			return true
		}
		command, err := i.runtimeLiteral(cfg, call.Args[0])
		if err != nil {
			return true
		}
		words := make([]string, 0, len(call.Args)-1)
		for _, word := range call.Args[1:] {
			value, literal := claudeLiteral(word)
			if !literal {
				return true
			}
			words = append(words, value)
		}
		unwrapped, err := unwrapCommand(Input{Command: command, Args: words, Env: EnvMap(environment(i.Env))})
		if err != nil || filepath.Base(unwrapped.Command) != "eval" || len(words) != len(unwrapped.Args) {
			return true
		}
		nested, err := syntax.NewParser(syntax.Variant(syntax.LangBash)).Parse(strings.NewReader(strings.Join(words, " ")), "guard eval")
		if err == nil {
			child := i
			child.evalDepth++
			changed = evalTreeChangesDirectory(child, nested)
		}
		return true
	})
	return changed
}

func unwrapCommand(i Input) (Input, error) {
	for {
		cmd, args := filepath.Base(i.Command), i.Args
		take := func(n int) bool {
			if len(args) < n {
				return false
			}
			args = args[n:]
			return true
		}
		switch cmd {
		case "command":
			if len(args) > 0 && (args[0] == "-v" || args[0] == "-V") {
				return i, nil
			}
			if len(args) > 0 && args[0] == "-p" {
				args = args[1:]
			}
			if len(args) > 0 && args[0] == "--" {
				args = args[1:]
			}
		case "builtin", "nohup":
			if len(args) > 0 && args[0] == "--" {
				args = args[1:]
			}
		case "exec":
			for len(args) > 0 && strings.HasPrefix(args[0], "-") {
				option := args[0]
				args = args[1:]
				if option == "--" {
					break
				}
				if option == "-a" {
					if !take(1) {
						return i, prefixError(cmd)
					}
					continue
				}
				if option == "-c" {
					i.Env = map[string]string{}
					i.ShellEnvChanged = true
					i.ClaudePrefixChanged = true
				}
				if option != "-c" && option != "-l" {
					return i, prefixError(cmd)
				}
			}
		case "time":
			if len(args) > 0 && args[0] == "-p" {
				args = args[1:]
			}
			if len(args) > 0 && args[0] == "--" {
				args = args[1:]
			}
		case "nice":
			if len(args) > 0 && (args[0] == "-n" || args[0] == "--adjustment") {
				if !take(2) {
					return i, prefixError(cmd)
				}
			} else if len(args) > 0 && strings.HasPrefix(args[0], "--adjustment=") {
				args = args[1:]
			} else if len(args) > 0 && strings.HasPrefix(args[0], "-") && args[0] != "--" {
				if _, e := strconv.Atoi(args[0][1:]); e != nil {
					return i, prefixError(cmd)
				}
				args = args[1:]
			}
			if len(args) > 0 && args[0] == "--" {
				args = args[1:]
			}
		case "env":
			var e error
			args, e = envArguments(&i, args)
			if e != nil {
				return i, e
			}

		default:
			return i, nil
		}
		if len(args) == 0 {
			return i, nil
		}
		if strings.HasPrefix(args[0], "-") {
			return i, prefixError(cmd)
		}
		i.Command, i.Args = args[0], args[1:]
	}
}
func prefixError(cmd string) error {
	return fmt.Errorf("前置き %s の中のコマンドを確定できません", cmd)
}
func splitPrefix(text string, env map[string]string) ([]string, error) {
	var words []string
	var expandErr error
	err := syntax.NewParser().Words(strings.NewReader(text), func(word *syntax.Word) bool {
		value, e := shellLiteral(&expand.Config{Env: expand.ListEnviron(environment(env)...), NoUnset: true}, word)
		if e != nil {
			expandErr = e
			return false
		}
		words = append(words, value)
		return true
	})
	if err != nil || expandErr != nil || len(words) == 0 {
		return nil, fmt.Errorf("env -S の中のコマンドを分解できません")
	}
	return words, nil
}

// lineVerdict は判定に加えて、行ごとの判定の材料（judgement）を返す Input に付ける。
func lineVerdict(c Config, i Input, line string) (Input, Verdict, error) {
	j := &lineJudgement{line: line, blockOffset: -1}
	i, v, err := lineVerdictJudged(c, i, line, j)
	i.judgement = j
	return i, v, err
}

func lineVerdictJudged(c Config, i Input, line string, j *lineJudgement) (Input, Verdict, error) {
	i.GuardCommands = c.Commands()
	i.scriptScanner = &scriptScanner{config: c}
	// wide-scan は AI が打った最上位の行だけで判定する（DEBUG トラップの行・スクリプトの中身・シムは対象外）。
	i.wideScanLine = !i.runtimeLine
	commands, err := lineCommands(i, line)
	i.RawLine = line
	best := Evaluate(c, Input{Cwd: i.Cwd, LaunchCwd: i.LaunchCwd, Env: i.Env, RawLine: line, runtimeLine: i.runtimeLine})
	if blocksRun(best.Decision) {
		return i, best, nil
	}
	// 行の中でいちばん高いティア。danger-word-line は、deploy/publish を含む各コマンドの宛先から決める。
	var maxTier tierInfo
	if !i.runtimeLine && danger(c, i) {
		dangerTier := tierInfo{}
		for _, command := range commands {
			command.RawLine = ""
			if danger(c, command) {
				tier, dest := destinationTier(command)
				dangerTier.take(tier, dest, "danger-word")
			}
		}
		if dangerTier.tier == 0 {
			// 語が git・gh・ikesu の引数にあるだけで、deploy/publish のコマンドは無い。
			dangerTier = tierInfo{TierL1, "", "danger-word-line"}
		}
		if dangerTier.tier == TierL1 && i.Env["AI_GUARD_DANGER_WORD_ACK"] == "1" {
			best = result("allow", "default", "")
		} else {
			best = askAt("danger-word-line", "deploy/publish を含む入力行は確認対象です", dangerTier.tier, dangerTier.dest)
			best.TierRule = dangerTier.rule
			maxTier = dangerTier
		}
	}
	if maxTier.tier == 0 {
		maxTier.takeVerdict(best)
	}
	var undetermined []string
	var grants []grantKey
	askedIdx := map[int]bool{}
	for idx, command := range commands {
		v := result("allow", "default", "")
		if !(i.runtimeLine && has([]string{"eval", "source", "."}, filepath.Base(command.Command))) {
			v = Evaluate(c, command)
		}
		if v.Decision == "allow" && !i.runtimeLine {
			if uv, ok := unresolvedVerdict(c, command, Evaluate); ok {
				v = uv
			}
		}
		extraAsked := false
		if v.Decision == "ask" && v.Rule == "danger-word" && !i.runtimeLine {
			// 行の語で danger-word になったコマンドも、語を外した判定で、未確定のコマンド名・未確定の削除を見る。
			// 出た ask と danger-word のティアの高いほうを採る（規則名はそのまま）。
			var extra Verdict
			if uv, ok := unresolvedVerdict(c, command, Evaluate); ok && uv.Decision == "ask" {
				extra = uv
			} else if command.UnresolvedArg && has([]string{"rm", "rmdir", "rimraf", "trash"}, filepath.Base(command.Command)) {
				extra = askAt("rm-paths", "削除操作は確認が必要です", TierL3, "")
			}
			if extra.Decision == "ask" {
				extraAsked = true
				if extra.effectiveTier() > v.effectiveTier() {
					v.Tier, v.Dest, v.TierRule = extra.effectiveTier(), extra.Dest, extra.tierRuleName()
				}
			}
		}
		if command.scriptResult != nil {
			r := command.scriptResult
			if r.kind == scriptSafe {
				continue
			}
			if r.kind == scriptUnresolved {
				undetermined = append(undetermined, r.verdict.Reason)
				continue
			}
			v = r.verdict.withTier(tierInfo{r.tier, r.dest, r.tierRule})
			command.TriggerCommand = r.trigger
		}
		if v.Decision == "allow" && command.UnresolvedArg && has([]string{"rm", "rmdir", "rimraf", "trash"}, filepath.Base(command.Command)) {
			// 削除の対象が未確定な間は聞く（サンドボックスを入れるまでの例外）。
			v = askAt("rm-paths", "削除操作は確認が必要です", TierL3, "")
		}
		j.add(command, v)
		maxTier.takeVerdict(v)
		if v.Decision == "ask" {
			if v.Rule != "danger-word" || extraAsked || command.scriptResult != nil {
				askedIdx[idx] = true
			}
			own := command
			own.RawLine = ""
			grants = append(grants, grantKey{Temp: temporaryKey(c, own), Day: "day:" + physical(command.Cwd)})
		}
		if blocksRun(v.Decision) && !blocksRun(best.Decision) || v.Decision == "ask" && best.Decision == "allow" {
			i, best = command, v
		}
		if blocksRun(best.Decision) {
			j.blockOffset, j.blockSet = command.callOffset, true
			return i, best, nil
		}
	}
	if err != nil && unresolvedFailure(err) {
		undetermined = append(undetermined, err.Error())
		err = nil
	}
	if err != nil {
		if i.AuthorizationEnv == nil && len(commands) > 0 {
			i.AuthorizationEnv = commands[0].AuthorizationEnv
		}
		i.TriggerCommand = "入力行全体: " + line
		// エラーのティアは、ここまでの最大より高い時だけ勝つ。
		if et := errTier(err); et > maxTier.tier {
			maxTier = tierInfo{et, "", "shell-line"}
		}
		verdict := result("ask", "shell-line", err.Error()).withTier(maxTier)
		verdict.GrantKeys = grants
		return i, verdict, err
	}
	if best.Rule == "danger-word-line" {
		i.TriggerCommand = "入力行全体: " + line
		var dangerous []Input
		var reasonHolders []Input
		for idx, command := range commands {
			command.RawLine = ""
			isDanger := danger(c, command)
			if isDanger {
				if len(dangerous) == 0 {
					j.add(command, best)
					i.TriggerCommand = command.Line()
				}
				dangerous = append(dangerous, command)
			}
			if isDanger || hasDangerWord(c, command) || askedIdx[idx] {
				reasonHolders = append(reasonHolders, command)
			}
		}
		i = withDangerRequestReason(i, reasonHolders)
	}
	if best.Decision == "allow" && best.Rule == "default" && len(undetermined) > 0 {
		best.Reason = undeterminedPrefix + strings.Join(undetermined, " / ")
	}
	best = best.withTier(maxTier)
	best.GrantKeys = grants
	return i, best, nil
}

// withDangerRequestReason hands the line's approval the request reason
// written on its deploy/publish commands (AI_GUARD_REQUEST_REASON='…' npx
// wrangler deploy). Only the reason keys move: other inline assignments, such
// as the temporary approval file, keep the line's own values. The reason is
// used only when every dangerous command carries one.
func withDangerRequestReason(i Input, dangerous []Input) Input {
	if len(dangerous) == 0 {
		return i
	}
	reasonKey := requestReasonEnvName(i)
	reasonFor := func(cmd Input) string {
		if value, ok := cmd.Env[reasonKey]; ok {
			return value
		}
		return cmd.Env["IKESU_GUARD_PARENT_REASON"]
	}
	for _, command := range dangerous {
		if !ValidReason(reasonFor(command)) {
			return clearDangerRequestReason(i, reasonKey)
		}
	}
	first := dangerous[0]
	keys := []string{reasonKey, "IKESU_GUARD_PARENT_REASON"}
	i.Env = EnvMap(environment(i.Env))
	if i.AuthorizationEnv != nil {
		i.AuthorizationEnv = EnvMap(environment(i.AuthorizationEnv))
	} else {
		i.AuthorizationEnv = map[string]string{}
	}
	for _, key := range keys {
		if value, ok := first.Env[key]; ok {
			i.Env[key] = value
			i.AuthorizationEnv[key] = value
		}
	}
	return i
}

func clearDangerRequestReason(i Input, reasonKey string) Input {
	if i.Env != nil {
		i.Env = EnvMap(environment(i.Env))
		delete(i.Env, reasonKey)
		delete(i.Env, "IKESU_GUARD_PARENT_REASON")
	}
	if i.AuthorizationEnv != nil {
		i.AuthorizationEnv = EnvMap(environment(i.AuthorizationEnv))
		delete(i.AuthorizationEnv, reasonKey)
		delete(i.AuthorizationEnv, "IKESU_GUARD_PARENT_REASON")
	}
	return i
}

// 未確定を理由には聞かない。通したことは guard log の reason の印で区別する。
const undeterminedPrefix = "未確定を通した: "

func unresolvedFailure(e error) bool {
	var unresolved unresolvedScriptError
	return errors.As(e, &unresolved)
}

const unresolvedPlaceholder = "UNRESOLVED_VALUE"

// 未確定の語が混じる命令でも、外向きの規則・git の決まりは効かせる。
// (a) 未確定の語を「確定しない印の値」に置き換えた argv で判定する。
// (b) 先頭語が未確定なら、後ろのリテラルの語のうち既知のコマンド名から始まる部分列も判定する。
func unresolvedVerdict(c Config, command Input, judge func(Config, Input) Verdict) (Verdict, bool) {
	if !command.Unresolved {
		return Verdict{}, false
	}
	argv := append([]string{command.Command}, command.Args...)
	headUnknown := command.unknownWords[command.Command]
	for n, word := range argv {
		if command.unknownWords[word] {
			argv[n] = unresolvedPlaceholder
		}
	}
	try := func(words []string) (Verdict, bool) {
		candidate := command
		candidate.Unresolved, candidate.UnresolvedArg, candidate.unknownWords = false, false, nil
		candidate.RawLine = ""
		candidate.Command, candidate.Args = words[0], words[1:]
		v := judge(c, candidate)
		return v, blocksRun(v.Decision) || v.Decision == "ask"
	}
	var found Verdict
	have := false
	take := func(v Verdict, ok bool) {
		if ok && (!have || blocksRun(v.Decision) && !blocksRun(found.Decision) || v.Decision == "ask" && found.Decision == "ask" && v.effectiveTier() > found.effectiveTier()) {
			found, have = v, true
		}
	}
	if !headUnknown {
		take(try(argv))
	} else {
		for n := 1; n < len(argv); n++ {
			if argv[n] != unresolvedPlaceholder && has(c.Commands(), filepath.Base(argv[n])) {
				take(try(argv[n:]))
			}
		}
	}
	return found, have
}

// setsGuardState reports a command that assigns, declares, reads into or
// unsets a variable of the guard (_ikesu_guard_*), or whose target name is
// only known when it runs. It follows runtimeReasonSyntax: assignments,
// declare/export/typeset/local/readonly, let, and printf -v in either form.
func setsGuardState(node syntax.Node, line string) bool {
	return writesName(node, line, func(name string) bool { return strings.Contains(name, "_ikesu_guard_") })
}

// setsFunctionTable reports a zsh write to the functions table, which defines
// a function, TRAP<SIG> included.
func setsFunctionTable(node syntax.Node, line string) bool {
	return writesName(node, line, func(name string) bool {
		return name == "functions" || strings.HasPrefix(name, "functions[") || strings.HasPrefix(name, "functions+")
	})
}

func writesName(node syntax.Node, line string, match func(string) bool) bool {
	text := func(n syntax.Node) string { return line[n.Pos().Offset():n.End().Offset()] }
	dynamic := func(s string) bool { return strings.ContainsAny(s, "$`") }
	switch n := node.(type) {
	case *syntax.Assign:
		if n.Name != nil {
			name := n.Name.Value
			if n.Index != nil {
				name += "["
			}
			return match(name)
		}
	case *syntax.LetClause:
		return match(text(n)) || strings.Contains(text(n), "_ikesu_guard_")
	case *syntax.DeclClause:
		var words []string
		for _, arg := range n.Args {
			if arg.Name != nil {
				name := arg.Name.Value
				if arg.Index != nil {
					name += "["
				}
				if match(name) {
					return true
				}
				continue
			}
			if arg.Value != nil {
				words = append(words, text(arg.Value))
			}
		}
		if displayDeclaration(append([]string{n.Variant.Value}, words...)) || functionDeclaration(words) {
			return false
		}
		for _, word := range words {
			word = strings.Trim(word, "'\"")
			if strings.HasPrefix(word, "-") {
				continue
			}
			if match(word) || match(strings.SplitN(word, "=", 2)[0]) || dynamic(word) {
				return true
			}
		}
	case *syntax.CallExpr:
		if len(n.Args) == 0 {
			return false
		}
		words := make([]string, len(n.Args))
		for k, word := range n.Args {
			words[k] = strings.Trim(text(word), "'\"")
		}
		for len(words) > 0 && has([]string{"builtin", "command"}, words[0]) {
			words = words[1:]
		}
		if len(words) == 0 {
			return false
		}
		var names []string
		switch words[0] {
		case "declare", "typeset", "local", "export", "readonly", "unset", "read", "mapfile", "readarray", "let", "getopts", "integer", "float", "unsetenv", "setenv":
			if displayDeclaration(words) || has([]string{"declare", "typeset"}, words[0]) && functionDeclaration(words[1:]) {
				return false
			}
			for _, word := range words[1:] {
				if !strings.HasPrefix(word, "-") {
					names = append(names, word)
				}
			}
		case "printf", "print":
			for k := 1; k < len(words); k++ {
				switch {
				case words[k] == "-v" && k+1 < len(words):
					names = append(names, words[k+1])
				case strings.HasPrefix(words[k], "-v"):
					names = append(names, strings.TrimPrefix(words[k], "-v"))
				}
			}
		default:
			return false
		}
		for _, name := range names {
			if match(name) || match(strings.SplitN(name, "=", 2)[0]) || dynamic(name) && words[0] != "unset" {
				return true
			}
		}
	}
	return false
}

// functionDeclaration reports declare -f or -F: they print or mark functions
// and set no variable.
func functionDeclaration(words []string) bool {
	for _, word := range words {
		if strings.HasPrefix(word, "-") && word != "--" && strings.ContainsAny(word, "fF") {
			return true
		}
	}
	return false
}
