// Package guard implements SPEC G12 and the authorized ai_guard policy.
package guard

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unicode"

	"github.com/kazuph/ikesu/internal/api"
)

type Config struct {
	Enabled           *bool    `toml:"enabled"`
	Mode              string   `toml:"mode"`
	Targets           []string `toml:"targets"`
	DangerWords       []string `toml:"danger_words"`
	ProtectedPatterns []string `toml:"protected_patterns"`
	WranglerAllow     []string `toml:"wrangler_allow"`
	// AWSSpaceProfiles は使わない（2026-12-16 から、aws のプロファイルは設定に書かず確認のたびに選ぶ）。
	// サーバーとペインの間で受け渡す方針の JSON の形を、バージョンの違うもの同士で保つために残している。
	AWSSpaceProfiles  []string `toml:"aws_space_profiles"`
	AskTimeoutSeconds *int     `toml:"ask_timeout_seconds"`
}

func (c Config) Active() bool { return c.Enabled == nil || *c.Enabled }
func (c Config) EffectiveMode() string {
	if c.Mode == "" {
		return "enforce"
	}
	return c.Mode
}
func (c Config) Timeout() time.Duration {
	if c.AskTimeoutSeconds == nil {
		return 300 * time.Second
	}
	return time.Duration(*c.AskTimeoutSeconds) * time.Second
}
func defaults(v, d []string) []string {
	if v == nil {
		return d
	}
	return v
}
func (c Config) Commands() []string {
	if c.Targets != nil {
		return c.Targets
	}
	commands := strings.Fields("rm rmdir rimraf trash mv dd mkfs fdisk diskutil format parted gparted git gh curl wget http https npm npx pnpm pnpx yarn bun bunx deno cargo env arch vercel sqlite3 psql mysql netlify railway render amplify cdk serverless sls ikesu herdr touch tee cp ln")
	for _, rule := range targetRules {
		commands = append(commands, rule.names...)
	}
	return commands
}

