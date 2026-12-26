package guard

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// runShell は、1つの試験のシェルを5秒・出力だけで走らせる（プロセスを増やさない）。
func runShell(t *testing.T, shell string, script string) string {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	args := []string{"-c", script}
	if filepath.Base(shell) == "bash" {
		args = append([]string{"--noprofile", "--norc"}, args...)
	} else {
		args = append([]string{"-f"}, args...)
	}
	cmd := exec.CommandContext(ctx, shell, args...)
	cmd.Env = []string{"PATH=/usr/bin:/bin"}
	out, err := cmd.CombinedOutput()
	if ctx.Err() != nil || err != nil {
		t.Fatalf("%s: %v %v\n%s", shell, ctx.Err(), err, out)
	}
	return string(out)
}

func TestPlainWrappedNamesLeaveOutDelegation(t *testing.T) {
	t.Parallel()
	a := NewAssets(t.TempDir(), "plain", "/unused", Config{})
	names := a.plainWrappedNames()
	for _, name := range names {
		if name == "env" || name == "command" {
			t.Fatalf("%s は中身を別のプログラムに渡すので、近道に入れない", name)
		}
	}
	if !has(names, "rm") || !has(names, "git") {
		t.Fatalf("names = %v", names)
	}
	weird := NewAssets(t.TempDir(), "plain", "/unused", Config{Targets: []string{"a b", "x;y", "ok"}})
	if got := weird.plainWrappedNames(); len(got) != 1 || got[0] != "ok" {
		t.Fatalf("名前に使えない文字を含む名前は近道に入れない: %v", got)
	}
}

// 近道に入れる名前は、行の判定と実行時の判定（guard exec）が同じ答えを出す名前でなければならない。
// 同じ引数で両方を比べる（env を外す理由の確認も兼ねる）。
func TestPlainWrappedNamesJudgeTheSameAsLine(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	if e := os.WriteFile(filepath.Join(root, "evil.sh"), []byte("rm -rf /outside/plain-victim\n"), 0600); e != nil {
		t.Fatal(e)
	}
	i := Input{Cwd: root, LaunchCwd: root, Env: map[string]string{"PATH": "/usr/bin:/bin", "HOME": root}}
	// 既定の名前に加えて、行の判定だけが中身まで見る名前を targets に入れても、近道の名前は
	// 同じ答えを出す（それらの名前は近道から外れる）。
	c := Config{Targets: append(Config{}.Commands(), "nice", "nohup", "time", "timeout", "python3", "bash", "sh", "node", "find", "rg", "grep", "ls", "du", "tree", "sudo", "xargs", "sed", "mkdir")}
	a := NewAssets(t.TempDir(), "plain", "/unused", c)
	argsList := [][]string{nil, {"-rf", "/outside/x"}, {"x"}, {"push", "origin", "main"}, {"push", "-f"}, {"status"}, {"run", "deploy"}, {"sh", "./evil.sh"}, {"/bin/rm", "/outside/x"}, {"guard", "claude-prefix", "--", "x"}, {"foo", "/"}, {"-r", "x", "/"}}
	// bash の行（変数の写しを付けた実行時の行）と、zsh の行（打った行と同じ扱い）の両方で比べる。
	// zsh の近道は deploy・publish を含む行を外すので、その語を含む行は zsh では比べない。
	bashLine := WithShellVariables(i, strings.NewReader(""))
	for _, name := range a.plainWrappedNames() {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			for _, args := range argsList {
				line := strings.TrimSpace(name + " " + strings.Join(args, " "))
				own := i
				own.Command, own.Args = name, args
				exec := Evaluate(c, own)
				for _, lineInput := range []Input{bashLine, i} {
					if !lineInput.runtimeLine && hasDangerWord(c, Input{RawLine: line}) {
						continue
					}
					_, byLine, _ := lineVerdict(c, lineInput, line)
					if exec.Decision != byLine.Decision || exec.Decision == "ask" && exec.Tier != byLine.Tier {
						t.Errorf("%q (runtime=%v): 実行時 %s(%s,%v) と行 %s(%s,%v) が違う", line, lineInput.runtimeLine, exec.Decision, exec.Rule, exec.Tier, byLine.Decision, byLine.Rule, byLine.Tier)
					}
				}
			}
		})
	}
	// 外した名前は、違う答えになる例がある（だから近道から外している）。
	for _, line := range []string{"env sh ./evil.sh", "nice /bin/rm -rf /outside/x"} {
		words := strings.Fields(line)
		own := i
		own.Command, own.Args = words[0], words[1:]
		exec := Evaluate(c, own)
		_, byLine, _ := lineVerdict(c, bashLine, line)
		if exec.Decision == byLine.Decision {
			t.Errorf("%q: 実行時 %s と行 %s が同じ（近道から外す理由の例になっていない）", line, exec.Decision, byLine.Decision)
		}
	}
	names := a.plainWrappedNames()
	for _, name := range []string{"env", "command", "nice", "nohup", "time", "timeout", "python3", "bash", "sh", "node", "find", "rg", "grep", "ls", "du", "tree", "sudo", "xargs", "sed", "mkdir", "arch"} {
		if has(names, name) {
			t.Errorf("%s が近道の名前に入っている", name)
		}
	}
}

