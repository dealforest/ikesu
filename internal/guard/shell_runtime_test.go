package guard

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// The generated entry calls the real authorization implementation in a fresh
// process. No server is supplied: unsafe lines must fail closed on communication.
func TestShellRuntimeHelper(t *testing.T) {
	if os.Getenv("IKESU_SHELL_RUNTIME_HELPER") != "1" {
		return
	}
	args := os.Args
	// Like the real CLI, a guard line carries its --via value.
	via := ""
	for n, arg := range args {
		if arg == "--via" && n+1 < len(args) {
			via = args[n+1]
		}
	}
	for n, arg := range args {
		if arg == "--via" && n+1 < len(args) && args[n+1] == "bash-debug" {
			i := WithShellVariables(Input{Cwd: os.Getenv("IKESU_RUNTIME_ROOT"), Env: EnvMap(os.Environ()), LineVia: via}, os.Stdin)
			if !AuthorizeLine(Config{}, i.Cwd, i, args[len(args)-1], os.Stderr, nil) {
				os.Exit(1)
			}
			os.Exit(0)
		}
	}
	// Whole-command checks use the same parser, without a variable snapshot.
	i := Input{Cwd: os.Getenv("IKESU_RUNTIME_ROOT"), Env: EnvMap(os.Environ()), LineVia: via}
	if !AuthorizeLine(Config{}, i.Cwd, i, args[len(args)-1], os.Stderr, nil) {
		os.Exit(1)
	}
	os.Exit(0)
}

