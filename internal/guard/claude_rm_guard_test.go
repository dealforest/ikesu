package guard

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

const rmGuardTestID = "0123456789abcdef0123456789abcdef"

// rmGuardBootstrap is Claude Code's launch line with its rm wrapper from dir.
func rmGuardBootstrap(dir, payload string, withGit bool) string {
	line := claudeShellOptionBlocks[len(claudeShellOptionBlocks)-1] + ` >/dev/null 2>&1 || true && ` + claudeWhich +
		`{ \builtin unalias -- 'unsetenv'; \builtin unset -f -- 'unsetenv'; } >/dev/null 2>&1 || true && `
	if withGit {
		line += claudeGitBlock
	}
	return line + strings.ReplaceAll(claudeRmGuard, "IKESU_RM_DIR", dir) + ` && eval ` + quote(payload) + ` < /dev/null && pwd -P >| /tmp/claude-1-cwd`
}

func TestClaudeRmGuardBootstrap(t *testing.T) {
	t.Parallel()
	base, _, _ := tierPane(t, false)
	dir := filepath.Join(base.Env["HOME"], ".claude", "rm-guard", rmGuardTestID)
	payload := `aws --profile team-ro s3 ls`
	check := func(name string) {
		t.Helper()
		for _, withGit := range []bool{false, true} {
			line := rmGuardBootstrap(dir, payload, withGit)
			for _, candidate := range []string{line, strings.Replace(line, " < /dev/null", "", 1), claudeBashTooOld + line} {
				got := ClaudePrefixLine(base, candidate)
				if got != payload {
					t.Fatalf("%s git=%v: not unwrapped: %q", name, withGit, got)
				}
				if _, v, err := lineVerdict(Config{}, base, got); err != nil || v.Tier != TierL2 || v.GrantClass != "aws-profile.team-ro" {
					t.Fatalf("%s: verdict %+v err %v", name, v, err)
				}
			}
		}
	}
	check("missing folder")
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := WriteExecutableForTest(filepath.Join(dir, "rm"), []byte("#!/bin/sh\n"), 0700); err != nil {
		t.Fatal(err)
	}
	check("only rm")

	good := rmGuardBootstrap(dir, payload, false)
	block := strings.ReplaceAll(claudeRmGuard, "IKESU_RM_DIR", dir)
	// The payload may hold the block or the placeholder; it comes back unchanged.
	for _, inner := range []string{"echo " + quote(block), block, "IKESU_RM_GUARD && ls"} {
		if got := ClaudePrefixLine(base, rmGuardBootstrap(dir, inner, false)); got != inner {
			t.Fatalf("payload changed: %q", got)
		}
	}
	for name, line := range map[string]string{
		"other folder":     strings.ReplaceAll(good, dir, "/tmp/rm-guard/"+rmGuardTestID),
		"short id":         strings.ReplaceAll(good, rmGuardTestID, "0123"),
		"not hex":          strings.ReplaceAll(good, rmGuardTestID, strings.Repeat("z", 32)),
		"parent folder":    strings.ReplaceAll(good, dir, dir+"/.."),
		"dot dot inside":   strings.ReplaceAll(good, "/rm-guard/", "/rm-guard/x/../"),
		"double slash":     strings.ReplaceAll(good, "/rm-guard/", "/rm-guard//"),
		"substitution":     strings.ReplaceAll(good, "/rm-guard/", "/rm-guard/$(id)/../"),
		"backquote":        strings.ReplaceAll(good, "/rm-guard/", "/rm-guard/`id`/../"),
		"variable":         strings.ReplaceAll(good, "/rm-guard/", "/rm-guard/${X}/../"),
		"front":            strings.ReplaceAll(good, dir, "/$(id)/.."+dir),
		"separator":        strings.ReplaceAll(good, "/rm-guard/", "/rm-guard/x;id;:/../"),
		"PATH elsewhere":   strings.Replace(good, "export PATH="+dir, "export PATH=/tmp/bin", 1),
		"another variable": strings.Replace(good, "export PATH=", "export AWS_PROFILE=", 1),
		"extra in block":   strings.Replace(good, "shopt -s checkhash;", "shopt -s checkhash; export AWS_PROFILE=x;", 1),
		"twice":            strings.Replace(good, block, block+" && "+block, 1),
		"before options":   block + " && " + strings.Replace(good, block+" && ", "", 1),
		"bare placeholder": strings.Replace(good, block, "IKESU_RM_GUARD", 1),
		"extra command":    good + "; ls",
	} {
		if line == good {
			t.Fatalf("%s: line not changed", name)
		}
		if got := ClaudePrefixLine(base, line); got != line {
			t.Errorf("%s: accepted: %q", name, got)
		}
	}
	// Shell syntax in the configured folder name is not taken as a plain path.
	for _, name := range []string{"/tmp/$(id)", "/tmp/a;id", "/tmp/a b", "relative"} {
		in := base
		in.Env = EnvMap(environment(base.Env))
		in.Env["CLAUDE_CONFIG_DIR"] = name
		line := rmGuardBootstrap(filepath.Join(name, "rm-guard", rmGuardTestID), payload, false)
		if got := ClaudePrefixLine(in, line); got != line {
			t.Errorf("config %q accepted: %q", name, got)
		}
	}
	// Anything else in the folder would come before the real command on PATH.
	if err := WriteExecutableForTest(filepath.Join(dir, "aws"), []byte("#!/bin/sh\n"), 0700); err != nil {
		t.Fatal(err)
	}
	if got := ClaudePrefixLine(base, good); got != good {
		t.Fatalf("accepted a folder that also holds aws: %q", got)
	}
	if err := os.Remove(filepath.Join(dir, "aws")); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(dir, "rm")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("/bin/rm", filepath.Join(dir, "rm")); err != nil {
		t.Fatal(err)
	}
	if got := ClaudePrefixLine(base, good); got != good {
		t.Fatalf("accepted a symlinked rm: %q", got)
	}
}

