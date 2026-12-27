package teststate

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// childRoots names the folder where the test binaries that a test starts note
// their root, in a file named by their process. They are often killed before they
// can remove it: the first one does it for those that have ended.
const childRoots = "TESTSTATE_CHILD_ROOTS"

// firstRuns is a file in that folder until the first test binary ends. After that,
// the last child that ends removes the folder.
const firstRuns = "first"

const rootPrefix = "/tmp/ikesu-test-"

// Run isolates defaults before any tests or their child processes execute.
// Short roots also keep macOS Unix socket paths within the OS limit.
func Run(run func() int) (code int) {
	// Nested integration builds must reuse the tool caches resolved before
	// HOME is isolated; otherwise every fixture rebuilds the whole program.
	output, err := exec.Command("go", "env", "-json", "GOCACHE", "GOMODCACHE", "GOPATH").Output()
	if err != nil {
		fmt.Fprintln(os.Stderr, "ikesu test Go environment:", err)
		return 1
	}
	var goEnvironment map[string]string
	if err := json.Unmarshal(output, &goEnvironment); err != nil {
		fmt.Fprintln(os.Stderr, "ikesu test Go environment:", err)
		return 1
	}
	for key, value := range goEnvironment {
		if err := os.Setenv(key, value); err != nil {
			fmt.Fprintln(os.Stderr, "ikesu test Go environment:", err)
			return 1
		}
	}
	root, err := os.MkdirTemp(filepath.Dir(rootPrefix), filepath.Base(rootPrefix))
	if err != nil {
		fmt.Fprintln(os.Stderr, "ikesu test isolation:", err)
		return 1
	}
	note := filepath.Join(os.Getenv(childRoots), strconv.Itoa(os.Getpid()))
	if os.Getenv(childRoots) == "" || os.WriteFile(note, []byte(root), 0o600) != nil {
		// This is the first one, or the first one has ended.
		children := root + "c"
		if err := errors.Join(os.Mkdir(children, 0o700), os.Setenv(childRoots, children),
			os.WriteFile(filepath.Join(children, firstRuns), nil, 0o600)); err != nil {
			fmt.Fprintln(os.Stderr, "ikesu test isolation:", err)
			return 1
		}
		defer func() {
			if err := removeChildRoots(children); err != nil {
				fmt.Fprintln(os.Stderr, "ikesu test cleanup:", err)
				code = 1
			}
		}()
	} else {
		defer func() { // after the root
			_ = os.Remove(note)
			_ = os.Remove(filepath.Dir(note)) // it stays while anything is in it
		}()
	}
	defer func() {
		if err := os.RemoveAll(root); err != nil {
			fmt.Fprintln(os.Stderr, "ikesu test cleanup:", err)
			code = 1
		}
	}()
	for _, entry := range os.Environ() {
		key, _, _ := strings.Cut(entry, "=")
		if strings.HasPrefix(key, "IKESU_") && !strings.HasPrefix(key, "IKESU_PERF_") || key == "IKESU" {
			if err := os.Unsetenv(key); err != nil {
				fmt.Fprintln(os.Stderr, "ikesu test isolation:", err)
				return 1
			}
		}
	}
	paths := map[string]string{
		"HOME": "home", "ZDOTDIR": "home", "IKESU_STATE_DIR": "state",
		"XDG_CONFIG_HOME": "config", "XDG_CONFIG_DIRS": "config",
		"XDG_DATA_HOME": "data", "XDG_DATA_DIRS": "data",
		"XDG_STATE_HOME": "xdg-state", "XDG_CACHE_HOME": "cache",
		"XDG_RUNTIME_DIR": "run",
	}
	for key, name := range paths {
		path := filepath.Join(root, name)
		if err := os.MkdirAll(path, 0700); err != nil {
			fmt.Fprintln(os.Stderr, "ikesu test isolation:", err)
			return 1
		}
		if err := os.Setenv(key, path); err != nil {
			fmt.Fprintln(os.Stderr, "ikesu test isolation:", err)
			return 1
		}
	}
	// Go may otherwise leave a telemetry sidecar writing into HOME after tests
	// finish. Keep HOME isolated and disable telemetry there before any fixture.
	if output, err := exec.Command("go", "telemetry", "off").CombinedOutput(); err != nil {
		fmt.Fprintf(os.Stderr, "ikesu test telemetry setup: %v: %s\n", err, output)
		return 1
	}
	return run()
}

// ended also takes note of the end of a child that nobody waited for.
func ended(pid int) bool {
	if got, err := syscall.Wait4(pid, nil, syscall.WNOHANG, nil); err == nil && got == pid {
		return true
	}
	return syscall.Kill(pid, 0) != nil
}

// removeChildRoots leaves the root of a child that still runs, and its note. A
// child may end meanwhile, and remove its note and the folder itself. Another one
// may start and note its root: the last one that ends removes the folder.
func removeChildRoots(children string) error {
	if err := os.Remove(filepath.Join(children, firstRuns)); err != nil {
		return err
	}
	notes, err := os.ReadDir(children)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	deadline := time.Now().Add(time.Second)
	for _, note := range notes {
		pid, err := strconv.Atoi(note.Name())
		if err != nil {
			return err
		}
		for !ended(pid) && time.Now().Before(deadline) { // it may just have been killed
			time.Sleep(10 * time.Millisecond)
		}
		if !ended(pid) {
			continue
		}
		path := filepath.Join(children, note.Name())
		root, err := os.ReadFile(path)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return err
		}
		if strings.HasPrefix(string(root), rootPrefix) { // else it ended while it wrote the note
			if err := os.RemoveAll(string(root)); err != nil {
				return err
			}
		}
		if err := os.Remove(path); err != nil {
			return err
		}
	}
	if err := os.Remove(children); err != nil && !errors.Is(err, os.ErrNotExist) && !errors.Is(err, syscall.ENOTEMPTY) {
		return err
	}
	return nil
}

func TempDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "ikesu-test-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := os.RemoveAll(dir); err != nil {
			t.Error(err)
		}
	})
	return dir
}
