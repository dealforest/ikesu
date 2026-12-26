package guard

import (
	"context"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"
)

// Exercise the generated builtin-only selector without installing any trap.
// The full race run can exceed five seconds because each combination of input,
// IFS, and nounset starts a fresh process on both Bash versions. Run them
// sequentially to keep the number of concurrent shell processes bounded.
func TestBashCheapSelector(t *testing.T) {
	t.Parallel()
	for name, shell := range map[string]string{"system": "/bin/bash", "homebrew": "/opt/homebrew/bin/bash"} {
		t.Run(name, func(t *testing.T) {
			if _, err := os.Stat(shell); err != nil {
				if name == "homebrew" && os.IsNotExist(err) {
					t.Skip("Homebrew bashがないため、この版だけ未実施")
				}
				t.Fatal(err)
			}
			a := NewAssets(t.TempDir(), "selector", "/unused", Config{Targets: []string{"custom-target", "rm"}})
			hook := a.debugHook("bash")
			start := strings.Index(hook, "_ikesu_guard_needs_check() {")
			end := strings.Index(hook, "_ikesu_guard_debug() {")
			selector := "_ikesu_guard_reason_name=PROJECT_REASON\n" + bashSimpleForms + a.bashPlainForms() + hook[start:end]
			assertSelection := func(prefix, line string, check bool) {
				t.Helper()
				for _, ifs := range []string{":", ""} {
					// Compare the printed status so an unbound-variable abort
					// is not mistaken for "no check".
					for _, nounset := range []string{"", "set -u\n"} {
						script := nounset + selector + "\nIFS=" + quote(ifs) + "\n" + prefix + "_ikesu_guard_needs_check " + quote(line) + "\nprintf 'rc=%s' \"$?\"\n"
						ctx, cancel := context.WithTimeout(context.Background(), time.Second*5)
						cmd := exec.CommandContext(ctx, shell, "--noprofile", "--norc", "-c", script)
						cmd.Env = []string{"PATH=/usr/bin:/bin"}
						out, err := cmd.CombinedOutput()
						timedOut := ctx.Err() != nil
						cancel()
						want := "rc=1"
						if check {
							want = "rc=0"
						}
						if timedOut || err != nil || string(out) != want {
							t.Fatalf("prefix=%q line=%q IFS=%q nounset=%v wantCheck=%v err=%v out=%s", prefix, line, ifs, nounset != "", check, err, out)
						}
					}
				}
			}
			for _, tc := range []struct {
				line  string
				check bool
			}{
				{`printf -v AI_GUARD_REQUEST_REASON %s forged`, true}, {`read AI_GUARD_REQUEST_REASON`, true}, {`let 'AI_GUARD_REQUEST_REASON=0'`, true}, {`printf -v "$TARGET" hi`, true}, {`read -r "$TARGET"`, true}, {`readarray "$TARGET"`, true}, {`mapfile "$TARGET"`, true}, {`declare -n ref=other`, true}, {`export 'PROJECT_REASON=forged'`, true}, {"printf '%s' hi", false}, {" /usr/bin/printf hi", false}, {"jq -r .model", false}, {"custom-target read", true}, {"/bin/rm /outside", true},
				{"printf x > out", true}, {"printf x >> out", true}, {"printf x >| out", true}, {"printf x &> out", true},
				{"\"rm\" /outside", true}, {"$CMD /outside", true}, {"$(printf rm) /outside", true}, {"r\\m /outside", true}, {"T=x /bin/rm /outside", true},
				{`X="$((BASH_ENV=0))"`, true}, {`declare X="${_ikesu_guard_debug_busy:=1}"`, true}, {`X="${AI_GUARD_DANGER_WORD_ACK=1}"`, true}, {`X="$((PATH++))"`, true}, {`X="${A[BASH_ENV=0]}"`, true}, {`X='$((BASH_ENV=0))'`, false}, {`PCT=$(clamp_pct "$PCT")`, false}, {`X=$(rm "$T")`, false}, {`X=$(echo) /bin/rm $(echo)`, true}, {`X="${V:-0}"`, false},
				{`PROJECT_REASON=forged`, true}, {`local PROJECT_REASON=forged`, true}, {`X="${PROJECT_REASON:=forged}"`, true}, {`[[ ${PROJECT_REASON:=forged} == x ]]`, true}, {"X=1", false}, {`X="a > b"`, false}, {"X=1 Y=2", false}, {"local v=1 width=2", false}, {"declare X=1", false}, {"declare -- X=1", false}, {"[[ $i -eq 0 ]]", false}, {`[[ -z "$TERM_WIDTH" || "$TERM_WIDTH" -le 0 ]]`, false}, {"(( i++ ))", false}, {"[[ $# -gt 0 ]]", false}, {"(( unset_name + 1 ))", false}, {"(( i < 12 ))", false}, {"[[ $v == x ]]", false}, {"[[ x > y ]]", false},
				{"X=1 > out", true}, {"[[ x == y ]] > out", true}, {"(( i++ )) > out", true}, {"local -n X=PATH", true}, {"declare -i X=1", true}, {"PATH=x", true}, {"local AI_GUARD_DANGER_WORD_ACK=1", true}, {"declare IKESU_PANE_ID=other", true}, {"BASH_ENV=x", true}, {"ENV=x", true}, {"CLAUDE_CODE_SHELL_PREFIX=x", true}, {"(( PATH=1 ))", true},
				{"eval ':'", true}, {"source path", true}, {". path", true}, {"xargs rm", true}, {"find . -exec rm {} \\;", true}, {"bash -c ':'", true}, {"command rm", true}, {"builtin eval ':'", true}, {"exec rm", true}, {"direnv exec . rm x", true}, {"direnv allow", true},
				{"unset _ikesu_guard_word", true}, {"declare _ikesu_guard_word=x", true}, {"set +T", true}, {"trap ':' DEBUG", true}, {"_ikesu_guard_needs_check() { :; }", true},
				{"[[ $1 -eq 0 ]]", true}, {"[[ ${1} -gt 0 ]]", true}, {"[[ $* -eq 0 ]]", true}, {"[[ $@ -eq 0 ]]", true}, {"[[ ${!1} -eq 0 ]]", true}, {"[[ ${@:1} -eq 0 ]]", true},
				{"[[ $? -ne 0 ]]", false}, {"[[ $$ -gt 0 ]]", false}, {"[[ $! -gt 0 ]]", false},
			} {
				assertSelection("", tc.line, tc.check)
			}
			assertSelection("i='PATH=1'\n", "(( i ))", true)
			assertSelection("i=5\n", "(( i ))", false)
		})
	}
}
