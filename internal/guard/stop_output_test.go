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

func TestStopOutputCopiesToStartupStdoutOnlyWhenStderrDiscardedAndStopped(t *testing.T) {
	t.Parallel()
	null, err := os.OpenFile(os.DevNull, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer null.Close()
	dir := t.TempDir()
	create := func(name string) *os.File {
		f, err := os.Create(filepath.Join(dir, name))
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { f.Close() })
		return f
	}
	read := func(f *os.File) string {
		data, _ := os.ReadFile(f.Name())
		return string(data)
	}
	startup := create("startup-stdout")
	id := FDIdentity(startup)
	if id == NoStdoutIdentity {
		t.Fatal("no identity for a regular file")
	}

	s := NewStopOutput(null, startup, id)
	_, _ = s.Write([]byte("❌ ブロック: rm -rf x\n"))
	s.Finish(true)
	if got := read(startup); !strings.Contains(got, "標準エラーが捨てられている") || !strings.Contains(got, "ブロック") {
		t.Fatalf("stopped: %q", got)
	}

	// 通したときは標準出力を汚さない。
	allowed := create("allowed-stdout")
	s = NewStopOutput(null, allowed, FDIdentity(allowed))
	_, _ = s.Write([]byte("承認時のコメント: ok\n"))
	s.Finish(false)
	if got := read(allowed); got != "" {
		t.Fatalf("allowed command's stdout was written: %q", got)
	}

	// 標準出力が起動時と別の行き先（次のコマンドへのパイプや $(…)）なら写さない。
	other := create("pipe-to-next")
	s = NewStopOutput(null, other, id)
	_, _ = s.Write([]byte("❌ ブロック\n"))
	s.Finish(true)
	if got := read(other); got != "" {
		t.Fatalf("copied to another destination: %q", got)
	}

	// 起動時の標準出力が分からなければ写さない。
	s = NewStopOutput(null, other, NoStdoutIdentity)
	_, _ = s.Write([]byte("❌ ブロック\n"))
	s.Finish(true)
	if got := read(other); got != "" {
		t.Fatalf("copied without startup identity: %q", got)
	}

	// 標準エラーがふつうのファイルなら、そのまま書いて写さない。
	stderr := create("stderr")
	s = NewStopOutput(stderr, startup, id)
	before := read(startup)
	_, _ = s.Write([]byte("❌ ブロック2\n"))
	s.Finish(true)
	if read(startup) != before || !strings.Contains(read(stderr), "ブロック2") {
		t.Fatalf("stdout=%q stderr=%q", read(startup), read(stderr))
	}

	// 標準出力も /dev/null なら、同じ行き先でも写さない（写し先が無い）。
	s = NewStopOutput(null, null, FDIdentity(null))
	if s.stdout != nil {
		t.Fatal("stdout /dev/null should not be a copy destination")
	}
}

// 標準出力を閉じて起動したシェルも、見張りの起動ファイルで止まらずに動く（識別は none になる）。
func TestBashStartupWithClosedStdout(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	binary := filepath.Join(dir, "ikesu")
	guardBinary(t, binary)
	root := t.TempDir()
	a := NewAssets(root, "p_1", binary, Config{})
	env, err := a.Prepare([]string{"HOME=" + root, "PATH=/usr/bin:/bin", "IKESU_PANE_ID=p1", "IKESU_SOCKET_PATH=" + realGuardFixture(t), "IKESU_SOCKET_PATH_EXPLICIT=1"}, root)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	if err := a.Sync("codex"); err != nil {
		t.Fatal(err)
	}
	script := filepath.Join(root, "script.sh")
	if err := os.WriteFile(script, []byte(`printf '%s' "${IKESU_GUARD_STDOUT_ID-unset}" > ran`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	// /bin/sh は BASH_ENV を読まないので、閉じた標準出力のまま bash を起動するのに使う。
	cmd := exec.CommandContext(ctx, "/bin/sh", "-c", `exec "$0" "$1" >&-`, "/bin/bash", script)
	cmd.Env, cmd.Dir = env, root
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("%v %s", err, out)
	}
	if data, err := os.ReadFile(filepath.Join(root, "ran")); err != nil || string(data) != NoStdoutIdentity {
		t.Fatalf("ran=%q err=%v", data, err)
	}
}

// zsh でも、標準エラーを捨てたループの中で止めた理由がエージェントに届き、次のコマンドへの
// パイプには流れない。
func TestZshQuietStopReasonReachesStdout(t *testing.T) {
	t.Parallel()
	if _, err := os.Stat("/bin/zsh"); err != nil {
		t.Skip("zsh がないため未実施")
	}
	binary := filepath.Join(t.TempDir(), "ikesu")
	guardBinary(t, binary)
	for name, line := range map[string]string{
		"loop":      `for x in 1; do /bin/rm "$T"; done 2>/dev/null`,
		"pipe-next": `for x in 1; do /bin/rm "$T"; done 2>/dev/null | /bin/cat > "$IKESU_RUNTIME_ROOT/piped"`,
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			root := t.TempDir()
			env := zshGuardEnv(t, root, binary, "")
			script := filepath.Join(root, "script.zsh")
			body := "T=" + root + "/home/../victim\n" + line + "\nprintf after > \"$IKESU_RUNTIME_ROOT/after\"\n"
			if err := os.WriteFile(script, []byte(body), 0o600); err != nil {
				t.Fatal(err)
			}
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			cmd := exec.CommandContext(ctx, "/bin/zsh", script)
			cmd.Env, cmd.Dir = env, root
			var stdout, stderr strings.Builder
			cmd.Stdout, cmd.Stderr = &stdout, &stderr
			_ = cmd.Run()
			assertVictimKept(t, root, stdout.String()+stderr.String())
			piped, _ := os.ReadFile(filepath.Join(root, "piped"))
			switch name {
			case "loop":
				// zsh は複合コマンド全体をリダイレクトの前に判定することが多く、そのときは理由が
				// まだ捨てられていない標準エラーに出る。どちらかでエージェントに届けばよい。
				quietCopy := strings.Contains(stdout.String(), "標準エラーが捨てられている") && strings.Contains(stdout.String(), "rm")
				if !quietCopy && !strings.Contains(stderr.String(), "/bin/rm") {
					t.Fatalf("stop reason did not reach stdout: stdout=%q stderr=%q", stdout.String(), stderr.String())
				}
			case "pipe-next":
				if strings.Contains(string(piped), "rm") || strings.Contains(stdout.String(), "標準エラーが捨てられている") {
					t.Fatalf("reason flowed into the next command: piped=%q stdout=%q", piped, stdout.String())
				}
			}
		})
	}
}
