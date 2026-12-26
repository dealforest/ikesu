package guard

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/kazuph/ikesu/internal/childenv"
	"golang.org/x/sys/unix"
)

type Record struct {
	OutsidePane bool     `json:"outside_pane,omitempty"`
	Epoch       int64    `json:"ts_epoch"`
	Timestamp   string   `json:"ts"`
	Decision    string   `json:"verdict"`
	Rule        string   `json:"rule"`
	Reason      string   `json:"reason,omitempty"`
	Command     []string `json:"cmd"`
	CommandLine string   `json:"cmd_line"`
	Cwd         string   `json:"cwd"`
	LaunchCwd   string   `json:"launch_dir"`
	Pane        string   `json:"pane_id,omitempty"`
	Workspace   string   `json:"workspace_id,omitempty"`
	Tab         string   `json:"tab_id,omitempty"`
	Agent       string   `json:"agent,omitempty"`
	Via         string   `json:"via"`
	Suppressed  string   `json:"suppressed_by,omitempty"`
	Tier        int      `json:"tier,omitempty"`
	Dest        string   `json:"dest,omitempty"`
	TierRule    string   `json:"tier_rule,omitempty"`
	AllowedBy   string   `json:"allowed_by,omitempty"`
	// RequestReason はエージェントが書いた申請文。伏せ字済み。allow でない行だけに残す。
	RequestReason string `json:"request_reason,omitempty"`
	// Repo は cwd を含むリポジトリ。リポジトリの外なら空で、この版からは空でも項目を書く。
	Repo string `json:"repo"`
}

func ReadMarker(i Input) (Marker, bool, error) {
	if i.VerifiedOutside != nil {
		return *i.VerifiedOutside, true, nil
	}
	p := i.Env["IKESU_GUARD_MARKER"]
	if p == "" {
		return Marker{}, false, nil
	}
	b, e := os.ReadFile(p)
	if e != nil {
		return Marker{Pane: i.Env["IKESU_PANE_ID"]}, true, fmt.Errorf("目印ファイルを読めません: %w", e)
	}
	m, e := decodeMarker(b)
	if e != nil {
		return m, true, fmt.Errorf("目印ファイルが壊れています: %w", e)
	}
	if m.Agent == "" || m.Pane != i.Env["IKESU_PANE_ID"] || !filepath.IsAbs(m.Socket) || !filepath.IsAbs(m.Cwd) {
		return m, true, fmt.Errorf("目印ファイルの画面・エージェント・接続先が不正です")
	}
	if m.Policy == nil {
		return m, true, fmt.Errorf("目印にサーバーのガード設定がありません")
	}
	return m, true, nil
}

const decisionLogMaxBytes = 256 << 20

func Log(root string, i Input, m Marker, v Verdict, via string) error {
	return logWithLimit(root, i, m, v, via, decisionLogMaxBytes)
}

func logWithLimit(root string, i Input, m Marker, v Verdict, via string, limit int64) error {
	d := filepath.Join(root, "guard")
	if e := os.MkdirAll(d, 0700); e != nil {
		return e
	}
	lock, e := lockDecisionLogDirectory(d, unix.LOCK_EX)
	if e != nil {
		return e
	}
	defer lock.Close()

	path := filepath.Join(d, "decisions.jsonl")
	info, e := os.Lstat(path)
	if e != nil && !os.IsNotExist(e) {
		return e
	}
	if e == nil && info.Mode().IsRegular() && info.Size() > limit {
		if e = os.Rename(path, path+".1"); e != nil && !os.IsNotExist(e) {
			return e
		}
	}
	f, e := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0600)
	if e != nil {
		return e
	}
	defer f.Close()
	now := time.Now()
	request := ""
	if v.Decision != "allow" {
		request = truncateRunes(i.redact(requestReason(i)), requestReasonLimit)
	}
	b, e := json.Marshal(Record{RequestReason: request, Repo: i.redact(repoOf(i.Cwd)), OutsidePane: m.OutsidePane, Epoch: now.Unix(), Timestamp: now.UTC().Format(time.RFC3339), Decision: v.Decision, Rule: v.Rule, Reason: i.redact(i.hideSecretVariables(v.Reason)), Command: i.hiddenArgv(), CommandLine: i.redact(i.Line()), Cwd: i.redact(i.Cwd), LaunchCwd: i.redact(i.LaunchCwd), Pane: m.Pane, Workspace: m.Workspace, Tab: m.Tab, Agent: m.Agent, Via: via, Suppressed: v.Suppressed, Tier: v.Tier, Dest: v.Dest, TierRule: v.TierRule, AllowedBy: v.AllowedBy})
	if e != nil {
		return e
	}
	b = append(b, '\n')
	_, e = f.Write(b)
	return e
}

