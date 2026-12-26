package e2e

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// Keys typed while the server is replaced twice in a row reach the program in
// the pane, each once and in order, whether the client already knew of the
// replacement or not.
func TestLiveHandoffKeepsKeysTypedMeanwhile(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	typeThroughHandoffs(t, 1, binPath, binPath)
}

// With as many panes as in daily use the replacement takes more than a second.
func TestLiveHandoffOfFortyPanesKeepsKeysTypedMeanwhile(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	typeThroughHandoffs(t, 40, binPath)
}

// The next version also restarts the client, which hands its keys over.
func TestUpgradeKeepsKeysTypedMeanwhile(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	current := strings.TrimPrefix(strings.TrimSpace(upgradeCommand(t, nil, binPath, "--version")), "ikesu ")
	typeThroughHandoffs(t, 1, buildUpgradeFixture(t, "cmd/ikesu/main.go",
		fmt.Sprintf("const version = %q", current), fmt.Sprintf("const version = %q", current+"1")))
}

// typeThroughHandoffs takes about seven seconds: the typing goes on for a second
// after two real handoffs, or after a build of the next version, a handoff and a
// client restart.
func typeThroughHandoffs(t *testing.T, panes int, servers ...string) {
	t.Helper()
	s := startEnv(t, nil)
	s.waitFor("shell", 5*time.Second, func(text string) bool { return strings.Contains(text, "❯") })
	typed := filepath.Join(t.TempDir(), "typed")
	s.send("stty raw -echo; cat > '" + typed + "'\r")
	waitForSpaceGrantState(t, "the program in the pane", func() bool { _, err := os.Stat(typed); return err == nil })
	for range panes - 1 {
		if out, err := s.cli("tab", "create", "--workspace", "s1", "--no-focus"); err != nil {
			t.Fatalf("%v %s", err, out)
		}
		s.pump(time.Now().Add(time.Millisecond))
	}

	done := make(chan string, 1)
	go func() {
		for _, server := range servers {
			if out, err := s.cli("server", "live-handoff", "--import-exe", server); err != nil {
				done <- fmt.Sprintf("%v %s", err, out)
				return
			}
		}
		done <- ""
	}()
	var want strings.Builder
	after := -1
	for n := 0; after != 0; n++ {
		key := fmt.Sprintf("%05d,", n)
		want.WriteString(key)
		s.send(key)
		select {
		case failure := <-done:
			if failure != "" {
				t.Fatalf("handoff: %s", failure)
			}
			after = 300 // keep typing past the moment the client learns of it
		default:
			if after > 0 {
				after--
			}
		}
		s.pump(time.Now().Add(3 * time.Millisecond))
	}
	deadline := time.Now().Add(5 * time.Second)
	for {
		got, err := os.ReadFile(typed)
		if err == nil && string(got) == want.String() {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("%s", typingDifference(want.String(), string(got)))
		}
		s.pump(time.Now().Add(20 * time.Millisecond))
	}
}

// typingDifference names the keys that are missing, repeated or out of order.
func typingDifference(want, got string) string {
	seen := map[string]int{}
	order, last := 0, ""
	for _, key := range strings.Split(strings.TrimSuffix(got, ","), ",") {
		seen[key]++
		if key < last {
			order++
		}
		last = key
	}
	var missing, repeated []string
	all := strings.Split(strings.TrimSuffix(want, ","), ",")
	for _, key := range all {
		switch {
		case seen[key] == 0:
			missing = append(missing, key)
		case seen[key] > 1:
			repeated = append(repeated, key)
		}
	}
	return fmt.Sprintf("typed %d keys: missing %d %v, repeated %d %v, out of order %d", len(all), len(missing), missing, len(repeated), repeated, order)
}

