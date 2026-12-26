package e2e

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// Keys typed while the client restarts itself for a new version all reach the
// pane. They are typed after the server's own replacement, and the program
// writes them back, so the server writes to the client as it leaves. Now and
// then the server holds a key until the client drew a frame.
func TestClientUpgradeKeepsKeysTypedMeanwhile(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	current := strings.TrimPrefix(strings.TrimSpace(upgradeCommand(t, nil, binPath, "--version")), "ikesu ")
	next := buildUpgradeFixture(t, "cmd/ikesu/main.go",
		fmt.Sprintf("const version = %q", current), fmt.Sprintf("const version = %q", current+"1"))
	s := startEnv(t, nil)
	s.waitFor("shell", 5*time.Second, func(text string) bool { return strings.Contains(text, "❯") })
	typed := filepath.Join(t.TempDir(), "typed")
	s.send("stty raw -echo; tee '" + typed + "'\r")
	waitForSpaceGrantState(t, "the program in the pane", func() bool { _, err := os.Stat(typed); return err == nil })
	if out, err := s.cli("server", "live-handoff", "--import-exe", next); err != nil {
		t.Fatalf("handoff: %v %s", err, out)
	}
	s.pump(time.Now().Add(100 * time.Millisecond)) // the client heard of the replacement
	var want strings.Builder
	upgraded := time.Time{}
	for n, start := 0, time.Now(); upgraded.IsZero() || time.Since(upgraded) < 300*time.Millisecond; n++ {
		if time.Since(start) > 15*time.Second {
			t.Fatal("the client never upgraded")
		}
		key := fmt.Sprintf("%05d,", n)
		want.WriteString(key)
		if n%7 == 0 {
			key = "\x1b[I" + key // the terminal gets the focus: the key waits for a frame
		}
		s.send(key)
		s.pump(time.Now().Add(3 * time.Millisecond))
		if upgraded.IsZero() && n%5 == 0 && strings.Contains(processEnvironment(t, s.cmd.Process.Pid), "IKESU_CLIENT_UPGRADE") {
			upgraded = time.Now()
		}
	}
	got := ""
	for deadline := time.Now().Add(5 * time.Second); got != want.String(); {
		data, err := os.ReadFile(typed)
		if got = string(data); err != nil || got != want.String() && time.Now().After(deadline) {
			missing := 0
			for _, key := range strings.SplitAfter(want.String(), ",") {
				if !strings.Contains(got, key) {
					missing++
				}
			}
			t.Fatalf("sent %d bytes, the pane got %d; %d keys missing, %v", want.Len(), len(got), missing, err)
		}
		s.pump(time.Now().Add(20 * time.Millisecond))
	}
}