type Input struct {
	targetAssignmentsKnown bool     // whether the shell call supplied assignment provenance
	workspaceAssignments   []string // TF_WORKSPACE values attached to that call only
	proxyEnvUncertain      bool
	spaceMultiCommand      bool
	SpaceIdentity          *api.GuardIdentityResult  `json:"-"`
	VerifiedOutside        *Marker                   `json:"-"`
	ApprovedInvocation     func(string, string) bool `json:"-"`
	// RevokeApproval は、承認のあとで中身が変わった判断待ち（id）の承認をサーバーで無効にする。
	RevokeApproval    func(string) bool       `json:"-"`
	ShellParentDirenv func() (string, string) `json:"-"`
	runtimeLine       bool
	trapRegistration  bool
	trapBody          bool
	// ClaudeRoot returns the settings folder of the Claude Code process that is
	// running this guard ("" when there is none). A line can change its own
	// CLAUDE_CONFIG_DIR and HOME, so they do not say which settings are Claude's.
	ClaudeRoot           func() string `json:"-"`
	shellFunctions       map[string]bool
	trapNames            map[string]bool
	evalDepth            int
	shellVariables       map[string]string
	lineAssigned         map[string]lineAssignment // plain top-level assignments earlier in the line
	lineClobbered        map[string]bool           // other names the line sets in the shell
	awsEnvUncertain      bool                      // the line or a prefix may change the profile, keys or config location aws uses
	shellPID             string
	shellArrays          map[string]map[int]string
	probePrivate         bool
	probes               *probeMemo // 1回の判定の中で、同じ問い合わせの答えを覚える（nil なら覚えない）
	probePath            string     // 判定の gh・git を探す PATH（ペインを開いたときの値。空ならコマンドの PATH）
	stateRoot            string     // guard の状態のフォルダ。所有の確認の結果を覚えるのに使う（空なら覚えない）
	gitOptions           []string
	gitStripped          []string
	gitDirUnknown        bool
	gitAlias             bool
	gitPushConfig        bool // -c で push 先を変える設定（url.*・remote.*・branch.*）が付いている
	OpaquePrefix         bool `json:"-"`
	scriptVariables      map[string]bool
	claudeBashEnv        string
	claudeHarness        bool
	scriptScanner        *scriptScanner
	scriptResult         *scriptResult
	scriptBody           bool
	wideScanLine         bool
	scriptLabel          string
	scriptLine           uint
	scriptKnownArgs      []string
	scriptUnknownCommand bool
	callEnd              int    // End of a direct command in RawLine.
	dangerLine           string // RawLine with confirmed local AWS calls blanked for danger words.
	callOffset           int    // lineCommands が解析した文字列の中での、この命令の位置（表示用の行の割り当て専用）
	judgement            *lineJudgement
	variableScope        *variableScope    // 承認画面に変数の中身を出すための写し（表示専用。判定には使わない）
	TriggerCommand       string            `json:"-"` // Display only; never used by policy or approval keys.
	CwdUncertain         bool              `json:"-"`
	AuthorizationEnv     map[string]string `json:"-"`
	GuardCommands        []string          `json:"-"`
	GuardRoot            string            `json:"-"`
	ClaudePrefixChanged  bool              `json:"-"`
	ShellEnvChanged      bool              `json:"-"`
	LineVia              string            `json:"-"` // guard line の --via（claude-prefix は "claude-prefix"）。行の承認を送る呼び出しの見分けに使う
	Unresolved           bool              `json:"-"`
	UnresolvedArg        bool              `json:"-"`
	unknownWords         map[string]bool
	RawLine              string            `json:"-"`
	Command              string            `json:"command"`
	Args                 []string          `json:"args"`
	Cwd                  string            `json:"cwd"`
	LaunchCwd            string            `json:"launch_cwd"`
	Env                  map[string]string `json:"-"`
}
type Verdict struct {
	Decision   string `json:"verdict"`
	Rule       string `json:"rule"`
	Reason     string `json:"reason"`
	TempKey    string `json:"approval_key"`
	DayKey     string `json:"-"`
	Suppressed string `json:"suppressed_by"`
	// ティア（1〜3。ask 以外は 0）・宛先・ティアを決めた規則名・通した理由。判定の JSON には出さず、記録にだけ書く。
	Tier        int    `json:"-"`
	Dest        string `json:"-"`
	TierRule    string `json:"-"`
	AllowedBy   string `json:"-"`
	ownTier     int    // 行の最大のティアに合わせる前の、この判定だけのティア（合わせていなければ 0）
	GrantClass  string `json:"-"`
	spaceAsks   []spaceAsk
	spaceGrants []api.GuardSpaceGrant
	spaceImpact string
	// 行の中の ask のコマンドごとの許可の鍵。一時許可・1日許可は、全部に有効な許可があるときだけ当てる。
	GrantKeys []grantKey `json:"-"`
}

type grantKey struct{ Temp, Day string }

func (v Verdict) MarshalJSON() ([]byte, error) {
	var key, suppressed *string
	if v.Decision == "ask" || v.Suppressed != "" {
		if v.TempKey != "" {
			key = &v.TempKey
		}
	}
	if v.Suppressed != "" {
		suppressed = &v.Suppressed
	}
	return json.Marshal(struct {
		ApprovalKey *string `json:"approval_key"`
		Reason      string  `json:"reason"`
		Rule        string  `json:"rule"`
		Suppressed  *string `json:"suppressed_by"`
		Verdict     string  `json:"verdict"`
	}{key, v.Reason, v.Rule, suppressed, v.Decision})
}

func (i Input) Line() string {
	if i.RawLine != "" {
		return i.RawLine
	}
	return strings.Join(append([]string{i.Command}, i.Args...), " ")
}
func has(a []string, s string) bool {
	for _, v := range a {
		if v == s {
			return true
		}
	}
	return false
}

// wranglerInfoFlags only print help or the version. wrangler treats them as
// plain booleans, so they are local only when nothing follows them
// (`wrangler --version deploy` still deploys).
var wranglerInfoFlags = map[string]bool{"--version": true, "-v": true, "--help": true, "-h": true}

// wranglerTypesValueFlags and wranglerTypesBoolFlags are the `wrangler types`
// options checked against wrangler 4.162.0. Anything else (--install-skills,
// --profile, --cwd, --env-file, unknown flags) goes back to the normal check.
var wranglerTypesValueFlags = map[string]bool{"-c": true, "--config": true, "-e": true, "--env": true, "--env-interface": true}
var wranglerTypesBoolFlags = map[string]bool{"--check": true, "--include-runtime": true, "--include-env": true, "--strict-vars": true, "--include-main-module": true, "--help": true, "-h": true}

