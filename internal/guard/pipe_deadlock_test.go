package guard

import (
	"bytes"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

// runInGroup runs the command in a process group of its own and stops that
// whole group at the end. A stuck pipeline, or a child that outlives the shell
// and holds the output open, cannot keep the test waiting or stay behind. An
// interactive shell cannot run this way, because a new group is not in the
// terminal's foreground.
func runInGroup(limit, delay time.Duration, cmd *exec.Cmd) (string, error) {
	var output bytes.Buffer
	cmd.Stdout, cmd.Stderr = &output, &output
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.WaitDelay = delay
	if err := cmd.Start(); err != nil {
		return "", err
	}
	stop := func() { _ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	defer stop()
	var expired atomic.Bool
	timer := time.AfterFunc(limit, func() { expired.Store(true); stop() })
	err := cmd.Wait()
	timer.Stop()
	if expired.Load() {
		err = errGroupExpired
	}
	return output.String(), err
}

var errGroupExpired = errors.New("the command did not finish in time")

func TestRunInGroupLeavesNothingBehind(t *testing.T) {
	t.Parallel()
	for name, tc := range map[string]struct {
		script string
		want   error
	}{
		"the shell itself is stuck":      {"echo $$ > pid; exec sleep 60", errGroupExpired},
		"a child holds the output open":  {"sleep 60 & echo $! > pid", exec.ErrWaitDelay},
		"a child closed its output only": {"sleep 60 >/dev/null 2>&1 & echo $! > pid", nil},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			cmd := exec.Command("/bin/sh", "-c", tc.script)
			cmd.Dir = t.TempDir()
			if _, err := runInGroup(2*time.Second, time.Second, cmd); !errors.Is(err, tc.want) {
				t.Fatalf("err = %v, want %v", err, tc.want)
			}
			data, err := os.ReadFile(filepath.Join(cmd.Dir, "pid"))
			if err != nil {
				t.Fatal(err)
			}
			pid, err := strconv.Atoi(strings.TrimSpace(string(data)))
			if err != nil {
				t.Fatal(err)
			}
			for deadline := time.Now().Add(10 * time.Second); syscall.Kill(pid, 0) == nil; time.Sleep(10 * time.Millisecond) {
				if time.Now().After(deadline) {
					t.Fatalf("process %d is still there", pid)
				}
			}
		})
	}
}

