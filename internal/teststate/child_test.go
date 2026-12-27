package teststate

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// A test binary that a test starts and kills leaves its root to the first one.
func TestRootOfAKilledChildIsRemovedByTheParent(t *testing.T) {
	const child = "TESTSTATE_TEST_CHILD"
	if os.Getenv(child) != "" {
		fmt.Println("home " + os.Getenv("HOME") + " end")
		select {} // until it is killed
	}
	cmd := exec.Command(os.Args[0], "-test.run=^"+t.Name()+"$")
	cmd.Env = append(os.Environ(), child+"=1")
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	got := ""
	for buf := make([]byte, 256); !strings.Contains(got, " end"); {
		n, err := out.Read(buf)
		got += string(buf[:n])
		if err != nil {
			break
		}
	}
	_ = cmd.Process.Kill()
	_ = cmd.Wait()
	home := strings.TrimSuffix(strings.TrimPrefix(strings.TrimSpace(got), "home "), " end")
	if _, err := os.Stat(home); err != nil {
		t.Fatalf("the child said %q: %v", got, err)
	}
	if home == os.Getenv("HOME") || filepath.Dir(filepath.Dir(home)) != os.Getenv(childRoots) {
		t.Fatalf("the child used %s, outside of %s", home, os.Getenv(childRoots))
	}
}