// wranglerLocalOnly reports whether a wrangler command line only prints help
// or the version, or generates/checks the Worker types with known options.
func wranglerLocalOnly(a []string) bool {
	if len(a) == 1 && wranglerInfoFlags[a[0]] {
		return true
	}
	if arg(a, 0) != "types" {
		return false
	}
	outputs := 0
	for n := 1; n < len(a); n++ {
		t := a[n]
		if !strings.HasPrefix(t, "-") {
			// The one optional positional is the declaration file to write.
			outputs++
			if outputs > 1 || !strings.HasSuffix(t, ".d.ts") {
				return false
			}
			continue
		}
		name, value, hasValue := strings.Cut(t, "=")
		switch {
		case wranglerTypesValueFlags[name]:
			if !hasValue {
				n++
				value = arg(a, n)
			}
			// A missing value, or another flag in its place, goes back to the check.
			if value == "" || strings.HasPrefix(value, "-") {
				return false
			}
		case wranglerTypesBoolFlags[name]:
			if hasValue && value != "true" && value != "false" {
				return false
			}
		case strings.HasPrefix(name, "--no-") && wranglerTypesBoolFlags["--"+strings.TrimPrefix(name, "--no-")]:
			if hasValue {
				return false
			}
		default:
			return false
		}
	}
	return true
}

func arg(a []string, n int) string {
	if n < len(a) {
		return a[n]
	}
	return ""
}
func result(d, r, s string) Verdict { return Verdict{Decision: d, Rule: r, Reason: s} }
func Evaluate(c Config, i Input) Verdict {
	i = normalizeGit(i)
	i.GuardCommands = c.Commands()
	return evaluateVerdict(c, i, classify(c, i))
}
func evaluateVerdict(c Config, i Input, v Verdict) Verdict {
	v.DayKey = "day:" + physical(i.Cwd)
	// 許可の鍵は確認（ask）と止める判定にだけ使う。通す判定で作ると、そのたびに git を起こしていた。
	if v.Decision != "allow" {
		v.TempKey = temporaryKey(c, i)
	}
	return v
}