func runGuardPipeScript(t *testing.T, root, shell string, env []string, script string) (string, error) {
	t.Helper()
	file := filepath.Join(root, "script.sh")
	if err := os.WriteFile(file, []byte(script), 0600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(shell, file)
	cmd.Env, cmd.Dir = env, root
	output, err := runInGroup(20*time.Second, 5*time.Second, cmd)
	if errors.Is(err, errGroupExpired) || errors.Is(err, exec.ErrWaitDelay) {
		t.Fatalf("shell timed out: %v\n%s", err, output)
	}
	return output, err
}

// The check gets the variables as the shell has them. Turning posix mode off
// to start the check must not show in what it reads.
func TestBashRuntimeSnapshotMatchesShell(t *testing.T) {
	t.Parallel()
	for name, mode := range map[string]string{
		"default":        "",
		"posix option":   "set -o posix",
		"posix variable": "export POSIXLY_CORRECT='its own value'",
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			eachBash(t, func(t *testing.T, shell string) {
				root := t.TempDir()
				a := NewAssets(root, "p_1", "/unused", Config{})
				if err := os.MkdirAll(filepath.Dir(a.MarkerPath), 0700); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(a.MarkerPath, nil, 0600); err != nil {
					t.Fatal(err)
				}
				startup := a.bashStartup(filepath.Dir(a.RuntimePath()))
				check := a.identity() + " builtin exec " + quote(a.RuntimePath()) + ` guard line --via bash-debug --shell-pid "$$" --stdout-id "${_ikesu_guard_stdout_id-}" -- "$1"`
				if strings.Count(startup, check) != 1 {
					t.Fatal("could not locate the check")
				}
				// Stand in for the check: keep what it would read, and pass.
				startup = strings.Replace(startup, check, `case "$1" in ('command true '*) exec /bin/cat > snapshot;; esac; exec /bin/cat > /dev/null`, 1)
				script := startup + mode + "\ntext='a b'\nlist=(1 '2 3')\n" +
					"declare -p text list POSIXLY_CORRECT > shell 2>/dev/null\ncase $SHELLOPTS in *posix*) echo posix >> shell;; esac\ncommand true \"$text\"\n"
				env := []string{"PATH=/usr/bin:/bin", "IKESU_GUARD_BIN=" + a.Bin}
				if output, err := runGuardPipeScript(t, root, shell, env, script); err != nil {
					t.Fatalf("shell did not survive: %v\n%s", err, output)
				}
				want, err := os.ReadFile(filepath.Join(root, "shell"))
				if err != nil {
					t.Fatal(err)
				}
				data, err := os.ReadFile(filepath.Join(root, "snapshot"))
				if err != nil {
					t.Fatal(err)
				}
				var got strings.Builder
				posix := ""
				for _, name := range []string{"text", "list", "POSIXLY_CORRECT"} {
					for line := range strings.Lines(string(data)) {
						fields := strings.SplitN(line, " ", 3)
						if len(fields) == 3 && fields[0] == "declare" && strings.HasPrefix(fields[2], name+"=") {
							got.WriteString(line)
						}
						if len(fields) == 3 && strings.HasPrefix(fields[2], "SHELLOPTS=") && strings.Contains(line, "posix") {
							posix = "posix\n"
						}
					}
				}
				if got.String()+posix != string(want) {
					t.Fatalf("the check read\n%s%sbut the shell has\n%s", got.String(), posix, want)
				}
			})
		})
	}
}

// The guard checks a command between two commands of one pipeline. Bash 3.2
// used to wait there for the earlier command too, which was itself waiting for
// the later command to read, so nothing ever ended. More than 100 KB is more
// than any pipe holds.
func TestBashRuntimePipelineDoesNotDeadlock(t *testing.T) {
	t.Parallel()
	binary := filepath.Join(t.TempDir(), "ikesu")
	guardBinary(t, binary)
	// Every reader below needs a check: a plain one would skip it.
	for name, script := range map[string]string{
		"top level":        `printf %s "$big" | command wc -c > count`,
		"substitution":     `n=$(printf %s "$big" | command wc -c); echo "$n" > count`,
		"file writer":      `printf %s "$big" > big; cat big | command wc -c > count`,
		"three commands":   `printf %s "$big" | command cat | command wc -c > count`,
		"function":         `f() { command wc -c; }; printf %s "$big" | f > count`,
		"pipefail errexit": `set -e -o pipefail; printf %s "$big" | command wc -c > count`,
		"stdout closed":    `exec >&-; printf %s "$big" | command wc -c > count`,
		"posix mode":       `set -o posix; printf %s "$big" | command wc -c > count`,
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			eachBash(t, func(t *testing.T, shell string) {
				root := t.TempDir()
				env := prepareGuardOptionsFixture(t, root, binary, shell)
				output, err := runGuardPipeScript(t, root, shell, env, "printf -v big %200000s x\n"+script+"\necho survived > result\n")
				if err != nil {
					t.Fatalf("shell did not survive: %v\n%s", err, output)
				}
				if data, err := os.ReadFile(filepath.Join(root, "count")); err != nil || strings.TrimSpace(string(data)) != "200000" {
					t.Fatalf("count=%q err=%v\n%s", data, err, output)
				}
				if _, err := os.Stat(filepath.Join(root, "result")); err != nil {
					t.Fatalf("the script did not go on: %v\n%s", err, output)
				}
			})
		})
	}
}

