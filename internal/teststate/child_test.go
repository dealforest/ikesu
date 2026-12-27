package teststate

import (
	"bufio"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
)

const (
	testRole = "TESTSTATE_TEST_ROLE"
	testKill = "TESTSTATE_TEST_KILL"
)

// startRole starts this test again in another test binary, and reads the line that
// it prints: the process, the home and the folder of the notes of the innermost one.
func startRole(t *testing.T, env ...string) (*exec.Cmd, []string) {
	t.Helper()
	cmd := exec.Command(os.Args[0], "-test.run=^"+t.Name()+"$")
	cmd.Env = append(os.Environ(), env...)
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	for lines := bufio.NewScanner(out); lines.Scan(); {
		if said := strings.Fields(lines.Text()); len(said) == 4 && said[0] == "innermost" {
			return cmd, said[1:]
		}
	}
	t.Fatal("the test binary did not tell its home")
	return nil, nil
}

// A first test binary starts another one and ends. If that one was killed, its
// root is gone too. If it still runs, it keeps its root.
func TestFirstBinaryRemovesTheRootsOfEndedChildren(t *testing.T) {
	switch os.Getenv(testRole) {
	case "child":
		fmt.Println("innermost", os.Getpid(), os.Getenv("HOME"), os.Getenv(childRoots))
		// Nobody reads the pipe after the first one: writing PASS to it would kill this one.
		null, err := os.OpenFile(os.DevNull, os.O_WRONLY, 0)
		if err != nil {
			t.Fatal(err)
		}
		os.Stdout = null
		// It is killed or told to end long before a minute.
		for deadline := time.Now().Add(time.Minute); time.Now().Before(deadline); time.Sleep(10 * time.Millisecond) {
			if _, err := os.Stat(filepath.Join(os.Getenv("HOME"), "end")); err == nil {
				return
			}
		}
		return
	case "first":
		cmd, said := startRole(t, testRole+"=child")
		switch os.Getenv(testKill) {
		case "wait":
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
		case "yes": // and nobody waits for its end
			_ = cmd.Process.Kill()
		}
		fmt.Println("innermost", said[0], said[1], said[2])
		return
	}
	for _, kill := range []string{"wait", "yes", ""} {
		first, said := startRole(t, testRole+"=first", testKill+"="+kill, childRoots+"=")
		if err := first.Wait(); err != nil {
			t.Fatalf("kill %q: %v", kill, err)
		}
		root := filepath.Dir(said[1])
		if !strings.HasPrefix(root, rootPrefix) || slices.Contains([]string{root, said[1]}, os.Getenv("HOME")) {
			t.Fatalf("kill %q: the child used %s", kill, said[1])
		}
		_, err := os.Stat(said[1])
		if kill != "" {
			if _, notes := os.Stat(said[2]); !os.IsNotExist(err) || !os.IsNotExist(notes) {
				t.Errorf("the root of a killed child is left: %v, its note: %v", err, notes)
			}
			continue
		}
		if err != nil {
			t.Errorf("a child that runs lost its home: %v", err)
		}
		// It ends after the first one, and leaves nothing.
		if err := os.WriteFile(filepath.Join(said[1], "end"), nil, 0o600); err != nil {
			t.Fatal(err)
		}
		gone := func(path string) bool {
			_, err := os.Stat(path)
			return os.IsNotExist(err)
		}
		for deadline := time.Now().Add(4 * time.Second); !gone(root) || !gone(said[2]); {
			if time.Now().After(deadline) {
				t.Fatalf("a child that ended last left its root (gone: %v) or the notes (gone: %v)", gone(root), gone(said[2]))
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
}

// A child starts and notes its root after the cleanup has listed the notes.
func TestCleanupLeavesTheNoteOfALateChild(t *testing.T) {
	children := filepath.Join(t.TempDir(), "c")
	if err := os.Mkdir(children, 0o700); err != nil {
		t.Fatal(err)
	}
	first := filepath.Join(children, firstRuns)
	if err := os.WriteFile(first, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	start := func() (*os.Process, string) {
		cmd := exec.Command("/bin/sleep", "60")
		if err := cmd.Start(); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() {
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
		})
		return cmd.Process, filepath.Join(children, strconv.Itoa(cmd.Process.Pid))
	}
	early, note := start()
	if err := os.WriteFile(note, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	_, late := start()
	cleaned := make(chan error, 1)
	go func() { cleaned <- removeChildRoots(children) }()
	for deadline := time.Now().Add(4 * time.Second); ; time.Sleep(time.Millisecond) {
		if _, err := os.Stat(first); os.IsNotExist(err) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the cleanup did not begin")
		}
	}
	time.Sleep(50 * time.Millisecond) // it lists the notes, and waits for the end of the early one
	if err := os.WriteFile(late, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := early.Kill(); err != nil {
		t.Fatal(err)
	}
	if err := <-cleaned; err != nil {
		t.Errorf("the cleanup failed: %v", err)
	}
	if _, err := os.Stat(late); err != nil {
		t.Errorf("the note of the late child is gone: %v", err)
	}
}