// classify は規則の判定。AI_GUARD_DANGER_WORD_ACK は判定を変えず、結果が ask で
// L1 のときだけ allow に変える。
func classify(c Config, i Input) Verdict {
	v := classifyRules(c, i)
	if v.Decision == "ask" && v.effectiveTier() == TierL1 && i.Env["AI_GUARD_DANGER_WORD_ACK"] == "1" {
		return result("allow", "default", "")
	}
	return v
}
func classifyRules(c Config, i Input) Verdict {
	i = normalizeGit(i)
	cmd, a := filepath.Base(i.Command), i.Args
	for _, p := range defaults(c.ProtectedPatterns, []string{".allow-main", ".allow_main", "allow-main", "allow_main"}) {
		if p != "" && (strings.Contains(i.Line(), p) || strings.Contains(strings.Join(i.gitStripped, " "), p)) {
			return result("block", "protected", "AIプロセスによる .allow-main 関連操作は完全に禁止されています")
		}
	}
	if cmd == "git" && i.gitAlias {
		return askAt("git-alias", "git の別名（-c alias.*）を付けた実行は、中身を確定できないため承認が必要です。", TierL3, DestUnknown)
	}
	if has([]string{"ikesu", "herdr"}, cmd) && wildcard(a) {
		return result("block", "wildcard", "宛先 '*' は --room を付けても room 内に限定されず、全agentへ一斉配信されます。これは承認では解除できません。")
	}
	if rest, ok := sandboxArgs(cmd, a); ok {
		inner, widen := sandboxInner(rest)
		if len(inner) > 0 {
			in := i
			in.Command, in.Args = inner[0], inner[1:]
			v := classifyRules(c, in)
			if widen == "" || blocksRun(v.Decision) {
				v.GrantClass = ""
				return v
			}
		}
		if widen != "" {
			return askAt("sandbox-widen", "箱を広げる "+widen+" を付けた ikesu guard sandbox は、箱の中のコマンドを外への通信（--port N はどのホストの N 番へも）や作業ツリーの外への書き込みに使えるため承認が必要です。", TierL3, DestUnknown)
		}
	}
	// zsh の set -k は INTERACTIVE_COMMENTS なので、zsh の行では止めない。
	if (cmd == "set" && setsKeyword(a) || cmd == "shopt" && shoptSetsKeyword(a)) && i.LineVia != "zsh-debug" {
		return result("block", "shell-keyword", "set -k（keyword）を有効にすると、guard の判定の関数の中の変数が作られず、判定が自分自身を呼び続けてプロセスがあふれます。承認では解除できません。NAME=値 はコマンドの前に書いてください。")
	}
	if reason, tier := boundaryTier(i); reason != "" {
		v := askAt("guard-boundary", reason, tier, "")
		if strings.HasPrefix(reason, "実行を委譲する ") || strings.HasPrefix(reason, "direnv で ") || strings.HasPrefix(reason, "find が実行する") {
			return v.withGrantClass("delegate")
		}
		return v
	}
	if cmd == "git" {
		switch arg(a, 0) {
		case "commit":
			if has(a[1:], "--amend") {
				return result("block", "git-commit-amend", "git commit --amend による履歴上書きは禁止です。修正は追いコミットで積んでください。")
			}
		case "reset":
			return result("block", "git-reset", "git reset による巻き戻しは禁止です。履歴は書き換えず、修正コミットで前に進めてください。")
		case "wt":
			if arg(a, 1) == "list" {
				return result("block", "git-wt-list", "git wt をそのまま実行すれば、worktreeリストが出てきます。")
			}
		case "push":
			return gitPush(i)
		}
	}
	if cmd == "gh" {
		return github(i)
	}
	if v, ok := wideScan(i); ok {
		return v
	}
	if v, ok := targetRequired(i); ok {
		return v
	}
	allow := result("allow", "default", "")
	if cmd == "sqlite3" {
		return allow
	}
	if name, args := cloudCommand(cmd, a); name == "wrangler" {
		w := wranglerTarget(args)
		if w.local && (w.d1 || w.command == "dev") {
			return allow
		}
		if w.d1 {
			if w.help || len(w.sql) == 1 && readonlySQL(w.sql[0]) && !fileSQL(args) {
				return allow
			}
			return destinationAsk(i, "d1-sql-write", "D1 への書き込み SQL は確認が必要です")
		}
	}

	// deploy/publish の語があっても、下の規則（削除・外向き・SQL など）は必ず評価する。
	rest := commandRules(c, i, cmd, a)
	if blocksRun(rest.Decision) || rest.Rule == awsEmulatorRule {
		return rest
	}
	if danger(c, i) {
		own := i
		own.RawLine = ""
		if !danger(c, own) {
			// 行の中の別のコマンドに語があるだけ。下の規則が ask ならそれを返し、allow のときだけ L1。
			if rest.Decision == "ask" {
				return rest
			}
			return askAt("danger-word", "deploy/publish 系の操作は確認が必要です", TierL1, "")
		}
		// 語があるときは、宛先から決めたティアと下の規則のティアの高いほうを採る（規則名は danger-word）。
		v := destinationAsk(i, "danger-word", "deploy/publish 系の操作は確認が必要です")
		if rest.Decision == "ask" && rest.effectiveTier() > v.Tier {
			v.Tier, v.Dest, v.TierRule = rest.effectiveTier(), rest.Dest, rest.tierRuleName()
		}
		return v
	}
	return rest
}

