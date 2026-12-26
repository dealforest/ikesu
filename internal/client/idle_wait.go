package client

import (
	"errors"
	"time"

	"golang.org/x/sys/unix"
)

var pollInput = unix.Poll // replaced by tests, which cannot aim a signal at one thread

// idleWait waits for input that may stop arriving. A signal, say of an ended
// child, ends a poll early: the next poll waits for the rest of the limit only,
// or half a paste would never be given up.
type idleWait struct{ since time.Time }

func (w *idleWait) poll(fds []unix.PollFd, limitMs int) (int, error) {
	if w.since.IsZero() {
		w.since = time.Now()
	}
	if limitMs > 0 {
		limitMs = max(0, limitMs-int(time.Since(w.since).Milliseconds()))
	}
	n, err := pollInput(fds, limitMs)
	if !errors.Is(err, unix.EINTR) {
		w.since = time.Time{}
	}
	return n, err
}
