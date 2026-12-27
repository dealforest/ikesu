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

	got, want := OpenJSONLFiles(cmd.Process.Pid), lsofJSONLFiles(t, cmd.Process.Pid)
	slices.Sort(got)
	slices.Sort(want)
	if len(want) < 3 || !slices.Equal(got, want) {
		t.Fatalf("got %q, lsof %q", got, want)
	}
}

func TestOpenJSONLFilesOfAnEndedProcess(t *testing.T) {
	t.Parallel()
	cmd := holdOpen(t, createFile(t, filepath.Join(t.TempDir(), "a.jsonl")))
	pid := cmd.Process.Pid
	fds, err := vnodeFDs(pid)
	if err != nil || len(OpenJSONLFiles(pid)) != 1 {
		t.Fatal(fds, err)
	}
	if err := cmd.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	_ = cmd.Wait()
	if got := OpenJSONLFiles(pid); got != nil {
		t.Fatalf("got %q", got)
	}
	// It ended after its descriptors were listed.
	if got := jsonlPaths(fds, func(fd int32) (string, error) { return vnodeFDPath(pid, fd) }); got != nil {
		t.Fatalf("got %q", got)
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
	if got := OpenJSONLFiles(1); got != nil {
		t.Fatalf("got %q", got)
	}
}

func TestJSONLPathsNeedsEveryFile(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct {
		err  error
		want int
	}{{unix.EBADF, 2}, {unix.ENOENT, 2}, {unix.EPERM, 0}, {unix.ESRCH, 0}, {unix.EIO, 0}} {
		got := jsonlPaths([]int32{3, 4, 5}, func(fd int32) (string, error) {
			if fd == 4 {
				return "", tc.err
			}
			return fmt.Sprintf("/%d.jsonl", fd), nil
		})
		if len(got) != tc.want {
			t.Errorf("%v: got %q, want %d", tc.err, got, tc.want)
		}
	}
}
