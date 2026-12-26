package client

import (
	"context"
	"errors"
	"os"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/kazuph/ikesu/internal/input"
)

// interruptPolls ends every poll after a few milliseconds, as signals do.
func interruptPolls(t *testing.T) {
	t.Helper()
	pollInput = func(fds []unix.PollFd, limitMs int) (int, error) {
		const every = 4
		if limitMs >= 0 && limitMs <= every {
			return unix.Poll(fds, limitMs)
		}
		if n, err := unix.Poll(fds, every); n != 0 || err != nil {
			return n, err
		}
		return 0, unix.EINTR
	}
	t.Cleanup(func() { pollInput = unix.Poll })
}

// Escape alone is a key once nothing follows it for a moment, however often the
// wait is interrupted.
func TestInterruptedWaitStillEnds(t *testing.T) {
	interruptPolls(t)
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	defer w.Close()
	events, stop, err := readMachineInputWithState(r, context.Background(), &machineInputState{framer: input.Framer{EscapeWaitMs: 40}})
	if err != nil {
		t.Fatal(err)
	}
	defer stop()
	start := time.Now()
	if _, err := w.WriteString("\x1b"); err != nil {
		t.Fatal(err)
	}
	select {
	case event := <-events:
		if took := time.Since(start); event.Kind != input.KindKey || took < 39*time.Millisecond {
			t.Fatalf("got %+v after %v", event, took)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("the wait starts anew after every interrupt")
	}
}

// Only what arrives starts the wait anew.
func TestIdleWaitCountsFromTheLastInput(t *testing.T) {
	interruptPolls(t)
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	defer w.Close()
	fds := []unix.PollFd{{Fd: int32(r.Fd()), Events: unix.POLLIN}}
	var wait idleWait
	idle := func() time.Duration {
		for start := time.Now(); ; {
			n, err := wait.poll(fds, 60)
			if errors.Is(err, unix.EINTR) {
				if time.Since(start) > 3*time.Second {
					t.Fatal("the wait never ends")
				}
				continue
			}
			if err != nil {
				t.Fatal(err)
			}
			if n != 0 {
				if _, err := r.Read(make([]byte, 1)); err != nil {
					t.Fatal(err)
				}
				start = time.Now()
				continue
			}
			return time.Since(start)
		}
	}
	time.AfterFunc(40*time.Millisecond, func() { _, _ = w.WriteString("x") })
	for range 2 { // the second wait does not count the first one
		if took := idle(); took < 59*time.Millisecond {
			t.Fatalf("gave up %v after the last input", took)
		}
	}
	fds[0].Revents = 0
	if _, err := wait.poll(fds, -1); !errors.Is(err, unix.EINTR) {
		t.Fatalf("a wait without a limit ends by itself: %v", err)
	}
}
