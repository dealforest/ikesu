package e2e

import (
	"encoding/base64"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// processEnvironment is what other processes of the user can read of pid.
func processEnvironment(t *testing.T, pid int) string {
	t.Helper()
	if data, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/environ"); err == nil {
		return string(data)
	}
	out, err := exec.Command("ps", "-Eww", "-o", "command=", "-p", strconv.Itoa(pid)).Output()
	if err != nil {
		t.Fatalf("read the client's environment: %v", err)
	}
	return string(out)
}

// A server replaced in the middle of a paste: the client upgrades only after
// the paste ended, delivers it once, and shows it to nobody. It takes over
// five seconds because it builds the next version and waits out the client's
// retries.
func TestUpgradeDuringAPasteKeepsItPrivate(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	current := strings.TrimPrefix(strings.TrimSpace(upgradeCommand(t, nil, binPath, "--version")), "ikesu ")
	next := buildUpgradeFixture(t, "cmd/ikesu/main.go",
		fmt.Sprintf("const version = %q", current), fmt.Sprintf("const version = %q", current+"1"))
	s := startEnv(t, nil)
	s.waitFor("shell", 5*time.Second, func(text string) bool { return strings.Contains(text, "❯") })
	typed := filepath.Join(t.TempDir(), "typed")
	s.send("stty raw -echo; cat > '" + typed + "'\r")
	waitForSpaceGrantState(t, "the program in the pane", func() bool { _, err := os.Stat(typed); return err == nil })

	const first, second = "example-first-half ", "example-second-half"
	encoded := strings.TrimRight(base64.StdEncoding.EncodeToString([]byte("\x1b[200~"+first)), "=")
	check := func(when string) (upgraded bool) {
		t.Helper()
		environment := processEnvironment(t, s.cmd.Process.Pid)
		if strings.Contains(environment, encoded[:len(encoded)-1]) || strings.Contains(environment, "example-") {
			t.Fatalf("%s, the paste is in the client's environment", when)
		}
		return strings.Contains(environment, "IKESU_CLIENT_UPGRADE")
	}
	s.send("\x1b[200~" + first)
	if out, err := s.cli("server", "live-handoff", "--import-exe", next); err != nil {
		t.Fatalf("handoff: %v %s", err, out)
	}
	for until := time.Now().Add(2 * time.Second); time.Now().Before(until); {
		s.pump(time.Now().Add(50 * time.Millisecond))
		if check("during the paste") {
			t.Fatal("the client upgraded in the middle of the paste")
		}
	}
	s.send(second + "\x1b[201~")
	deadline := time.Now().Add(10 * time.Second)
	for !check("after the paste") {
		if time.Now().After(deadline) {
			t.Fatal("the client never upgraded after the paste")
		}
		s.pump(time.Now().Add(50 * time.Millisecond))
	}
	s.pump(time.Now().Add(500 * time.Millisecond))
	if got, err := os.ReadFile(typed); err != nil || string(got) != first+second {
		t.Fatalf("the program got %q, %v", got, err)
	}
	logs, err := filepath.Glob(filepath.Join(s.stateDir, s.name, "*.log"))
	if err != nil {
		t.Fatal(err)
	}
	for _, path := range logs {
		if data, err := os.ReadFile(path); err != nil || strings.Contains(string(data), "example-") || strings.Contains(string(data), encoded[:len(encoded)-1]) {
			t.Fatalf("%s has the paste, or cannot be read: %v", filepath.Base(path), err)
		}
	}
}

// A paste whose end never comes is over after five seconds without input. An
// upgrade that keeps asking must not keep it, or itself, waiting forever. The
// test waits out those five seconds.
func TestUpgradeAfterAPasteWithoutAnEnd(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	current := strings.TrimPrefix(strings.TrimSpace(upgradeCommand(t, nil, binPath, "--version")), "ikesu ")
	next := buildUpgradeFixture(t, "cmd/ikesu/main.go",
		fmt.Sprintf("const version = %q", current), fmt.Sprintf("const version = %q", current+"1"))
	s := startEnv(t, nil)
	s.waitFor("shell", 5*time.Second, func(text string) bool { return strings.Contains(text, "❯") })
	typed := filepath.Join(t.TempDir(), "typed")
	s.send("stty raw -echo; cat > '" + typed + "'\r")
	waitForSpaceGrantState(t, "the program in the pane", func() bool { _, err := os.Stat(typed); return err == nil })
	s.send("\x1b[200~example-unfinished")
	if out, err := s.cli("server", "live-handoff", "--import-exe", next); err != nil {
		t.Fatalf("handoff: %v %s", err, out)
	}
	deadline := time.Now().Add(12 * time.Second)
	for !strings.Contains(processEnvironment(t, s.cmd.Process.Pid), "IKESU_CLIENT_UPGRADE") {
		if time.Now().After(deadline) {
			t.Fatal("the client never upgraded")
		}
		s.pump(time.Now().Add(100 * time.Millisecond))
	}
	if got, err := os.ReadFile(typed); err != nil || string(got) != "example-unfinished" {
		t.Fatalf("the program got %q, %v", got, err)
	}
}
