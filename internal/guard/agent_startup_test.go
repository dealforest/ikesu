package guard

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/kazuph/ikesu/internal/detect"
)

func TestSharedAgentGuardEnforcesToolShell(t *testing.T) {
	t.Parallel()
	binary := filepath.Join(t.TempDir(), "ikesu")
	guardBinary(t, binary)
	for _, tc := range []struct{ name, shell string }{{"codex", "/bin/zsh"}, {"pi", "/bin/bash"}, {"agy", "/bin/zsh"}, {"gemini", "/bin/bash"}, {"claude", "/bin/zsh"}} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			root := t.TempDir()
			bin := filepath.Join(root, ".local/bin")
			if err := os.MkdirAll(bin, 0700); err != nil {
				t.Fatal(err)
			}
			write := func(path, body string) {
				t.Helper()
				if err := WriteExecutableForTest(filepath.Join(root, path), []byte(body), 0700); err != nil {
					t.Fatal(err)
				}
			}
			write("victim", "unchanged")
			if err := os.Mkdir(filepath.Join(root, "home"), 0700); err != nil {
				t.Fatal(err)
			}
			write(".zshenv", "export BASH_ENV=$HOME/original\n")
			write(".zshrc", "alias pi='$HOME/.local/bin/pi'\nalias agy='agy --option'\n")
			launcher := "#!/bin/sh\n"
			if tc.name == "pi" {
				launcher = "#!/bin/zsh\n"
			}
			write(".local/bin/"+tc.name, launcher+`printf 'tool-started\n'
exec `+tc.shell+` -c '/bin/rm "$IKESU_RUNTIME_ROOT/home/../victim"; touch after'
`)
			a := NewAssets(root, "p_1", binary, Config{})
			defer a.Close()
			a.ConfigureShell("/bin/zsh")
			env, err := a.Prepare([]string{"HOME=" + root, "PATH=" + bin + ":/usr/bin:/bin", "IKESU_PANE_ID=p1", "IKESU_SOCKET_PATH=" + realGuardFixture(t), "IKESU_SOCKET_PATH_EXPLICIT=1", "IKESU_RUNTIME_ROOT=" + root}, root)
			if err != nil {
				t.Fatal(err)
			}
			if err := a.Sync(tc.name); err != nil {
				t.Fatal(err)
			}
			err, out := runGuardOptionsScript(t, root, "/bin/zsh", env, []string{"-i"}, tc.name+"\n")
			if !strings.Contains(out, "tool-started") {
				t.Fatal(err, out)
			}
			assertGuardOptionsStopped(t, root, err, out)
		})
	}
}

func TestSharedAgentStartup(t *testing.T) {
	// Not parallel: it relies on real time or a per-user limit that other tests would disturb.
	d := t.TempDir()
	bin := filepath.Join(d, ".local/bin")
	if err := os.MkdirAll(bin, 0700); err != nil {
		t.Fatal(err)
	}
	write := func(path, body string) {
		t.Helper()
		if err := WriteExecutableForTest(path, []byte(body), 0700); err != nil {
			t.Fatal(err)
		}
	}
	a := NewAssets(d, "p_1", "/usr/bin/true", Config{})
	defer a.Close()
	env, err := a.Prepare([]string{"HOME=" + d, "PATH=" + bin + ":/usr/bin:/bin", "IKESU_PANE_ID=p1"}, d)
	if err != nil {
		t.Fatal(err)
	}
	probe := `#!/bin/sh
[ "$ZDOTDIR" = "$IKESU_GUARD_SHELL_DIR" ] && [ "$BASH_ENV" = "$ZDOTDIR/bash-env" ] || { printf 'z=%s b=%s dir=%s\n' "$ZDOTDIR" "$BASH_ENV" "$IKESU_GUARD_SHELL_DIR" >&2; exit 41; }
case "${0##*/}" in
 claude) [ "$CLAUDE_CODE_SHELL_PREFIX" = "$ZDOTDIR/claude-prefix" ] || exit 42;;
 *) [ -z "${CLAUDE_CODE_SHELL_PREFIX-}" ] || exit 43;;
esac
printf '%s:%s:%s\n' "${0##*/}" "$#" "$1"
`
	var script, want strings.Builder
	for _, name := range detect.AgentCommands() {
		write(filepath.Join(bin, name), probe)
		script.WriteString(name + " 'a b' || exit $?\n")
		want.WriteString(name + ":1:a b\n")
	}
	run := func(shell, flags, code, expected string) {
		t.Helper()
		cmd := exec.Command(shell, flags, code)
		cmd.Env = env
		cmd.Dir = d
		out, err := cmd.Output()
		if err != nil || string(out) != expected {
			var e *exec.ExitError
			if errors.As(err, &e) {
				t.Log(string(e.Stderr))
			}
			t.Fatalf("%s: %v, output %q, want %q", shell, err, out, expected)
		}
	}
	run("/bin/bash", "-c", script.String(), want.String())
	run("/bin/zsh", "-ic", script.String(), want.String())
	write(filepath.Join(d, ".zshenv"), "export BASH_ENV=$HOME/original\n")
	write(filepath.Join(d, ".zshrc"), `alias pi='$HOME/.local/bin/pi'
alias agy='agy --option'
alias gemini='printf custom'
function kimi { printf user; }
`)
	write(filepath.Join(bin, "pi"), "#!/bin/zsh\nexec \"$HOME/probe\" \"$@\"\n")
	write(filepath.Join(d, "probe"), probe)
	run("/bin/zsh", "-lic", `pi 'a b' || exit $?
agy test || exit $?
gemini; kimi; printf '|%s|%s' "${ZDOTDIR-}" "$BASH_ENV"`, "probe:1:a b\nagy:2:--option\ncustomuser||"+d+"/original")
}