// The pane is closed before the display is back: the keys typed for the pane on
// its screen do not reach the pane that gets the focus, and the display says so.
func TestLiveHandoffDropsKeysOfAClosedPane(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	s := startEnv(t, nil)
	s.waitFor("shell", 5*time.Second, func(text string) bool { return strings.Contains(text, "❯") })
	first, second := recordTwoPanes(t, s)
	s.send("on-the-screen,")
	waitForSpaceGrantState(t, "typing in the second pane", func() bool { return second() == "on-the-screen," })

	done := make(chan string, 1)
	go func() {
		for _, args := range [][]string{{"server", "live-handoff", "--import-exe", binPath}, {"pane", "close", "p2"}} {
			if out, err := s.cli(args...); err != nil {
				done <- fmt.Sprintf("%v: %v %s", args, err, out)
				return
			}
		}
		done <- ""
	}()
	var typed strings.Builder
	for n, going := 0, true; going; n++ {
		key := fmt.Sprintf("%05d,", n)
		typed.WriteString(key)
		s.send(key)
		select {
		case failure := <-done:
			if failure != "" {
				t.Fatal(failure)
			}
			going = false
		default:
		}
		s.pump(time.Now().Add(3 * time.Millisecond))
	}
	s.waitFor("the notice", 10*time.Second, func(text string) bool { return strings.Contains(text, "サーバーの入れ替え中") })
	s.send("after")
	waitForSpaceGrantState(t, "typing in the focused pane", func() bool { return strings.HasSuffix(first(), "after") })
	if got := first(); got != "after" {
		t.Fatalf("the pane that got the focus also got %q", got)
	}
	if got := strings.TrimPrefix(second(), "on-the-screen,"); !strings.HasPrefix(typed.String(), got) || got == typed.String() {
		t.Fatalf("the closed pane got %q of %q", got, typed.String())
	}
}

// recordTwoPanes returns what each of two panes side by side received. The
// right one has the focus.
func recordTwoPanes(t *testing.T, s *session) (left, right func() string) {
	t.Helper()
	record := func(name string) func() string {
		file := filepath.Join(t.TempDir(), name)
		s.send("stty raw -echo; cat > '" + file + "'\r")
		waitForSpaceGrantState(t, "the program in the pane", func() bool { _, err := os.Stat(file); return err == nil })
		return func() string {
			data, err := os.ReadFile(file)
			if err != nil {
				t.Fatal(err)
			}
			return string(data)
		}
	}
	left = record("left")
	if out, err := s.cli("pane", "split", "p1", "--direction", "right", "--focus"); err != nil {
		t.Fatalf("%v %s", err, out)
	}
	s.waitFor("second shell", 5*time.Second, func(text string) bool { return strings.Contains(text, "❯") })
	return left, record("right")
}

// The focus moves between two panes while the user types, right up to the
// upgrade and again after it: every key is in the pane it was typed for, once.
func TestUpgradeKeepsKeysInTheirPanes(t *testing.T) {
	if runIsolatedParallel(t) {
		return
	}
	current := strings.TrimPrefix(strings.TrimSpace(upgradeCommand(t, nil, binPath, "--version")), "ikesu ")
	next := buildUpgradeFixture(t, "cmd/ikesu/main.go",
		fmt.Sprintf("const version = %q", current), fmt.Sprintf("const version = %q", current+"1"))
	s := startEnv(t, nil)
	s.waitFor("shell", 5*time.Second, func(text string) bool { return strings.Contains(text, "❯") })
	left, right := recordTwoPanes(t, s)
	got := map[bool]func() string{false: left, true: right}
	want, onRight, n := map[bool]string{}, true, 0
	typeKey := func() {
		key := fmt.Sprintf("%05d,", n)
		n++
		want[onRight] += key
		s.send(key)
		s.pump(time.Now().Add(3 * time.Millisecond))
	}
	move := func() {
		if onRight = !onRight; onRight {
			s.send("\x02l")
		} else {
			s.send("\x02h")
		}
		s.pump(time.Now().Add(80 * time.Millisecond)) // the new focus is on the screen
		for range 8 {
			typeKey()
		}
	}
	for range 5 + os.Getpid()%2 { // the upgrade finds the focus left or right
		move()
	}
	done := make(chan error, 1)
	go func() {
		out, err := s.cli("server", "live-handoff", "--import-exe", next)
		if err != nil {
			err = fmt.Errorf("%w %s", err, out)
		}
		done <- err
	}()
	for start := time.Now(); !strings.Contains(processEnvironment(t, s.cmd.Process.Pid), "IKESU_CLIENT_UPGRADE"); {
		if time.Since(start) > 15*time.Second {
			t.Fatal("the client never upgraded")
		}
		for range 5 {
			typeKey()
		}
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	for range 100 {
		typeKey()
	}
	for range 4 {
		move()
	}
	for deadline := time.Now().Add(5 * time.Second); left() != want[false] || right() != want[true]; {
		if time.Now().After(deadline) {
			t.Fatalf("left %s\nright %s", typingDifference(want[false], got[false]()), typingDifference(want[true], got[true]()))
		}
		s.pump(time.Now().Add(20 * time.Millisecond))
	}
}
