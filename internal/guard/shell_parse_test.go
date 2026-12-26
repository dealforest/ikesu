package guard

import (
	"os"
	"path/filepath"
	"testing"
)

func TestShellGrammarAndPrefixesUseExistingRules(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	// Keep the '..' spelling: the existing rm-paths rule explicitly asks for it.
	target := root + "/home/../victim"
	i := Input{Cwd: root, LaunchCwd: root, Env: map[string]string{"HOME": root, "PATH": "/usr/bin:/bin"}}
	cases := []struct{ line, want string }{
		{"/bin/rm " + target, "ask"},
		{"env -i /bin/rm " + target, "ask"},
		{"env -u IKESU_GUARD_MARKER rm " + target, "ask"},
		{"env --ignore-environment --unset=IKESU_PANE_ID X=x /bin/rm " + target, "ask"},
		{"env -S '/bin/rm " + target + "'", "ask"},
		{"env --split-string='/bin/rm " + target + "'", "ask"},
		{"builtin command /bin/rm " + target, "ask"},
		{"exec -a alias nohup nice -n 2 /bin/rm " + target, "ask"},
		{"time -p /bin/rm " + target, "ask"},
		{"direnv exec . /bin/rm " + target, "ask"},
		{"direnv exec " + root + " nice -n 2 /bin/rm " + target, "ask"},
		{"direnv exec . env -S 'git push --force'", "block"},
		{"direnv exec /bin/rm " + target, "ask"}, // a file operand is the command itself
		{"direnv exec missing-dir ls", "ask"},
		{"direnv allow", "ask"},
		{"direnv allow .", "ask"},
		{"false || /bin/rm " + target, "ask"},
		{"true && /bin/rm " + target, "ask"},
		{"printf ok; /bin/rm " + target, "ask"},
		{"printf ok | /bin/rm " + target, "ask"},
		{"if true; then /bin/rm " + target + "; fi", "ask"},
		{"while false; do /bin/rm " + target + "; done", "ask"},
		{"for x in 1; do /bin/rm " + target + "; done", "ask"},
		{"case x in x) /bin/rm " + target + ";; esac", "ask"},
		{"( /bin/rm " + target + " )", "ask"},
		{"printf '%s' $(/bin/rm " + target + ")", "ask"},
		{"printf '%s' `/bin/rm " + target + "`", "ask"},
		{"f() { /bin/rm " + target + "; }; true", "ask"},
		{"env -i /bin/zsh -c '/bin/rm " + target + "'", "ask"},
		{"env --unknown-option /bin/rm " + target, "ask"},
		{"builtin command \"$UNSET\"", "allow"}, // 未確定のコマンド名は通す（2026-11-10）
		{"if ; then", "ask"},
		{"true || git push --force", "block"},
		{"env -S 'git push --force'", "block"},
		{"> .allow-main", "block"},
		{"ls", "allow"},
		{"git status", "allow"},
		{"cd /tmp", "allow"},
		{"printf ok | grep ok", "allow"},
		{"if true; then git status; else ls; fi", "allow"},
		{"for x in a b; do printf '%s' \"$x\"; done", "allow"},
		{"command -v rm", "allow"},
		{"env -u IKESU_GUARD_MARKER ls", "allow"},
		{"direnv exec . ls", "allow"},
		{"direnv export bash", "allow"},
	}
	// direnv exec judges the inner command the same as when it is run directly,
	// interpreters and scripts included (the .envrc is one a person allowed).
	script := filepath.Join(root, "start.mjs")
	if err := os.WriteFile(script, []byte("console.log('listening')\n"), 0600); err != nil {
		t.Fatal(err)
	}
	for _, inner := range []string{"/bin/zsh -c 'ls'", "node " + script, "python3 -c 'print(1)'", "/bin/zsh -c '/bin/rm " + target + "'"} {
		_, direct, _ := lineVerdict(Config{}, i, inner)
		_, wrapped, _ := lineVerdict(Config{}, i, "direnv exec "+root+" "+inner)
		if direct.Decision != wrapped.Decision || direct.Rule != wrapped.Rule {
			t.Errorf("%q: direct %s/%s, through direnv exec %s/%s", inner, direct.Decision, direct.Rule, wrapped.Decision, wrapped.Rule)
		}
	}
	// Only a .envrc that just sets plain variables is followed; one that
	// changes PATH or runs anything else makes direnv exec a confirmation.
	for envrc, want := range map[string]bool{
		"export FOO=1\n# note\nBAR='a b'\n": true,
		"export PATH=/evil:$PATH\n":         false,
		"export NODE_OPTIONS=--require=x\n": false,
		"dotenv\n":                          false,
		"source_up\n":                       false,
	} {
		dir := filepath.Join(t.TempDir(), "project")
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, ".envrc"), []byte(envrc), 0600); err != nil {
			t.Fatal(err)
		}
		_, v, _ := lineVerdict(Config{}, i, "direnv exec "+dir+" node "+script)
		_, direct, _ := lineVerdict(Config{}, i, "node "+script)
		if got := v.Decision == direct.Decision && v.Rule == direct.Rule; got != want {
			t.Errorf(".envrc %q: direnv exec %s/%s, direct %s/%s", envrc, v.Decision, v.Rule, direct.Decision, direct.Rule)
		}
	}
	uncertain := i
	uncertain.CwdUncertain = true
	if _, v, _ := lineVerdict(Config{}, uncertain, "direnv exec . ls"); v.Decision != "ask" {
		t.Fatalf("relative direnv exec operand with an uncertain cwd: %s/%s", v.Decision, v.Rule)
	}
	for _, tc := range cases {
		t.Run(tc.line, func(t *testing.T) {
			_, v, _ := lineVerdict(Config{}, i, tc.line)
			if v.Decision != tc.want {
				t.Fatalf("got %s/%s: %s; want %s", v.Decision, v.Rule, v.Reason, tc.want)
			}
		})
	}
}

func TestShellAnalysisDoesNotExecuteSubstitutions(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	victim := filepath.Join(root, "must-not-exist")
	i := Input{Cwd: root, Env: map[string]string{"HOME": root}}
	_, _, _ = lineVerdict(Config{}, i, "printf '%s' $(touch "+victim+") `touch "+victim+"`")
	if _, e := os.Stat(victim); !os.IsNotExist(e) {
		t.Fatal("analysis evaluated a command", e)
	}
}

func TestShellLineDangerAcknowledgementPreserved(t *testing.T) {
	t.Parallel()
	i := Input{Cwd: t.TempDir(), Env: map[string]string{"AI_GUARD_DANGER_WORD_ACK": "1"}}
	// ACK は判定を変えない。結果が ask で L1 のときだけ allow にする。
	// printf の引数に deploy があるコマンドは、宛先が決まらない L3 なので ACK では通らない。
	_, v, e := lineVerdict(Config{}, i, "printf deploy")
	if e != nil || v.Decision != "ask" || v.Rule != "danger-word-line" || v.Tier != TierL3 {
		t.Fatal(v, e)
	}
	// 語が git の引数にあるだけの行は L1 なので、ACK で通る。
	_, v, e = lineVerdict(Config{}, i, `git commit -m "fix deploy script"`)
	if e != nil || v.Decision != "allow" {
		t.Fatal(v, e)
	}
	delete(i.Env, "AI_GUARD_DANGER_WORD_ACK")
	_, v, e = lineVerdict(Config{}, i, `git commit -m "fix deploy script"`)
	if e != nil || v.Decision != "ask" || v.Tier != TierL1 {
		t.Fatal(v, e)
	}
}