// The line with Claude Code's return-to-folder text defers to claude-prefix
// just as the plain call does; any change to that text does not.
func TestClaudeReturnToPrefixCall(t *testing.T) {
	t.Parallel()
	root, cwd := t.TempDir(), t.TempDir()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	a := NewAssets(root, "p_1", exe, Config{})
	env, err := a.Prepare([]string{"HOME=" + t.TempDir(), "PATH=/usr/bin:/bin", "IKESU_PANE_ID=p1", "IKESU_SOCKET_PATH=" + filepath.Join(root, "socket")}, cwd)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	if err := a.Sync("claude"); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(EnvMap(env)["HOME"], ".claude", "rm-guard", rmGuardTestID)
	call := filepath.Join(root, "guard", "shell", "p_1", "claude-prefix") + " " + quote(rmGuardBootstrap(dir, "echo deploy", false))
	for _, tc := range []struct {
		name, line string
		want       bool
	}{
		{"with return", claudeReturnTo + call, true},
		{"plain", call, true},
		{"changed return", strings.Replace(claudeReturnTo, "exit 126", "exit 0", 1) + call, false},
		{"twice", claudeReturnTo + claudeReturnTo + call, false},
		{"extra command", claudeReturnTo + call + "; echo deploy", false},
	} {
		asked := false
		await := func(api.DecisionCreateParams, time.Duration) (api.Decision, error) {
			asked = true
			return api.Decision{}, nil
		}
		var errOut bytes.Buffer
		i := Input{Cwd: cwd, LaunchCwd: cwd, Env: EnvMap(env), LineVia: "exec-string"}
		if got := AuthorizeLine(Config{}, root, i, tc.line, &errOut, await); got != tc.want || got && asked {
			t.Errorf("%s: passed=%v asked=%v want %v: %s", tc.name, got, asked, tc.want, errOut.String())
		}
	}
}

// A dangerous approval says why it is one, and never mentions 任せる.
func TestApprovalTitleSaysWhyNoGrant(t *testing.T) {
	t.Parallel()
	base, _, _ := tierPane(t, false)
	for _, tc := range []struct{ line, want string }{
		{`export AWS_PROFILE=other; aws --profile team-ro s3 ls`, "接続先や認証を変えうる処理"},
		{`AWS_PROFILE=other aws --profile team-ro s3 ls`, "接続先や認証を変えうる処理"},
		{`aws --profile team-ro s3 ls "$X"`, "中身が決まらない引数"},
		{`aws --profile team-ro s3 rb s3://b`, "元に戻せない操作（rb）"},
		{`aws --profile team-ro configure list`, "configure は"},
		{`aws --profile team-ro --endpoint-url https://s3.example.com s3 ls`, "--endpoint-url で接続先を変えている"},
		{`aws --version`, "--profile の指定が無い"},
		{`aws --profile team-ro s3 ls; aws --profile team-ro s3 rb s3://b`, "同じ行に危険な内容（規則 aws）があります"},
		{`aws --profile team-ro s3 ls; rm -rf "$X"`, "同じ行に危険な内容（規則 rm-paths）があります"},
		{`rm -rf "$X"; sudo ls`, "削除操作は確認が必要です"},
		{`aws --profile team-ro s3 cp -- a b`, "「--」があり"},
		{`aws --profile team-ro s3 ls remove_x=1`, "元に戻せない操作（remove）"},
		{`npx wrangler deploy --env production`, "本番に影響する可能性があります"},
		{`npx wrangler deploy --env live`, "宛先が開発用だと確かめられません"},
	} {
		i, v, _ := lineVerdict(Config{}, base, tc.line)
		title := approvalTitle(i, v)
		if v.Tier != TierL3 || !strings.Contains(title, tc.want) || strings.Contains(title, "任せる") || strings.Count(title, "（規則: ") != 1 {
			t.Errorf("%q tier=%d title=%q want %q", tc.line, v.Tier, title, tc.want)
		}
	}
	i, v, _ := lineVerdict(Config{}, base, `aws --profile team-ro s3 ls`)
	if title := approvalTitle(i, v); v.Tier != TierL2 || !strings.Contains(title, "プロファイル team-ro") || strings.Contains(title, "任せる") {
		t.Errorf("L2 title=%q", title)
	}
	in := base
	in.Env = EnvMap(environment(base.Env))
	in.Env["AWS_PROFILE"] = "other"
	in.Command, in.Args = "aws", []string{"--profile", "team-ro", "s3", "ls"}
	if v := Evaluate(Config{}, in); v.Tier != TierL3 || !strings.Contains(v.Reason, "環境変数 AWS_PROFILE") {
		t.Errorf("env verdict %+v", v)
	}
}