// commandRules は、コマンド自身の引数だけで決まる削除・外向き・SQL などの規則。
func commandRules(c Config, i Input, cmd string, a []string) Verdict {
	allow := result("allow", "default", "")
	const dangerousReason = "実行前に承認が必要です。"
	askL1 := askAt("dangerous", dangerousReason, TierL1, "")
	askL3 := askAt("dangerous", dangerousReason, TierL3, "")
	switch cmd {
	case "rm", "rmdir", "rimraf", "trash":
		probes := map[string]string{}
		for _, t := range a {
			if strings.HasPrefix(t, "-") {
				continue
			}
			targets, ok := expandRemovalArg(i, t)
			if !ok {
				return askAt("rm-paths", "削除操作は確認が必要です", TierL3, "")
			}
			for _, target := range targets {
				if !safeRemovalWithProbes(i, target, probes) {
					v := askAt("rm-paths", "削除操作は確認が必要です", TierL3, "")
					if cmd == "rm" {
						if _, ok := destructiveSpaceArgs(i, "rm"); ok {
							v = v.withGrantClass("rm")
						}
					}
					return v
				}
			}
		}
		return allow
	case "mv":
		if !safeMove(i, a) {
			v := askAt("mv-paths", "移動は確認が必要です", TierL3, "")
			if _, ok := destructiveSpaceArgs(i, "mv"); ok {
				v = v.withGrantClass("mv")
			}
			return v
		}
	case "dd", "mkfs", "fdisk", "diskutil", "format", "parted", "gparted":
		return askL3
	case "git":
		if arg(a, 0) == "stash" && has([]string{"drop", "clear"}, arg(a, 1)) {
			return askL3
		}
		if arg(a, 0) == "clean" || has([]string{"cherry-pick", "merge"}, arg(a, 0)) && arg(a, 1) == "--abort" {
			return askL1
		}
	case "curl", "wget", "http", "https":
		if method := httpMethod(a, cmd); writeMethod(method) && !localHTTPDestinations(i) {
			tier := TierL2
			if strings.EqualFold(method, "DELETE") {
				tier = TierL3
			}
			return askAt("http-write", "HTTPの書き込みには承認が必要です。", tier, DestHTTP)
		}
	case "aws":
		return awsAsk(i)
	case "wrangler":
		// types (and its --check) reads the config and asks a workerd it starts
		// on localhost; on 2026-11-26 it succeeded under sandbox-exec with every
		// non-loopback address blocked. Like `bun run build`, it may run the
		// project's own build.command, and wrangler itself may look up a newer
		// npm release or send telemetry. guard judges what the command line asks
		// for, not what project code or a CLI does on its own; those are left to
		// the OS fence, the same as for every other build tool.
		if wranglerLocalOnly(a) {
			return allow
		}
		if has(defaults(c.WranglerAllow, []string{"r2 put"}), arg(a, 0)+" "+arg(a, 1)) {
			return allow
		}
		return destinationAsk(i, "wrangler", "wrangler の許可ペア外には承認が必要です。")
	case "psql", "mysql":
		if !readonlySQL(sqlArgument(a)) {
			return askAt("sql-write", "SQLの書き込みには承認が必要です。", TierL3, DestUnknown)
		}
	}
	return allow
}
func physical(p string) string {
	if v, e := filepath.EvalSymlinks(p); e == nil {
		return v
	}
	return filepath.Clean(p)
}

const maxRemovalGlobMatches = 2000

// expandRemovalArg expands glob characters the way the shell would, but more
// widely (a leading * also matches dotfiles), so every match gets judged. Brace
// and tilde expansion are not reproduced, so such arguments are refused.
func expandRemovalArg(i Input, t string) ([]string, bool) {
	if strings.HasPrefix(t, "~") || strings.HasPrefix(t, "=") || strings.Contains(t, "{") {
		return nil, false
	}
	if !strings.ContainsAny(t, "*?[") {
		return []string{t}, true
	}
	if strings.Contains(t, "..") {
		return nil, false
	}
	pattern := t
	if !filepath.IsAbs(pattern) {
		base := strings.NewReplacer("\\", "\\\\", "*", "\\*", "?", "\\?", "[", "\\[").Replace(filepath.Clean(i.Cwd))
		pattern = base + "/" + pattern
	}
	matches, err := filepath.Glob(pattern)
	if err != nil {
		return nil, false
	}
	if len(matches) == 0 {
		return []string{t}, true
	}
	if len(matches) > maxRemovalGlobMatches {
		return nil, false
	}
	return matches, true
}

// registeredWorktrees lists the worktrees git knows about from the launch
// directory, asking git only once per judgment.
func registeredWorktrees(i Input, probes map[string]string) []string {
	if i.LaunchCwd == "" {
		return nil
	}
	key := "worktree-list\x00" + i.LaunchCwd
	list, ok := probes[key]
	if !ok {
		public := removalProbeInput(i)
		public.probePrivate = false
		list = probe(public, "git", "-C", i.LaunchCwd, "worktree", "list", "--porcelain", "-z")
		probes[key] = list
	}
	var paths []string
	for _, record := range strings.Split(list, "\x00") {
		if strings.HasPrefix(record, "worktree ") {
			paths = append(paths, physical(strings.TrimPrefix(record, "worktree ")))
		}
	}
	return paths
}

