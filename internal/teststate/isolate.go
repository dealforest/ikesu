package teststate

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// childRoots names the folder for the roots of test binaries that a test starts.
// These are often killed before they can remove their root: the first one does it.
const childRoots = "TESTSTATE_CHILD_ROOTS"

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
	root, err := newRoot()
	if err != nil {
		fmt.Fprintln(os.Stderr, "ikesu test isolation:", err)
		return 1
	}
	if os.Getenv(childRoots) == "" {
		children := root + "c"
		if err := errors.Join(os.Mkdir(children, 0o700), os.Setenv(childRoots, children)); err != nil {
			fmt.Fprintln(os.Stderr, "ikesu test isolation:", err)
			return 1
		}
		defer func() { _ = os.RemoveAll(children) }() // a child may still write there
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

func newRoot() (string, error) {
	if parent := os.Getenv(childRoots); parent != "" {
		if root, err := os.MkdirTemp(parent, ""); err == nil {
			return root, nil
		} // the parent has ended
	}
	return os.MkdirTemp("/tmp", "ikesu-test-")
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
