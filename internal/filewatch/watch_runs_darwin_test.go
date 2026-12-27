package filewatch

import (
	"os"
	"os/exec"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// Each case is a row of events for one file: what changed since the one before,
// and whether the listeners hear of it.
func TestOnlyTheSecondEventOfOverlappingRunsIsDropped(t *testing.T) {
	type event struct {
		fflags uint32
		change func(*unix.Stat_t)
		notify bool
	}
	same := func(*unix.Stat_t) {}
	run := func(st *unix.Stat_t) { st.Atim.Nsec++ }
	chmod := func(st *unix.Stat_t) { st.Mode ^= 0o200; st.Ctim.Nsec++ }
	xattr := func(st *unix.Stat_t) { st.Ctim.Nsec++ }
	const attrib, write = unix.NOTE_ATTRIB, unix.NOTE_WRITE
	for name, events := range map[string][]event{
		"overlapping runs, then one more event": {{attrib, run, false}, {attrib, same, false}, {attrib, same, true}},
		"an event without a run before it":      {{attrib, same, true}},
		"a write after a run":                   {{attrib, run, false}, {write, same, true}, {attrib, same, true}},
		"a write in the event of a run":         {{attrib | write, run, true}, {attrib, same, true}},
		"a permission after a run":              {{attrib, run, false}, {attrib, chmod, true}, {attrib, same, true}},
		"an extended attribute after a run":     {{attrib, run, false}, {attrib, xattr, true}},
		"a permission with the next run":        {{attrib, run, false}, {attrib, func(st *unix.Stat_t) { run(st); chmod(st) }, true}},
	} {
		st := unix.Stat_t{Mode: 0o100700, Size: 10}
		st.Ctim, st.Atim = unix.Timespec{Sec: 100, Nsec: 5}, unix.Timespec{Sec: 100}
		file := &pathWatch{attr: st, attrOK: true}
		for i, e := range events {
			e.change(&st)
			if got := !file.onlyRan(e.fflags, st); got != e.notify {
				t.Errorf("%s: event %d notifies %t", name, i+1, got)
			}
		}
	}
}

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