// 行の判定の入口（_ikesu_guard_needs_check）がいつも判定へ回す名前は、近道にも入れない。
func TestPlainLineOnlyNamesCoverNeedsCheck(t *testing.T) {
	t.Parallel()
	a := NewAssets(t.TempDir(), "plain", "/unused", Config{})
	text := a.debugHook("bash")
	for _, start := range []string{" xargs|find|", " trap|unset|"} {
		k := strings.Index(text, start)
		if k < 0 {
			t.Fatalf("%q が入口に無い", start)
		}
		list := text[k+1:]
		list = list[:strings.Index(list, ")")]
		for _, name := range strings.Split(list, "|") {
			if name != "_ikesu_guard_*" && !plainLineOnlyNames[name] {
				t.Errorf("%s が plainLineOnlyNames に無い", name)
			}
		}
	}
}

func TestBashPlainWrapped(t *testing.T) {
	t.Parallel()
	a := NewAssets(t.TempDir(), "plain", "/unused", Config{Targets: []string{"rm", "git", "gh", "env", "cp"}})
	setup := a.bashPlainForms() + `_ikesu_guard_wrapper_names=" rm git gh env"
function rm { _ikesu_guard_forward 'rm' "$@" || return $?; }
function git { _ikesu_guard_forward 'git' "$@" || return $?; }
function gh { echo custom; }
function env { _ikesu_guard_forward 'env' "$@" || return $?; }
function cp { _ikesu_guard_forward 'cp' "$@" || return $?; }
check() { _ikesu_guard_plain_wrapped "$1" && printf '%s=1\n' "$1" || printf '%s=0\n' "$1"; }
`
	cases := []struct {
		line  string
		plain bool
	}{
		{"rm -rf /x", true}, {"git status", true}, {"git", true}, {"git push origin main:main", true}, {"rm a,b@c%d+e", true},
		{"gh pr list", false},                        // 中身が生成したものと違う
		{"env /bin/rm /x", false}, {"cp a b", false}, // env は名前から外す。cp は包み関数の一覧に無い
		{"rm x > /dev/null", false}, {"rm x 2>/dev/null", false}, {"rm x=1", false}, {"rm $x", false}, {"rm ~/x", false}, {"rm *", false},
		{"rm 'a'", false}, {"rm a;b", false}, {"rm a\\ b", false}, {"rm a\tb", false}, {"rm {a,b}", false}, {"rm a|b", false}, {"rm a&", false},
		{"rm x\nrm y", false},
	}
	var script strings.Builder
	script.WriteString(setup + "_ikesu_guard_finalized=1\n")
	for _, tc := range cases {
		script.WriteString("check " + quote(tc.line) + "\n")
	}
	// nocasematch のときは、名前と中身の照合が大文字小文字を区別しなくなるので近道しない。
	script.WriteString("shopt -s nocasematch\ncheck 'git status'\nshopt -u nocasematch\n")
	script.WriteString("unset _ikesu_guard_finalized\ncheck 'rm -rf /x'\n")
	out := runShell(t, "/bin/bash", script.String())
	if !strings.HasSuffix(out, "git status=0\nrm -rf /x=0\n") {
		t.Errorf("nocasematch のときは近道しない\n%s", out)
	}
	for _, tc := range cases {
		want := tc.line + "=0"
		if tc.plain {
			want = tc.line + "=1"
		}
		if !strings.Contains(out, want+"\n") {
			t.Errorf("%q: want %s\n%s", tc.line, want, out)
		}
	}
	if !strings.HasSuffix(out, "rm -rf /x=0\n") {
		t.Errorf("起動の途中（_ikesu_guard_finalized が無い）は近道しない\n%s", out)
	}
}

