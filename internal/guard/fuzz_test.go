package guard

import (
	"fmt"
	"testing"
	"time"
)

// FuzzShellLine feeds arbitrary command lines to the guard's shell
// analysis. The guard sits in front of every command an agent runs, so a
// panic here is a crash of the guard, not a refusal. `go test` runs only the
// seeds; `go test -fuzz FuzzShellLine ./internal/guard` explores.
func FuzzShellLine(f *testing.F) {
	for _, seed := range []string{
		"ls -la",
		"cd /tmp && rm -rf ./build",
		"echo $(date) `whoami` ${HOME:-/}",
		"for f in *.go; do gofmt -l \"$f\"; done",
		"echo +(foo|bar) {a..z}",
		"FOO=1 BAR='x y' env | grep FOO",
		"curl -H 'Authorization: Bearer abc' https://user:pw@example.com",
		"cat <<EOF\nhi\nEOF",
		"trap 'echo bye' EXIT; eval \"$cmd\"",
		"arr=(1 2 3); echo ${arr[@]}",
	} {
		f.Add(seed)
	}
	f.Fuzz(func(t *testing.T, line string) {
		if len(line) > 512 {
			line = line[:512]
		}
		// A line that takes this long would stall the agent behind it.
		watchdog := time.AfterFunc(10*time.Second, func() { panic(fmt.Sprintf("slow line %q", line)) })
		defer watchdog.Stop()
		i := Input{Env: map[string]string{"PATH": "/usr/bin:/bin", "HOME": t.TempDir()}, Cwd: t.TempDir()}
		_, _ = LineInput(i, line)
		_ = i.redact(line)
		_ = CommandName(line)
		once := RedactSecrets(line)
		if twice := RedactSecrets(once); twice != once {
			t.Fatalf("RedactSecrets is not stable on %q:\nonce:  %q\ntwice: %q", line, once, twice)
		}
	})
}