// A refusal still stops the shell, in every place of a pipeline and when the
// check cannot start. Nothing after it runs.
func TestBashRuntimePipelineRefusalStops(t *testing.T) {
	t.Parallel()
	binary := filepath.Join(t.TempDir(), "ikesu")
	guardBinary(t, binary)
	for name, script := range map[string]string{
		"reader":        `printf %s "$big" | rm "$PWD/home/../victim"`,
		"writer":        `rm "$PWD/home/../victim" | cat`,
		"substitution":  `x=$(printf %s "$big" | rm "$PWD/home/../victim")`,
		"stdout closed": `exec >&-; rm "$PWD/home/../victim"`,
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			eachBash(t, func(t *testing.T, shell string) {
				root := t.TempDir()
				env := prepareGuardOptionsFixture(t, root, binary, shell)
				output, err := runGuardPipeScript(t, root, shell, env, "printf -v big %200000s x\n"+script+"\necho ran > after\n")
				assertGuardOptionsStopped(t, root, err, output)
			})
		})
	}
	// Each limit makes a different step of starting the check fail: the copy of
	// stdout, the substitution, the snapshot, or the check itself. Without the
	// limit the same command is refused, so no limit may let it through.
	for limit := 3; limit <= 16; limit++ {
		t.Run("at most "+strconv.Itoa(limit)+" descriptors", func(t *testing.T) {
			t.Parallel()
			eachBash(t, func(t *testing.T, shell string) {
				root := t.TempDir()
				env := prepareGuardOptionsFixture(t, root, binary, shell)
				output, err := runGuardPipeScript(t, root, shell, env, "ulimit -n "+strconv.Itoa(limit)+"\ncommand rm \"$PWD/home/../victim\"\necho ran > after\n")
				if err == nil {
					t.Fatalf("the shell went on without a check\n%s", output)
				}
				if data, err := os.ReadFile(filepath.Join(root, "victim")); err != nil || string(data) != "unchanged" {
					t.Fatalf("victim changed: %q, %v\n%s", data, err, output)
				}
				if _, err := os.Stat(filepath.Join(root, "after")); !os.IsNotExist(err) {
					t.Fatalf("a later line ran: %v\n%s", err, output)
				}
			})
		})
	}
}

// The check borrows descriptor 9. A script that uses it keeps its own file.
func TestBashRuntimeCheckKeepsDescriptorNine(t *testing.T) {
	t.Parallel()
	binary := filepath.Join(t.TempDir(), "ikesu")
	guardBinary(t, binary)
	eachBash(t, func(t *testing.T, shell string) {
		root := t.TempDir()
		env := prepareGuardOptionsFixture(t, root, binary, shell)
		output, err := runGuardPipeScript(t, root, shell, env, "exec 9> nine\ncommand echo one >&9\ncommand echo shown\ncommand echo two >&9\n")
		if data, readErr := os.ReadFile(filepath.Join(root, "nine")); err != nil || readErr != nil || string(data) != "one\ntwo\n" || output != "shown\n" {
			t.Fatalf("nine=%q output=%q err=%v readErr=%v", data, output, err, readErr)
		}
	})
}

// The reason for a refusal still reaches the shell's own stdout when stderr is
// discarded, although the check now runs in a command substitution.
func TestBashRuntimeRefusalReasonReachesStdout(t *testing.T) {
	t.Parallel()
	binary := filepath.Join(t.TempDir(), "ikesu")
	guardBinary(t, binary)
	eachBash(t, func(t *testing.T, shell string) {
		root := t.TempDir()
		env := prepareGuardOptionsFixture(t, root, binary, shell)
		output, err := runGuardPipeScript(t, root, shell, env, "exec 2>/dev/null\ncommand rm \"$PWD/home/../victim\"\necho ran > after\n")
		assertGuardOptionsStopped(t, root, err, output)
		if !strings.Contains(output, "標準エラーが捨てられている") {
			t.Fatalf("no notice on stdout: %q", output)
		}
	})
}
