//go:build darwin

package platform

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

// lsofJSONLFiles is how OpenJSONLFiles found the files before it asked the kernel.
func lsofJSONLFiles(t *testing.T, pid int) []string {
	t.Helper()
	output, err := exec.Command("/usr/sbin/lsof", "-a", "-p", strconv.Itoa(pid), "-Fn").Output()
	if err != nil {
		t.Fatal(err)
	}
	var paths []string
	for _, line := range strings.Split(string(output), "\n") {
		if strings.HasPrefix(line, "n") && strings.HasSuffix(line, ".jsonl") {
			paths = append(paths, line[1:])
		}
	}
	return paths
}

// holdOpen starts a process that has files open until the test ends.
func holdOpen(t *testing.T, files ...*os.File) *exec.Cmd {
	t.Helper()
	cmd := exec.Command("/bin/sleep", "60")
	cmd.ExtraFiles = files
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
	})
	return cmd
}

func createFile(t *testing.T, path string) *os.File {
	t.Helper()
	file, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = file.Close() })
	return file
}

func TestOpenJSONLFilesMatchesLsof(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	removed := createFile(t, filepath.Join(dir, "removed.jsonl"))
	files := []*os.File{createFile(t, filepath.Join(dir, "a.jsonl")), createFile(t, filepath.Join(dir, "with space.jsonl")),
		createFile(t, filepath.Join(dir, "notes.txt")), removed}
	// More descriptors than one listing asks for at first, and fewer than the 256 a
	// shell may allow.
	many := createFile(t, filepath.Join(dir, "many.log"))
	for range 100 {
		files = append(files, many)
	}
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	defer writer.Close()
	files = append(files, reader, createFile(t, filepath.Join(dir, "last.jsonl")))
	cmd := holdOpen(t, files...)
	if err := os.Remove(removed.Name()); err != nil {
		t.Fatal(err)
	}

	sameAsLsof(t, cmd.Process.Pid, 3)
}

func sameAsLsof(t *testing.T, pid, atLeast int) {
	t.Helper()
	got, ok := OpenJSONLFiles(pid)
	want := lsofJSONLFiles(t, pid)
	slices.Sort(got)
	slices.Sort(want)
	want = slices.Compact(want)
	if !ok || len(want) < atLeast || !slices.Equal(got, want) {
		t.Fatalf("got %q %v, lsof %q", got, ok, want)
	}
}

// A file stays mapped after its descriptor is closed.
func TestMappedJSONLFilesMatchLsof(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mapped.jsonl")
	if err := os.WriteFile(path, []byte("{}\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	file, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	data, err := unix.Mmap(int(file.Fd()), 0, 3, unix.PROT_READ, unix.MAP_SHARED)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = unix.Munmap(data) }()
	if err := file.Close(); err != nil {
		t.Fatal(err)
	}
	sameAsLsof(t, os.Getpid(), 1)
}

func TestOpenJSONLFilesOfAnEndedProcess(t *testing.T) {
	t.Parallel()
	cmd := holdOpen(t, createFile(t, filepath.Join(t.TempDir(), "a.jsonl")))
	pid := cmd.Process.Pid
	if got, ok := OpenJSONLFiles(pid); !ok || len(got) != 1 {
		t.Fatal(got, ok)
	}
	fds, err := vnodeFDs(pid)
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	_ = cmd.Wait()
	if got, ok := OpenJSONLFiles(pid); !ok || got != nil {
		t.Fatalf("got %q %v", got, ok)
	}
	for _, fd := range fds { // it ended after they were listed
		if path, err := vnodeFDPath(pid, fd); !errors.Is(err, unix.ESRCH) {
			t.Fatalf("%q %v", path, err)
		}
	}
	if paths, err := mappedFiles(pid); !errors.Is(err, unix.ESRCH) {
		t.Fatalf("%q %v", paths, err)
	}
}

func TestOpenJSONLFilesWithoutPermission(t *testing.T) {
	t.Parallel()
	if os.Geteuid() == 0 {
		t.Skip("root may read every process")
	}
	if _, err := vnodeFDs(1); !errors.Is(err, unix.EPERM) {
		t.Fatal(err)
	}
	if got, ok := OpenJSONLFiles(1); ok || got != nil {
		t.Fatalf("got %q %v", got, ok)
	}
}

func TestJSONLFilesAreCertainOrUnknown(t *testing.T) {
	t.Parallel()
	const pid = 100
	steady := func() openFiles {
		return openFiles{
			identity: func(int) (string, bool) { return "first", true },
			fds:      func(int) ([]int32, error) { return []int32{3, 4, 5}, nil },
			path:     func(_ int, fd int32) (string, error) { return fmt.Sprintf("/%d.jsonl", fd), nil },
			mapped:   func(int) ([]string, error) { return []string{"/lib", "/5.jsonl"}, nil },
		}
	}
	failing := func(err error) func(*openFiles) {
		return func(ask *openFiles) {
			ask.path = func(_ int, fd int32) (string, error) {
				if fd == 4 {
					return "", err
				}
				return fmt.Sprintf("/%d.jsonl", fd), nil
			}
		}
	}
	// In each of the first n looks one of the files is another one.
	changing := func(n int) func(*openFiles) {
		return func(ask *openFiles) {
			look, fds := 0, ask.fds
			ask.fds = func(pid int) ([]int32, error) { look++; return fds(pid) }
			ask.path = func(_ int, fd int32) (string, error) {
				if fd == 4 && look <= n {
					return fmt.Sprintf("/4-%d.jsonl", look), nil
				}
				return fmt.Sprintf("/%d.jsonl", fd), nil
			}
		}
	}
	for _, tc := range []struct {
		name   string
		change func(*openFiles)
		want   int
		known  bool
	}{
		{"steady", func(*openFiles) {}, 3, true},
		{"another one is mapped", func(ask *openFiles) {
			ask.mapped = func(int) ([]string, error) { return []string{"/closed.jsonl"}, nil }
		}, 4, true},
		{"one was closed", failing(unix.EBADF), 2, true},
		{"one was removed", failing(unix.ENOENT), 2, true},
		{"one may not be read", failing(unix.EPERM), 2, false},
		{"one cannot be read", failing(unix.EIO), 2, false},
		{"it ended", failing(unix.ESRCH), 0, true},
		{"the list may not be read", func(ask *openFiles) { ask.fds = func(int) ([]int32, error) { return nil, unix.EPERM } }, 1, false},
		{"its memory may not be read", func(ask *openFiles) { ask.mapped = func(int) ([]string, error) { return nil, unix.EPERM } }, 3, false},
		{"the files change for a while", changing(3), 3, true},
		{"the files change all the time", changing(1 << 30), 3, false},
		{"the pid is another process at every look", func(ask *openFiles) {
			n := 0
			ask.identity = func(int) (string, bool) { n++; return fmt.Sprint(n), true }
		}, 3, false},
		{"the pid becomes another process once", func(ask *openFiles) {
			n := 0
			ask.identity = func(int) (string, bool) {
				if n++; n == 1 {
					return "first", true
				}
				return "second", true
			}
		}, 3, false},
		{"its start cannot be read", func(ask *openFiles) { ask.identity = func(int) (string, bool) { return "", false } }, 3, false},
	} {
		ask := steady()
		tc.change(&ask)
		got, ok := jsonlFiles(pid, ask)
		if ok != tc.known || len(got) != tc.want {
			t.Errorf("%s: got %q %v, want %d %v", tc.name, got, ok, tc.want, tc.known)
		}
	}
}