func containsRegisteredWorktree(i Input, p string, probes map[string]string) bool {
	st, err := os.Stat(p)
	if err != nil || !st.IsDir() {
		return false
	}
	pp := guardPhysical(p)
	for _, w := range registeredWorktrees(i, probes) {
		if w == pp || strings.HasPrefix(w, pp+"/") {
			return true
		}
	}
	return false
}

func isClaudeBlackholeChild(home, p string) bool {
	home = strings.TrimRight(home, "/")
	if home == "" {
		return false
	}
	bh := filepath.Join(home, ".claude", "blackhole")
	bhPhys := guardPhysical(bh)
	pClean := filepath.Clean(p)
	pPhys := guardPhysical(pClean)
	return strings.HasPrefix(pClean, bh+"/") && strings.HasPrefix(pPhys, bhPhys+"/")
}

func safeRemoval(i Input, t string) bool {
	return safeRemovalWithProbes(i, t, map[string]string{})
}
func safeRemovalWithProbes(i Input, t string, probes map[string]string) bool {
	if strings.Contains(t, "..") {
		return false
	}
	p := t
	if !filepath.IsAbs(p) {
		p = filepath.Join(i.Cwd, p)
	}
	if i.LaunchCwd != "" && physical(p) == physical(i.LaunchCwd) {
		return false
	}
	if physical(p) == physical(i.Env["HOME"]) {
		return false
	}
	if containsRegisteredWorktree(i, p, probes) {
		return false
	}
	for _, r := range []string{"/tmp", "/private/tmp", "/var/folders", "/private/var/folders", i.Env["TMPDIR"]} {
		r = strings.TrimRight(r, "/")
		if r != "" && (p == r || strings.HasPrefix(p, r+"/")) {
			return safeTemporaryRemoval(i, p, probes)
		}
	}
	if strings.Contains(p, "/.artifacts/") || strings.HasSuffix(p, "/.artifacts") {
		return safeTemporaryRemoval(i, p, probes)
	}
	if isClaudeBlackholeChild(i.Env["HOME"], p) {
		return safeTemporaryRemoval(i, filepath.Clean(p), probes)
	}
	d := guardPhysical(p)
	for {
		if st, e := os.Stat(d); e == nil && st.IsDir() {
			break
		}
		parent := filepath.Dir(d)
		if parent == d {
			break
		}
		d = parent
	}
	probeInput := removalProbeInput(i)
	if i.probePrivate {
		// Git sees only the caller's cwd and worktree paths from its own list.
		probeInput.probePrivate = false
		if d != guardPhysical(i.Cwd) {
			var ok bool
			d, ok = privateRemovalWorktree(probeInput, d, probes)
			if !ok {
				return false
			}
		}
	}
	gitPath := func(dir, option string) string {
		key := dir + "\x00" + option
		if value, ok := probes[key]; ok {
			return value
		}
		// One git call answers both questions for a directory.
		both := probe(probeInput, "git", "-C", dir, "rev-parse", "--show-toplevel", "--path-format=absolute", "--git-common-dir")
		if lines := strings.Split(both, "\n"); len(lines) == 2 {
			probes[dir+"\x00--show-toplevel"] = strings.TrimSpace(lines[0])
			probes[dir+"\x00--git-common-dir"] = strings.TrimSpace(lines[1])
			return probes[key]
		}
		args := []string{"-C", dir, "rev-parse"}
		if option == "--git-common-dir" {
			args = append(args, "--path-format=absolute")
		}
		value := probe(probeInput, "git", append(args, option)...)
		probes[key] = value
		return value
	}
	top := gitPath(d, "--show-toplevel")
	if top != "" && (guardPhysical(p) == physical(top) || filepath.Clean(p) == filepath.Join(filepath.Clean(top), ".git") || guardPhysical(p) == filepath.Join(physical(top), ".git")) {
		return false
	}
	l := physical(i.LaunchCwd)
	p = physical(p)
	if i.LaunchCwd == "" || l == physical(i.Env["HOME"]) || top == "" {
		return false
	}
	launchCommon := gitPath(l, "--git-common-dir")
	targetCommon := gitPath(d, "--git-common-dir")
	return launchCommon != "" && targetCommon != "" && physical(launchCommon) == physical(targetCommon) && strings.HasPrefix(guardPhysical(p), physical(top)+"/")
}

