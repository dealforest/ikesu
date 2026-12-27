package filewatch

import (
	"os"
	"os/exec"
	"path/filepath"
	"sync"
	"testing"
	"time"
)

// Many runs at once: the status read for one event may already have the access
// time of the next one, whose own event then finds nothing changed.
func TestOverlappingRunsOfWatchedFileDoNotNotify(t *testing.T) {
	exe := filepath.Join(t.TempDir(), "tool")
	b, err := os.ReadFile("/usr/bin/true")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(exe, b, 0o700); err != nil {
		t.Fatal(err)
	}
	w := New(nil)
	defer w.Close()
	if !w.Update([]string{exe}) {
		t.Fatal("watch unavailable")
	}
	time.Sleep(100 * time.Millisecond) // let the registration settle
	before, atime := w.Revision(), atimeOf(t, exe)
	var runs sync.WaitGroup
	for range 6 {
		runs.Go(func() {
			for range 50 {
				if err := exec.Command(exe).Run(); err != nil {
					t.Error(err)
				}
			}
		})
	}
	runs.Wait()
	if atimeOf(t, exe).Equal(atime) {
		t.Skip("this filesystem does not update the access time on exec")
	}
	time.Sleep(200 * time.Millisecond)
	if got := w.Revision() - before; got != 0 {
		t.Fatalf("300 runs notified %d times; want 0", got)
	}
}