// hiddenArgv は、記録に残す引数。伏せ字の後に、変数から展開した秘密の値も隠す。
func (i Input) hiddenArgv() []string {
	argv := i.redactedArgv()
	for n := range argv {
		argv[n] = i.hideSecretVariables(argv[n])
	}
	return argv
}

// The PID distinguishes an exec loop from a real child process. The argv
// distinguishes direct reentry from an exec into another guarded command.
const shimExecContext = "IKESU_GUARD_EXEC_CONTEXT"

func executionContext(i Input) string {
	data, _ := json.Marshal(struct {
		PID  int
		Argv []string
	}{os.Getpid(), append([]string{i.Command}, i.Args...)})
	return string(data)
}

func CheckShimRecursion(i Input) error {
	if i.Env[shimExecContext] == executionContext(i) {
		return fmt.Errorf("身代わりスクリプトが自分自身を呼び直しました: %s", i.Command)
	}
	return nil
}

func Execute(i Input) error {
	if err := CheckShimRecursion(i); err != nil {
		return err
	}
	context := executionContext(i)
	if e := os.Chdir(i.Cwd); e != nil {
		return e
	}
	inherited := environment(i.Env)
	path, e := Resolve(i.Command, inherited)
	if e != nil {
		return e
	}
	clean := childenv.Scrub(inherited)
	if i.claudeHarness {
		// Claude Code's own hooks and status line run outside the guard, as
		// with the former PreToolUse-only guard; pane identity stays available.
		m := EnvMap(clean)
		for _, key := range []string{"IKESU_PANE_ID", "IKESU_TAB_ID", "IKESU_WORKSPACE_ID"} {
			if value, exists := i.Env[key]; exists {
				m[key] = value
			}
		}
		return syscall.Exec(path, append([]string{i.Command}, i.Args...), environment(m))
	}
	if i.claudeBashEnv != "" {
		// A command shell belongs to the same pane. Keep its guard identity, while
		// Scrub still restores the user's ZDOTDIR and removes agent-session state.
		m := EnvMap(clean)
		for key, value := range i.Env {
			if strings.HasPrefix(key, "IKESU_GUARD_") || has([]string{"IKESU_PANE_ID", "IKESU_TAB_ID", "IKESU_WORKSPACE_ID"}, key) {
				m[key] = value
			}
		}
		if i.Env["IKESU_GUARD_ZDOTDIR_SET"] == "1" {
			m["ZDOTDIR"] = i.Env["IKESU_GUARD_ZDOTDIR_ORIG"]
		} else {
			delete(m, "ZDOTDIR")
		}
		m["BASH_ENV"] = i.claudeBashEnv
		clean = environment(m)
	}
	// Preserve only the new invocation marker and request context, never approval state.
	clean = append(clean, shimExecContext+"="+context,
		"IKESU_GUARD_PARENT_COMMAND="+i.Line(), "IKESU_GUARD_PARENT_REASON="+requestReason(i))
	return syscall.Exec(path, append([]string{i.Command}, i.Args...), clean)
}

// The server policy is storage-only; guard status retains its public marker shape.
func decodeMarker(b []byte) (Marker, error) {
	var stored struct {
		Marker
		Policy *Config `json:"guard_config"`
	}
	err := json.Unmarshal(b, &stored)
	stored.Marker.Policy = stored.Policy
	return stored.Marker, err
}