func removalGitRoot(path string) bool {
	if filepath.Base(filepath.Clean(path)) == ".git" {
		return true
	}
	st, err := os.Stat(path)
	if err != nil {
		return !os.IsNotExist(err)
	}
	if !st.IsDir() {
		return false
	}
	_, err = os.Lstat(filepath.Join(path, ".git"))
	return err == nil || !os.IsNotExist(err)
}

func safeTemporaryRemoval(i Input, path string, probes map[string]string) bool {
	if removalGitRoot(path) {
		return false
	}
	dir := guardPhysical(path)
	for {
		if st, err := os.Stat(dir); err == nil && st.IsDir() {
			break
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return false
		}
		dir = parent
	}
	return safeTemporaryParent(i, dir, probes)
}

func safeTemporaryParent(i Input, dir string, probes map[string]string) bool {
	repoRoot := ""
	for {
		_, err := os.Lstat(filepath.Join(dir, ".git"))
		if err == nil {
			repoRoot = dir
			break
		}
		if !os.IsNotExist(err) {
			return false
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			break
		}
		dir = parent
	}
	if repoRoot == "" {
		return true
	}
	if i.LaunchCwd == "" {
		return false
	}
	for _, w := range registeredWorktrees(i, probes) {
		if w == repoRoot {
			return true
		}
	}
	return false
}

func removalProbeInput(i Input) Input {
	i.Env = EnvMap(environment(i.Env))
	for key := range i.Env {
		if has([]string{"GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_CEILING_DIRECTORIES", "GIT_DISCOVERY_ACROSS_FILESYSTEM", "GIT_CONFIG"}, key) || strings.HasPrefix(key, "GIT_CONFIG_") {
			delete(i.Env, key)
		}
	}
	return i
}

