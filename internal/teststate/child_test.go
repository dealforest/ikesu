package teststate

import (
	"bufio"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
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
		time.Sleep(time.Minute) // it is killed long before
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
		pid, convErr := strconv.Atoi(said[0])
		if convErr != nil {
			t.Fatal(convErr)
		}
		if err := syscall.Kill(pid, syscall.SIGKILL); err != nil {
			t.Error(err)
		}
		if err := errors.Join(os.RemoveAll(root), os.RemoveAll(said[2])); err != nil {
			t.Error(err)
		}
	}
}