func TestZshPlainWrapped(t *testing.T) {
	t.Parallel()
	if _, e := os.Stat("/bin/zsh"); e != nil {
		t.Skip("zsh がありません")
	}
	a := NewAssets(t.TempDir(), "plain", "/unused", Config{Targets: []string{"rm", "git", "gh", "env"}})
	setup := a.shellCore() + a.shellWrappers() + zshWrapperTexts + a.zshPlainForms() + `function gh { echo custom; }
check() { ZSH_DEBUG_CMD=$1; _ikesu_guard_zplain && print -r -- "$1=1" || print -r -- "$1=0"; }
`
	cases := []struct {
		line  string
		plain bool
	}{
		{"rm -rf /x", true}, {"git status", true}, {"git", true},
		{"gh pr list", false}, {"env /bin/rm /x", false}, {"git push origin deploy", false}, {"git push PUBLISH", false}, {"rm x > /dev/null", false}, {"rm x=1", false}, {"rm =rm", false}, {"rm $x", false},
		{"rm ~/x", false}, {"rm *", false}, {"rm a^b", false}, {"rm a#b", false}, {"rm 'a'", false}, {"rm a;b", false},
	}
	var script strings.Builder
	script.WriteString(setup)
	for _, tc := range cases {
		script.WriteString("check " + quote(tc.line) + "\n")
	}
	// 包み関数が呼ぶ関数を書き換えたら近道しない。
	script.WriteString("_ikesu_guard_forward() { :; }\ncheck 'rm -rf /y'\n")
	out := runShell(t, "/bin/zsh", script.String())
	for _, tc := range cases {
		want := tc.line + "=0"
		if tc.plain {
			want = tc.line + "=1"
		}
		if !strings.Contains(out, want+"\n") {
			t.Errorf("%q: want %s\n%s", tc.line, want, out)
		}
	}
	if !strings.Contains(out, "rm -rf /y=0\n") {
		t.Errorf("_ikesu_guard_forward を書き換えた後は近道しない\n%s", out)
	}
}