func privateRemovalWorktree(i Input, targetDir string, probes map[string]string) (string, bool) {
	key := "private-worktree-list\x00" + i.Cwd
	list, cached := probes[key]
	if !cached {
		list = probe(i, "git", "-C", i.Cwd, "worktree", "list", "--porcelain", "-z")
		probes[key] = list
	}
	root := ""
	for _, record := range strings.Split(list, "\x00") {
		if !strings.HasPrefix(record, "worktree ") {
			continue
		}
		candidate := physical(strings.TrimPrefix(record, "worktree "))
		if (targetDir == candidate || strings.HasPrefix(targetDir, candidate+"/")) && len(candidate) > len(root) {
			root = candidate
		}
	}
	if root == "" {
		return "", false
	}
	rel, err := filepath.Rel(root, targetDir)
	if err != nil {
		return "", false
	}
	current := root
	if rel != "." {
		for _, part := range strings.Split(rel, string(filepath.Separator)) {
			current = filepath.Join(current, part)
			if _, err := os.Lstat(filepath.Join(current, ".git")); err == nil || !os.IsNotExist(err) {
				return "", false
			}
		}
	}
	return root, true
}
func wildcard(a []string) bool {
	send, skip := false, false
	mode := ""
	for _, t := range a {
		if send {
			if skip {
				skip = false
				continue
			}
			if t == "--" {
				continue
			}
			if strings.Contains(t, "=") && strings.HasPrefix(t, "-") {
				continue
			}
			if has(strings.Fields("--room --reply-to --from --to --label --project --caller --workspace --tab --cwd --wait --timeout"), t) {
				skip = true
				continue
			}
			if strings.HasPrefix(t, "-") {
				continue
			}
			return t == "*"
		}
		if t == "send" && (mode == "" || mode == "msg" || mode == "agent") {
			send = true
		}
		if t == "msg" || t == "agent" {
			mode = t
		}
	}
	return false
}
func hasDangerWord(c Config, i Input) bool {
	if i.runtimeLine {
		i.RawLine = ""
		i.Args = i.scriptKnownArgs
	}
	line := i.Line()
	if i.RawLine != "" && i.dangerLine != "" {
		line = i.dangerLine
	}
	for _, w := range strings.FieldsFunc(strings.ToLower(line), func(r rune) bool { return !unicode.IsLetter(r) && !unicode.IsDigit(r) }) {
		if has(defaults(c.DangerWords, []string{"publish", "deploy"}), w) {
			return true
		}
	}
	return false
}
func danger(c Config, i Input) bool {
	if has([]string{"git", "gh", "ikesu", "herdr"}, filepath.Base(i.Command)) {
		return false
	}
	// npm pub のような略記は語として現れないので、公開レジストリへの公開もここで拾う。
	return hasDangerWord(c, i) || registryPublish(i)
}
func temporaryKey(c Config, i Input) string {
	cmd, a := filepath.Base(i.Command), i.Args
	if wildcard(a) && has([]string{"ikesu", "herdr"}, cmd) || has(strings.Fields("dd mkfs fdisk diskutil format parted gparted"), cmd) {
		return ""
	}
	scope := probe(i, "git", "rev-parse", "--show-toplevel")
	if scope == "" {
		scope = physical(i.Cwd)
	}
	if has([]string{"trash", "rmdir", "rimraf", "mv"}, cmd) {
		return "delete:" + cmd + ":" + scope
	}
	if cmd == "git" {
		g := ""
		switch arg(a, 0) {
		case "reset", "restore":
			g = "reset-restore"
		case "clean":
			g = "clean"
		case "push":
			g = "push-review"
			if force(a) {
				g = "push-force"
			}
		case "stash":
			if has([]string{"drop", "clear"}, arg(a, 1)) {
				g = "stash-drop-clear"
			}
		case "merge", "cherry-pick":
			if arg(a, 1) == "--abort" {
				g = arg(a, 0) + "-abort"
			}
		}
		if g != "" {
			return "git:" + g + ":" + scope
		}
	}
	if danger(c, i) {
		return "danger:" + cmd + ":" + deployEnvironment(i) + ":" + scope
	}
	s := arg(a, 0)
	if s == "" {
		s = "-"
	}
	return cmd + ":" + s + ":" + scope
}
func deployEnvironment(i Input) string {
	for n, t := range i.Args {
		if n > 0 && has(strings.Fields("--env -e --stage --target --profile"), i.Args[n-1]) {
			if e := envName(strings.ToLower(t), true); e != "unknown" {
				return e
			}
		}
	}
	return envName(strings.ToLower(i.Line()), false)
}
func envName(s string, exact bool) string {
	if strings.Contains(s, "prod") {
		return "prod"
	}
	for _, g := range []struct {
		words []string
		name  string
	}{{[]string{"stg", "stage", "staging"}, "stg"}, {[]string{"preview", "pre", "canary"}, "preview"}, {[]string{"dev", "development", "local"}, "dev"}} {
		for _, w := range g.words {
			if exact && s == w || !exact && w != "pre" && strings.Contains(s, w) {
				return g.name
			}
		}
	}
	return "unknown"
}

// sandboxArgs は、ikesu の前置きの指定（--session・--machine・--no-session）を飛ばして、
// `ikesu guard sandbox` ならその後ろの引数を返す。
func sandboxArgs(cmd string, a []string) ([]string, bool) {
	if filepath.Base(cmd) != "ikesu" {
		return nil, false
	}
	for len(a) > 0 {
		switch {
		case a[0] == "--session" || a[0] == "--machine":
			if len(a) < 2 {
				return nil, false
			}
			a = a[2:]
			continue
		case strings.HasPrefix(a[0], "--session=") || strings.HasPrefix(a[0], "--machine=") || a[0] == "--no-session":
			a = a[1:]
			continue
		}
		break
	}
	if len(a) >= 2 && a[0] == "guard" && a[1] == "sandbox" {
		return a[2:], true
	}
	return nil, false
}

// sandboxInner は `ikesu guard sandbox` の引数から、箱の中のコマンドと、箱を広げる指定
// （--net・--write・--port）を取り出す。広げる指定があれば widen にその名前を返す。
func sandboxInner(a []string) (inner []string, widen string) {
	for k := 0; k < len(a); k++ {
		switch a[k] {
		case "--":
			return a[k+1:], widen
		case "--net", "--write", "--port":
			if widen == "" {
				widen = a[k]
			}
			if a[k] != "--net" {
				k++
			}
		case "--help", "-h":
		default:
			// 知らない指定は ikesu が断るが、判定では広げる指定として扱う。
			if widen == "" {
				widen = a[k]
			}
		}
	}
	return nil, widen
}