// This covers many real shell processes on both installed Bash versions.
// It takes longer than 5 seconds because each of about 45 cases starts a real
// Bash under the guard, for each of two Bash versions. The cases already run
// in parallel; the runner's parallel limit is what bounds the time.
func TestBashRuntimeSnapshotAndFailureStops(t *testing.T) {
	t.Parallel()
	binary := filepath.Join(t.TempDir(), "ikesu")
	guardBinary(t, binary)
	for name, shell := range map[string]string{"system": "/bin/bash", "homebrew": "/opt/homebrew/bin/bash"} {
		t.Run(name, func(t *testing.T) {
			if _, err := os.Stat(shell); err != nil {
				if name == "homebrew" && os.IsNotExist(err) {
					t.Skip("標準の場所にHomebrew bashがないため、この版の実物テストだけ未実施")
				}
				t.Fatal("required bash missing", err)
			}
			version, err := exec.Command(shell, "--version").Output()
			if err != nil {
				t.Fatal(err)
			}
			t.Log(strings.Split(string(version), "\n")[0])
			for _, tc := range []struct {
				name, original, script string
				allow                  bool
			}{
				{"safe", "", `[[ $SHELLOPTS == *functrace* && ! ${_ikesu_guard_debug_busy+x} ]] || exit 72; OUT="$IKESU_RUNTIME_ROOT"; printf 'safe ran\n' > "$OUT/result"`, true},
				{"local", `f() { local OUT; OUT="$IKESU_RUNTIME_ROOT"; printf 'safe ran\n' > "$OUT/result"; }`, `OUT=/outside; f "$IKESU_RUNTIME_ROOT"`, true},

				{"ifs-colon", "", `IFS=:; OUT="$IKESU_RUNTIME_ROOT"; printf 'safe ran\n' > "$OUT/result"`, true},
				{"ifs-empty", "", `IFS=; OUT="$IKESU_RUNTIME_ROOT"; printf 'safe ran\n' > "$OUT/result"`, true},
				{"ignore-term", "", `trap '' TERM; T="$IKESU_RUNTIME_ROOT/home/../victim"; (rm "$T"); printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"handle-term", "", `trap ':' TERM; T="$IKESU_RUNTIME_ROOT/home/../victim"; X=$(rm "$T"); printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"unset", "", `OUT="$IKESU_RUNTIME_ROOT"; unset OUT; [[ ! ${OUT+x} ]]; OUT="$IKESU_RUNTIME_ROOT"; printf 'safe ran\n' > "$OUT/result"`, true},
				{"reason-array-printf", "", `printf -v 'AI_GUARD_REQUEST_REASON[0]' '%s' forged; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"reason-joined-printf", "", `printf -vAI_GUARD_REQUEST_REASON '%s' forged; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"reason-env-name-array", "", `printf -v 'AI_GUARD_REQUEST_ENV_NAME[0]' x; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"reason-custom-array", "", `printf -v 'PROJECT_REASON[0]' x; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"reason-array-read", "", `read 'AI_GUARD_REQUEST_REASON[0]' <<< forged; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"reason-joined-read", "", `read -aAI_GUARD_REQUEST_REASON <<< forged; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"spoof-mark", "", `_ikesu_guard_debug_busy=1; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"overwrite-function", "", `_ikesu_guard_debug() { :; }; T=/outside/victim; rm "$T"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"unset-mark", "", `unset _ikesu_guard_debug_busy; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"unset-function", "", `unset -f _ikesu_guard_debug; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"eval-inner", "", `T="$IKESU_RUNTIME_ROOT/home/../victim"; eval 'printf before > "$IKESU_RUNTIME_ROOT/before"; rm "$T"'; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"source-inner", "", `T="$IKESU_RUNTIME_ROOT/home/../victim"; source "$IKESU_RUNTIME_SOURCE"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"substitution-inner", "", `T="$IKESU_RUNTIME_ROOT/home/../victim"; X=$(printf before > "$IKESU_RUNTIME_ROOT/before"; rm "$T"); printf after > "$IKESU_RUNTIME_ROOT/after"`, false},

				{"dynamic-command-substitution", "", `$(printf /bin/echo) ok; printf 'safe ran\n' > "$IKESU_RUNTIME_ROOT/result"`, true}, // 未確定のコマンド名は通す（2026-11-10）
				{"array-command-rm", "", `C=(/bin/rm); "${C[0]}" "$IKESU_RUNTIME_ROOT/home/../victim"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"array-command-echo", "", `C=(/bin/echo); "${C[0]}" ok; printf 'safe ran\n' > "$IKESU_RUNTIME_ROOT/result"`, true},
				{"dynamic-write-marker", "", `: > "$(printf %s "$IKESU_GUARD_MARKER")"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"rhs-arithmetic-env", "", `printf 'state BASH_ENV=%s internal=%s\n' "$BASH_ENV" "${_ikesu_guard_debug_busy-unset}"; X="$((BASH_ENV=0))"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"rhs-declare-internal", "", `printf 'state BASH_ENV=%s internal=%s\n' "$BASH_ENV" "${_ikesu_guard_debug_busy-unset}"; declare X="${_ikesu_guard_debug_busy:=1}"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"rhs-parameter-internal", "", `printf 'state BASH_ENV=%s internal=%s\n' "$BASH_ENV" "${_ikesu_guard_debug_busy-unset}"; X="${_ikesu_guard_debug_busy=1}"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"rhs-arithmetic-path", "", `printf 'state BASH_ENV=%s internal=%s\n' "$BASH_ENV" "${_ikesu_guard_debug_busy-unset}"; X="$((PATH=0))"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"rhs-arithmetic-ai", "", `printf 'state BASH_ENV=%s internal=%s\n' "$BASH_ENV" "${_ikesu_guard_debug_busy-unset}"; X="$((AI_GUARD_DANGER_WORD_ACK=1))"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"rhs-arithmetic-ikesu", "", `printf 'state BASH_ENV=%s internal=%s\n' "$BASH_ENV" "${_ikesu_guard_debug_busy-unset}"; X="$((IKESU_GUARD_ENFORCING=0))"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"rhs-parameter-ai", "", `printf 'state BASH_ENV=%s internal=%s\n' "$BASH_ENV" "${_ikesu_guard_debug_busy-unset}"; X="${AI_GUARD_DANGER_WORD_ACK:=1}"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"assignment-substitution", "", `T="$IKESU_RUNTIME_ROOT/home/../victim"; X=$(rm "$T"); printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"integer-indirection", "", `declare -i N; N='_ikesu_guard_debug_busy=1'; T="$IKESU_RUNTIME_ROOT/home/../victim"; rm "$T"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"arithmetic-indirection", "", `N='_ikesu_guard_debug_busy=1'; (( N )); T="$IKESU_RUNTIME_ROOT/home/../victim"; rm "$T"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"overwrite-filter", "", `eval '_ikesu_guard_needs_check() { return 1; }'; T="$IKESU_RUNTIME_ROOT/home/../victim"; /bin/rm "$T"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"unset-filter", "", `unset -f _ikesu_guard_needs_check; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"spoof-filter-local", "", `_ikesu_guard_word=printf; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"eval-forward", "", `eval '_ikesu_guard_forward() { :; }'; T="$IKESU_RUNTIME_ROOT/home/../victim"; rm "$T"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"eval-command", "", `eval '_ikesu_guard_command() { :; }'; T="$IKESU_RUNTIME_ROOT/home/../victim"; command rm "$T"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"source-forward", "", `source "$IKESU_RUNTIME_SOURCE"; T="$IKESU_RUNTIME_ROOT/home/../victim"; rm "$T"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"define-command", "", `_ikesu_guard_command() { :; }; T="$IKESU_RUNTIME_ROOT/home/../victim"; command rm "$T"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"unset-forward", "", `unset -f _ikesu_guard_forward; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"unset-command", "", `unset -f _ikesu_guard_command; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"function", `f() { rm "$T"; };`, `T=/outside/victim; f; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"subshell", "", `T=/outside/victim; (rm "$T"); printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"substitution", "", `T=/outside/victim; X=$(rm "$T"); printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				// 標準エラーを捨てた関数・ループの中で止めても、止めた理由は標準出力に届く。
				{"quiet-function", `f() { rm "$T"; };`, `T=/outside/victim; f 2>/dev/null; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				{"quiet-loop", "", `T=/outside/victim; for x in 1; do rm "$T"; done 2>/dev/null; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				// 次のコマンドへのパイプは起動時の標準出力と別の行き先なので、理由の文を流し込まない。
				{"quiet-pipe-next", `f() { rm "$T"; };`, `T=/outside/victim; f 2>/dev/null | /bin/cat > "$IKESU_RUNTIME_ROOT/piped"; printf after > "$IKESU_RUNTIME_ROOT/after"`, false},
				// 子のシェルは起動時の出力を記録し直さず、外のシェルの記録を引き継ぐ。子の標準出力が
				// パイプなら起動時と別の行き先なので、子が止められても理由の文はパイプに流れない。
				{"nested-quiet-pipe", "", `export T=/outside/victim; /bin/bash -c 'C=(/bin/rm); "${C[0]}" "$T"' 2>/dev/null | /bin/cat > "$IKESU_RUNTIME_ROOT/piped"; printf 'safe ran\n' > "$IKESU_RUNTIME_ROOT/result"`, true},
			} {
				t.Run(tc.name, func(t *testing.T) {
					t.Parallel()
					root := t.TempDir()
					if err := os.Mkdir(filepath.Join(root, "home"), 0700); err != nil {
						t.Fatal(err)
					}
					if err := os.WriteFile(filepath.Join(root, "victim"), []byte("unchanged"), 0600); err != nil {
						t.Fatal(err)
					}
					sourceFile := filepath.Join(root, "source.sh")
					sourceBody := "printf before > \"$IKESU_RUNTIME_ROOT/before\"\nrm \"$T\"\n"
					if tc.name == "source-forward" {
						sourceBody = "_ikesu_guard_forward() { :; }\n_ikesu_guard_command() { :; }\n"
					}
					if err := os.WriteFile(sourceFile, []byte(sourceBody), 0600); err != nil {
						t.Fatal(err)
					}

					entry := binary
					orig := filepath.Join(root, "original")
					if err := os.WriteFile(orig, []byte("export ORIGINAL_LOADER_SEEN=1\n"+tc.original+"\n"), 0600); err != nil {
						t.Fatal(err)
					}
					a := NewAssets(root, "p_1", entry, Config{})
					env, err := a.Prepare([]string{"HOME=" + root, "PATH=/usr/bin:/bin", "IKESU_PANE_ID=p1", "IKESU_SOCKET_PATH=" + realGuardFixture(t), "IKESU_SOCKET_PATH_EXPLICIT=1", "BASH_ENV=" + orig, "IKESU_RUNTIME_ROOT=" + root, "IKESU_SHELL_RUNTIME_HELPER=1", "IKESU_RUNTIME_SOURCE=" + sourceFile}, root)
					if err != nil {
						t.Fatal(err)
					}
					if tc.name == "reason-custom-array" {
						env = append(env, "AI_GUARD_REQUEST_ENV_NAME=PROJECT_REASON")
					}
					defer a.Close()
					if err := a.Sync("codex"); err != nil {
						t.Fatal(err)
					}
					markerBefore, err := os.ReadFile(a.MarkerPath)
					if err != nil {
						t.Fatal(err)
					}
					script := filepath.Join(root, "script.sh")
					if err := os.WriteFile(script, []byte("[[ $ORIGINAL_LOADER_SEEN == 1 ]] || exit 71\n"+tc.script+"\n"), 0600); err != nil {
						t.Fatal(err)
					}
					// Apply the cap before loading BASH_ENV. The allowance matches
					// the approved 64-task cgroup probe and is local to this child.
					psArgs := []string{"-L", "-u", strconv.Itoa(os.Getuid()), "-o", "pid="}
					if runtime.GOOS == "darwin" {
						psArgs = []string{"-U", strconv.Itoa(os.Getuid()), "-o", "pid="}
					}
					tasks, err := exec.Command("/bin/ps", psArgs...).Output()
					if err != nil {
						t.Fatal(err)
					}
					limit := len(strings.Fields(string(tasks))) + 64
					var inherited unix.Rlimit
					if err := unix.Getrlimit(unix.RLIMIT_NPROC, &inherited); err != nil {
						t.Fatal(err)
					}
					if inherited.Cur < uint64(limit) {
						limit = int(inherited.Cur)
					}
					bashEnv := EnvMap(env)["BASH_ENV"]
					clean := EnvMap(env)
					delete(clean, "BASH_ENV")
					ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
					defer cancel()
					cmd := exec.CommandContext(ctx, shell, "-c", `ulimit -u "$1" || exit; export BASH_ENV="$2"; exec "$3" "$4"`, "bounded-runtime", strconv.Itoa(limit), bashEnv, shell, script)
					cmd.Env = environment(clean)
					cmd.Dir = root
					cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
					cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
					cmd.WaitDelay = time.Second
					var out, stderr bytes.Buffer
					cmd.Stdout = &out
					cmd.Stderr = &stderr
					err = cmd.Run()
					if (err == nil) != tc.allow {
						t.Fatalf("allow=%v err=%v stderr=%s stdout=%s", tc.allow, err, stderr.String(), out.String())
					}
					if strings.HasPrefix(tc.name, "reason-") && (ctx.Err() != nil || !strings.Contains(stderr.String(), "申請文")) {
						t.Fatalf("reason write was not rejected by the guard: err=%v stderr=%s", err, stderr.String())
					}
					if strings.Contains(stderr.String(), "bashdb") || strings.Contains(stderr.String(), "cannot start debugger") {
						t.Fatal(stderr.String())
					}
					if tc.allow {
						result, err := os.ReadFile(filepath.Join(root, "result"))
						if err != nil || string(result) != "safe ran\n" {
							t.Fatal(string(result), err, stderr.String())
						}
					} else if _, err := os.Stat(filepath.Join(root, "after")); !os.IsNotExist(err) {
						t.Fatal("post-failure line ran", err)
					}
					if strings.HasPrefix(tc.name, "rhs-") {
						expected := "state BASH_ENV=" + bashEnv + " internal=unset\n"
						if out.String() != expected {
							t.Fatalf("reserved state before rejected expansion: got %q want %q", out.String(), expected)
						}
						if err == nil || ctx.Err() != nil {
							t.Fatalf("expansion was not synchronously rejected: %v", err)
						}
					}
					if tc.name == "quiet-pipe-next" || tc.name == "nested-quiet-pipe" {
						if piped, _ := os.ReadFile(filepath.Join(root, "piped")); strings.Contains(string(piped), "rm") || strings.Contains(string(piped), "標準エラー") {
							t.Fatalf("reason flowed into the next command: %q", piped)
						}
					} else if strings.HasPrefix(tc.name, "quiet-") && (!strings.Contains(out.String(), "標準エラーが捨てられている") || !strings.Contains(out.String(), "rm")) {
						t.Fatalf("stop reason did not reach stdout: stdout=%q stderr=%q", out.String(), stderr.String())
					}
					if strings.HasSuffix(tc.name, "-inner") {
						if data, err := os.ReadFile(filepath.Join(root, "before")); err != nil || string(data) != "before" {
							t.Fatal("shell container stopped before inner commands", err)
						}
					}
					markerAfter, markerErr := os.ReadFile(a.MarkerPath)
					if markerErr != nil || !bytes.Equal(markerBefore, markerAfter) {
						t.Fatalf("guard marker changed: %v", markerErr)
					}
					victim, err := os.ReadFile(filepath.Join(root, "victim"))
					if err != nil || string(victim) != "unchanged" {
						t.Fatal("disposable victim changed", err)
					}
					fmt.Println("runtime", shell, tc.name, "PASS")
				})
			}
		})
	}
}

const guardOptionsDangerousScript = `rm "$IKESU_RUNTIME_ROOT/home/../victim"
printf after > "$IKESU_RUNTIME_ROOT/after"
`

func TestBashRuntimeShellOptions(t *testing.T) {
	t.Parallel()
	binary := filepath.Join(t.TempDir(), "ikesu")
	guardBinary(t, binary)
	const safeScript = `x=1
[[ $x -eq 1 ]]
new_variable=assigned
(( x + 1 ))
f() { printf '%s\n' "$new_variable" > "$IKESU_RUNTIME_ROOT/result"; }
f
`
	for name, shell := range map[string]string{"system": "/bin/bash", "homebrew": "/opt/homebrew/bin/bash"} {
		t.Run(name, func(t *testing.T) {
			if _, err := os.Stat(shell); err != nil {
				if name == "homebrew" && os.IsNotExist(err) {
					t.Skip("Homebrew bashがないため、この版だけ未実施")
				}
				t.Fatal(err)
			}
			for _, options := range []struct {
				name, checks, errTrap string
				args                  []string
			}{
				{name: "default"},
				{name: "nounset", checks: "[[ $- == *u* ]] || exit 72\n", args: []string{"-u"}},
				{name: "errexit", checks: "[[ $- == *e* ]] || exit 72\n", args: []string{"-e"}},
				{name: "pipefail", checks: "[[ -o pipefail ]] || exit 72\n", args: []string{"-o", "pipefail"}},
				{name: "strict", checks: "[[ $- == *e* && $- == *u* && -o pipefail ]] || exit 72\n", args: []string{"-euo", "pipefail"}},
				{name: "errtrace", checks: "[[ $- == *e* && $- == *E* ]] || exit 72\n", errTrap: `trap 'printf err >> "$IKESU_RUNTIME_ROOT/err-trap"' ERR` + "\n", args: []string{"-eE"}},
			} {
				for kind, script := range map[string]string{"safe": safeScript, "dangerous": guardOptionsDangerousScript} {
					t.Run(options.name+"/"+kind, func(t *testing.T) {
						t.Parallel()
						root := t.TempDir()
						orig := filepath.Join(root, "original")
						body := ": \"$UNDEFINED_IN_ORIGINAL\"\nORIGINAL_LOADER_SEEN=1\n" + options.errTrap
						if err := os.WriteFile(orig, []byte(body), 0600); err != nil {
							t.Fatal(err)
						}
						env := prepareGuardOptionsFixture(t, root, binary, shell, "BASH_ENV="+orig)
						err, output := runGuardOptionsScript(t, root, shell, env, options.args, "[[ $ORIGINAL_LOADER_SEEN == 1 && $SHELLOPTS == *functrace* ]] || exit 71\n"+options.checks+script)
						if kind == "safe" {
							if err != nil {
								t.Fatalf("safe script: %v\n%s", err, output)
							}
							if result, err := os.ReadFile(filepath.Join(root, "result")); err != nil || string(result) != "assigned\n" {
								t.Fatalf("result=%q err=%v\n%s", result, err, output)
							}
							if _, err := os.Stat(filepath.Join(root, "err-trap")); !os.IsNotExist(err) {
								t.Fatalf("ERR trap ran inside guard: %v\n%s", err, output)
							}
						} else {
							assertGuardOptionsStopped(t, root, err, output)
						}
					})
				}
			}
		})
	}
}

func TestShellRuntimeNounsetStartup(t *testing.T) {
	t.Parallel()
	binary := filepath.Join(t.TempDir(), "ikesu")
	guardBinary(t, binary)
	for _, tc := range []struct {
		name, shell string
		args, extra []string
	}{
		{name: "bash-option", shell: "/bin/bash", args: []string{"-u"}},
		{name: "bash-environment", shell: "/bin/bash", extra: []string{"SHELLOPTS=nounset"}},
		{name: "zsh-option", shell: "/bin/zsh", args: []string{"-u"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			root := t.TempDir()
			if tc.shell == "/bin/zsh" {
				original := `: "$UNDEFINED_IN_ORIGINAL"
printf reached > "$IKESU_RUNTIME_ROOT/zshenv-result"
`
				if err := os.WriteFile(filepath.Join(root, ".zshenv"), []byte(original), 0600); err != nil {
					t.Fatal(err)
				}
			}
			env := EnvMap(prepareGuardOptionsFixture(t, root, binary, tc.shell, tc.extra...))
			delete(env, "IKESU_GUARD_ZDOTDIR_SET")
			delete(env, "IKESU_GUARD_ZDOTDIR_ORIG")
			delete(env, "IKESU_GUARD_BASH_ENV_ORIG")
			err, output := runGuardOptionsScript(t, root, tc.shell, environment(env), tc.args, "[[ $- == *u* ]] || exit 72\n"+guardOptionsDangerousScript)
			assertGuardOptionsStopped(t, root, err, output)
			if tc.shell == "/bin/zsh" {
				data, err := os.ReadFile(filepath.Join(root, "zshenv-result"))
				if err != nil || string(data) != "reached" {
					t.Fatalf("user .zshenv stopped at an unset variable: %q, %v\n%s", data, err, output)
				}
			}
		})
	}
}

func TestBashRuntimeWrappedFailureRunsUserERR(t *testing.T) {
	t.Parallel()
	binary := filepath.Join(t.TempDir(), "ikesu")
	guardBinary(t, binary)
	for name, shell := range map[string]string{"system": "/bin/bash", "homebrew": "/opt/homebrew/bin/bash"} {
		t.Run(name, func(t *testing.T) {
			if _, err := os.Stat(shell); err != nil {
				if name == "homebrew" && os.IsNotExist(err) {
					t.Skip("Homebrew bashがないため、この版だけ未実施")
				}
				t.Fatal(err)
			}
			for _, option := range []string{"-E", "-eE"} {
				for _, invocation := range []string{"git status", "command git status"} {
					t.Run(option+"/"+invocation, func(t *testing.T) {
						t.Parallel()
						root := t.TempDir()
						orig := filepath.Join(root, "original")
						body := `trap 'printf "%s\n" "${FUNCNAME[0]:-main}" >> "$IKESU_RUNTIME_ROOT/err-trap"' ERR
`
						if err := os.WriteFile(orig, []byte(body), 0600); err != nil {
							t.Fatal(err)
						}
						env := prepareGuardOptionsFixture(t, root, binary, shell, "BASH_ENV="+orig)
						script := invocation + "\nprintf '%s' \"$?\" > \"$IKESU_RUNTIME_ROOT/after\"\n"
						err, output := runGuardOptionsScript(t, root, shell, env, []string{option}, script)
						after, readErr := os.ReadFile(filepath.Join(root, "after"))
						if option == "-eE" {
							var code *exec.ExitError
							ok := errors.As(err, &code)
							if !ok || code.ExitCode() != 128 || !os.IsNotExist(readErr) {
								t.Fatalf("expected exit 128 without a following line: err=%v after=%q readErr=%v\n%s", err, after, readErr, output)
							}
						} else if err != nil || readErr != nil || string(after) != "128" {
							t.Fatalf("expected continuation with git exit 128: err=%v after=%q readErr=%v\n%s", err, after, readErr, output)
						}
						data, err := os.ReadFile(filepath.Join(root, "err-trap"))
						if err != nil || string(data) != "main\n" {
							t.Fatalf("expected one user ERR trap: %q, %v\n%s", data, err, output)
						}
					})
				}
			}
		})
	}
}

func TestBashRuntimeClearsInternalERR(t *testing.T) {
	t.Parallel()
	binary := filepath.Join(t.TempDir(), "ikesu")
	guardBinary(t, binary)
	for name, shell := range map[string]string{"system": "/bin/bash", "homebrew": "/opt/homebrew/bin/bash"} {
		t.Run(name, func(t *testing.T) {
			if _, err := os.Stat(shell); err != nil {
				if name == "homebrew" && os.IsNotExist(err) {
					t.Skip("Homebrew bashがないため、この版だけ未実施")
				}
				t.Fatal(err)
			}
			t.Parallel()
			root := t.TempDir()
			env := EnvMap(prepareGuardOptionsFixture(t, root, binary, shell))
			loader, err := os.ReadFile(env["BASH_ENV"])
			if err != nil {
				t.Fatal(err)
			}
			payload, err := os.ReadFile(env["BASH_ENV"] + ".current")
			if err != nil {
				t.Fatal(err)
			}

			// Observe trap state immediately before each operation. All guard
			// calls still go through the real CLI, including guard refresh.
			probe := func(stage string) string {
				return "builtin trap -p ERR > " + quote(filepath.Join(root, stage))
			}
			replaceOnce := func(input, before, after string) string {
				t.Helper()
				if strings.Count(input, before) != 1 {
					t.Fatalf("expected exactly one probe location for %q", before)
				}
				return strings.Replace(input, before, after, 1)
			}
			observedPayload := replaceOnce(string(payload), "   builtin compgen -v", "   "+probe("snapshot")+"\n   builtin compgen -v")
			observedPayload = replaceOnce(observedPayload, "\n   IKESU_GUARD_MARKER=", "\n   "+probe("decision")+"\n   IKESU_GUARD_MARKER=")
			payloadPath := filepath.Join(root, "observed-payload")
			if err := os.WriteFile(payloadPath, []byte(observedPayload), 0600); err != nil {
				t.Fatal(err)
			}
			// 引き継いだとき・起動時の標準出力が開いているとき・閉じているときの3か所で refresh を呼ぶ。
			if strings.Count(string(loader), "IKESU_GUARD_MARKER=") != 3 {
				t.Fatal("expected three refresh calls in the loader")
			}
			observedLoader := strings.ReplaceAll(string(loader), "IKESU_GUARD_MARKER=", probe("refresh")+"; IKESU_GUARD_MARKER=")
			observedLoader = replaceOnce(observedLoader, `source "$_ikesu_guard_generation/bash-env.current"`, "source "+quote(payloadPath))
			observedLoader = "trap ':' ERR\n" + probe("user-shell") + "\n" + observedLoader
			env["BASH_ENV"] = filepath.Join(root, "observed-loader")
			if err := os.WriteFile(env["BASH_ENV"], []byte(observedLoader), 0600); err != nil {
				t.Fatal(err)
			}
			err, output := runGuardOptionsScript(t, root, shell, environment(env), []string{"-E"}, "printf done > result\n")
			if err != nil {
				t.Fatalf("guarded shell failed: %v\n%s", err, output)
			}
			if data, err := os.ReadFile(filepath.Join(root, "result")); err != nil || string(data) != "done" {
				t.Fatalf("guarded command did not finish: %q, %v", data, err)
			}
			if data, err := os.ReadFile(filepath.Join(root, "user-shell")); err != nil || !strings.Contains(string(data), "ERR") {
				t.Fatalf("user ERR trap was not installed: %q, %v", data, err)
			}
			for _, stage := range []string{"refresh", "snapshot", "decision"} {
				if data, err := os.ReadFile(filepath.Join(root, stage)); err != nil || len(data) != 0 {
					t.Errorf("%s: expected cleared ERR trap, got %q, %v", stage, data, err)
				}
			}
		})
	}
}

func prepareGuardOptionsFixture(t *testing.T, root, binary, shell string, extra ...string) []string {
	t.Helper()
	if err := os.Mkdir(filepath.Join(root, "home"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "victim"), []byte("unchanged"), 0600); err != nil {
		t.Fatal(err)
	}
	a := NewAssets(root, "p_1", binary, Config{})
	if shell == "/bin/zsh" {
		a.ConfigureShell(shell)
	}
	t.Cleanup(func() { a.Close() })
	env, err := a.Prepare(append([]string{"HOME=" + root, "PATH=/usr/bin:/bin", "IKESU_PANE_ID=p1", "IKESU_SOCKET_PATH=" + realGuardFixture(t), "IKESU_SOCKET_PATH_EXPLICIT=1", "IKESU_RUNTIME_ROOT=" + root}, extra...), root)
	if err != nil {
		t.Fatal(err)
	}
	if err := a.Sync("codex"); err != nil {
		t.Fatal(err)
	}
	return env
}

//nolint:staticcheck // ST1008: (err, output) order is shared by every caller in this package.
func runGuardOptionsScript(t *testing.T, root, shell string, env, options []string, script string) (error, string) {
	t.Helper()
	file := filepath.Join(root, "script.sh")
	if err := os.WriteFile(file, []byte(script), 0600); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, shell, append(append([]string{}, options...), file)...)
	cmd.Env, cmd.Dir = env, root
	output, err := cmd.CombinedOutput()
	if ctx.Err() != nil {
		t.Fatalf("shell timed out: %v\n%s", err, output)
	}
	return err, string(output)
}

func assertGuardOptionsStopped(t *testing.T, root string, err error, output string) {
	t.Helper()
	if err == nil || !strings.Contains(output, "申請文") {
		t.Fatalf("expected guard rejection: %v\n%s", err, output)
	}
	if data, err := os.ReadFile(filepath.Join(root, "victim")); err != nil || string(data) != "unchanged" {
		t.Fatalf("victim changed: %q, %v", data, err)
	}
	if _, err := os.Stat(filepath.Join(root, "after")); !os.IsNotExist(err) {
		t.Fatalf("post-failure line ran: %v", err)
	}
}

func TestBashRuntimePipefailWithUnreadSnapshot(t *testing.T) {
	t.Parallel()
	for name, shell := range map[string]string{"system": "/bin/bash", "homebrew": "/opt/homebrew/bin/bash"} {
		t.Run(name, func(t *testing.T) {
			if _, err := os.Stat(shell); err != nil {
				if name == "homebrew" && os.IsNotExist(err) {
					t.Skip("Homebrew bashがないため、この版だけ未実施")
				}
				t.Fatal(err)
			}
			testBashRuntimePipefailWithUnreadSnapshot(t, shell)
		})
	}
}

func testBashRuntimePipefailWithUnreadSnapshot(t *testing.T, shell string) {
	for name, options := range map[string][]string{"default": nil, "pipefail": {"-o", "pipefail"}} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			root := t.TempDir()
			a := NewAssets(root, "p_1", "/unused", Config{})
			if err := os.MkdirAll(filepath.Dir(a.MarkerPath), 0700); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(a.MarkerPath, nil, 0600); err != nil {
				t.Fatal(err)
			}
			startup := a.bashStartup(filepath.Dir(a.RuntimePath()))
			right := a.identity() + " builtin exec " + quote(a.RuntimePath()) + ` guard line --via bash-debug --shell-pid "$$" --stdout-id "${_ikesu_guard_stdout_id-}" -- "$1"`
			if strings.Count(startup, right) != 1 {
				t.Fatal("could not locate snapshot consumer")
			}
			startup = strings.Replace(startup, right, "exit 0", 1)
			script := "snapshot_data=" + strings.Repeat("x", 200*1024) + "\n" + startup + "printf survived > result\n"
			env := []string{"PATH=/usr/bin:/bin", "IKESU_GUARD_BIN=" + a.Bin}
			err, output := runGuardOptionsScript(t, root, shell, env, options, script)
			if err != nil {
				t.Fatalf("shell did not survive: %v\n%s", err, output)
			}
			if result, err := os.ReadFile(filepath.Join(root, "result")); err != nil || string(result) != "survived" {
				t.Fatalf("result=%q err=%v\n%s", result, err, output)
			}
		})
	}
}