func TestBashReadsVariables(t *testing.T) {
	t.Parallel()
	a := NewAssets(t.TempDir(), "plain", "/unused", Config{})
	cases := []struct {
		line  string
		reads bool
	}{
		{"git status", false}, {"ls -la /tmp", false}, {"rm -rf ./build", false}, {"make test 2>&1", false}, {"go test ./... > out.txt", false}, {"printf ok", true},
		{"echo $HOME", true}, {"echo ${X}", true}, {"ls ~/x", true}, {"ls *.go", true}, {"cd /tmp", true}, {"X=1 cmd", true}, {"read x", true},
		{"cat <<EOF", true}, {"a | b", true}, {"a && b", true}, {"(a)", true}, {"[[ -n x ]]", true}, {"export X", true}, {"compgen -v", true},
		{"getopts ab o", true}, {"echo `id`", true}, {"echo \\$X", true},
	}
	var script strings.Builder
	script.WriteString(a.bashPlainForms())
	for _, tc := range cases {
		script.WriteString("_ikesu_guard_reads_variables " + quote(tc.line) + " && printf '%s=1\\n' " + quote(tc.line) + " || printf '%s=0\\n' " + quote(tc.line) + "\n")
	}
	out := runShell(t, "/bin/bash", script.String())
	for _, tc := range cases {
		want := tc.line + "=0"
		if tc.reads {
			want = tc.line + "=1"
		}
		if !strings.Contains(out, want+"\n") {
			t.Errorf("%q: want %s\n%s", tc.line, want, out)
		}
	}
}

func TestSetsKeyword(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		args []string
		want bool
	}{
		{[]string{"-k"}, true}, {[]string{"-ek"}, true}, {[]string{"-o", "keyword"}, true}, {[]string{"-e", "-o", "KEYWORD"}, true},
		{[]string{"-eo", "keyword"}, true}, {[]string{"-euo", "pipefail", "-o", "keyword"}, true}, {[]string{"-oe", "keyword"}, true}, {[]string{"-eo", "pipefail"}, false},
		{[]string{"+k"}, false}, {[]string{"+o", "keyword"}, false}, {[]string{"+eo", "keyword"}, false}, {[]string{"-e"}, false}, {[]string{"--", "-k"}, false}, {[]string{"x", "-k"}, false}, {nil, false},
	} {
		if got := setsKeyword(tc.args); got != tc.want {
			t.Errorf("set %v: got %v want %v", tc.args, got, tc.want)
		}
	}
	for _, tc := range []struct {
		args []string
		want bool
	}{
		{[]string{"-so", "keyword"}, true}, {[]string{"-o", "-s", "keyword"}, true}, {[]string{"-os", "pipefail", "KEYWORD"}, true},
		{[]string{"-uo", "keyword"}, false}, {[]string{"-s", "keyword"}, false}, {[]string{"-so", "pipefail"}, false}, {[]string{"-o", "keyword"}, false}, {[]string{"-qo", "keyword"}, false},
	} {
		if got := shoptSetsKeyword(tc.args); got != tc.want {
			t.Errorf("shopt %v: got %v want %v", tc.args, got, tc.want)
		}
	}
	for _, in := range []Input{{Command: "set", Args: []string{"-k"}}, {Command: "set", Args: []string{"-eo", "keyword"}}, {Command: "shopt", Args: []string{"-so", "keyword"}}} {
		if v := classify(Config{}, in); v.Decision != "block" || v.Rule != "shell-keyword" {
			t.Errorf("%s %v: %+v", in.Command, in.Args, v)
		}
	}
	// zsh の set -k は INTERACTIVE_COMMENTS なので止めない。bash の行では止める。
	root := t.TempDir()
	for _, via := range []string{"zsh-debug", "bash-debug"} {
		i := Input{Cwd: root, LaunchCwd: root, LineVia: via, Env: map[string]string{"PATH": "/usr/bin:/bin", "HOME": root}}
		if via == "bash-debug" {
			i = WithShellVariables(i, strings.NewReader(""))
		}
		_, v, _ := lineVerdict(Config{}, i, "set -k")
		if blocked := v.Rule == "shell-keyword"; blocked != (via == "bash-debug") {
			t.Errorf("%s: set -k %+v", via, v)
		}
	}
}

