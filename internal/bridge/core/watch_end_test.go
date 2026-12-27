package core

import (
	"bufio"
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// A watch gets the time to end its SSH connections, but not for ever.
func TestWatchIsAskedToEndFirst(t *testing.T) {
	t.Parallel()
	for _, tc := range []struct{ name, onTerm string }{
		{"it ends", "exit 0"},
		{"it does not end", ":"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			dir := t.TempDir()
			bin, asked := filepath.Join(dir, "ikesu"), filepath.Join(dir, "asked")
			script := "#!/bin/sh\ntrap 'echo > \"" + asked + "\"; " + tc.onTerm + "' TERM\necho '{\"event\":\"machine_up\"}'\nwhile :; do sleep 0.05; done\n"
			if err := os.WriteFile(bin, []byte(script), 0o700); err != nil {
				t.Fatal(err)
			}
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			ended := make(chan struct{})
			go func() {
				defer close(ended)
				WatchStream(ctx, bin, nil, func(WatchEvent) { cancel() })
			}()
			select {
			case <-ended:
			case <-time.After(watchEndWait + 10*time.Second):
				t.Fatal("the watch was not ended")
			}
			if _, err := os.Stat(asked); err != nil {
				t.Fatalf("the watch was killed without being asked: %v", err)
			}
		})
	}
}

// A line too long to read ends the watch, although it goes on writing.
func TestWatchThatCannotBeReadIsEnded(t *testing.T) {
	t.Parallel()
	bin := filepath.Join(t.TempDir(), "ikesu")
	if err := os.WriteFile(bin, []byte("#!/bin/sh\nexec tr '\\0' x </dev/zero\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	ended := make(chan error, 1)
	go func() { ended <- watchOnce(t.Context(), bin, func(string) {}, func(WatchEvent) {}) }()
	select {
	case err := <-ended:
		if !errors.Is(err, bufio.ErrTooLong) {
			t.Fatal(err)
		}
	case <-time.After(watchEndWait + 20*time.Second):
		t.Fatal("the watch was not ended")
	}
}