// set・shopt の束ねたオプション（+eo functrace、-uo functrace）でも、判定を弱める変更を見つける。
func TestSetChangesGuardClusters(t *testing.T) {
	t.Parallel()
	for _, args := range [][]string{{"+o", "functrace"}, {"+eo", "functrace"}, {"+eT"}, {"-o", "extdebug"}} {
		if !setChangesGuard(args) {
			t.Errorf("set %v が見つからない", args)
		}
	}
	for _, args := range [][]string{{"-eo", "functrace"}, {"-eT"}, {"-e"}, {"+eo", "pipefail"}} {
		if setChangesGuard(args) {
			t.Errorf("set %v を弱める変更と見た", args)
		}
	}
	for _, args := range [][]string{{"-uo", "functrace"}, {"-o", "-u", "functrace"}, {"-s", "extdebug"}} {
		if reason, _ := boundaryTier(Input{Command: "shopt", Args: args}); reason == "" {
			t.Errorf("shopt %v が見つからない", args)
		}
	}
	if reason, _ := boundaryTier(Input{Command: "shopt", Args: []string{"-so", "functrace"}}); reason != "" {
		t.Errorf("shopt -so functrace: %s", reason)
	}
}

func TestProbeKeyHasNoCollisions(t *testing.T) {
	t.Parallel()
	a := probeKey("/usr/bin/git", "/w", []string{"a\x00b"}, nil)
	b := probeKey("/usr/bin/git", "/w", []string{"a", "b"}, nil)
	if a == b {
		t.Fatal("区切りの文字を含む引数と2つの引数が同じ鍵になった")
	}
	c := probeKey("/usr/bin/git", "/w", []string{"x"}, []string{"A=1\x002"})
	d := probeKey("/usr/bin/git", "/w", []string{"x"}, []string{"A=1", "2"})
	if c == d {
		t.Fatal("環境変数の区切りで鍵が衝突した")
	}
	if probeKey("/g", "/w", nil, []string{"B=1", "A=1"}) != probeKey("/g", "/w", nil, []string{"A=1", "B=1"}) {
		t.Fatal("環境変数の順番で鍵が変わった")
	}
}

// 同じ判定の中で同じ問い合わせは1回だけ起こす。
func TestProbeMemoAsksOnce(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	count := filepath.Join(dir, "count")
	fake := filepath.Join(dir, "git")
	if e := WriteExecutableForTest(fake, []byte("#!/bin/sh\necho x >> "+count+"\necho /top\n"), 0700); e != nil {
		t.Fatal(e)
	}
	i := withProbeMemo(Input{Cwd: dir, Env: map[string]string{"PATH": dir}})
	for n := 0; n < 3; n++ {
		if got := probe(i, "git", "rev-parse", "--show-toplevel"); got != "/top" {
			t.Fatalf("probe = %q", got)
		}
	}
	probe(i, "git", "rev-parse", "--git-common-dir")
	b, _ := os.ReadFile(count)
	if n := strings.Count(string(b), "x"); n != 2 {
		t.Fatalf("git を %d 回起こした（同じ問い合わせは1回、別の問い合わせでもう1回のはず）", n)
	}
	// 入れ物の無い Input は覚えない。
	probe(Input{Cwd: dir, Env: map[string]string{"PATH": dir}}, "git", "rev-parse", "--show-toplevel")
	b, _ = os.ReadFile(count)
	if n := strings.Count(string(b), "x"); n != 3 {
		t.Fatalf("覚えない Input で %d 回", n)
	}
}

// 包み関数の guard exec には、旧版の ikesu が読めない引数を渡さない（旧版へ戻したときに、開いて
// いるシェルの包み関数が全部失敗しないように）。
func TestForwardPassesOnlyOldOptions(t *testing.T) {
	t.Parallel()
	a := NewAssets(t.TempDir(), "plain", "/unused", Config{})
	text := a.shellCore()
	for _, line := range strings.Split(text, "\n") {
		if strings.Contains(line, "guard exec") && strings.Contains(line, "--stdout-id") {
			t.Errorf("guard exec に --stdout-id を渡している: %s", line)
		}
	}
}
