//go:build !windows
// +build !windows

package uv

import (
	"os"
	"testing"
	"time"
)

func TestReader(t *testing.T) {
	pr, pw, err := os.Pipe()
	if err != nil {
		t.Errorf("expected no error, but got %s", err)
	}
	defer pw.Close()
	defer pr.Close()

	pollReader, err := newPollReader(pr)
	if err != nil {
		t.Errorf("expected no error, but got %s", err)
	}

	// Nothing is written to the pipe yet, so the poll waits until it is canceled.
	// Only Poll is woken by a cancellation: a Read that already waits for data
	// is not, so this must poll first, whichever goroutine is quicker.
	type result struct {
		ready            bool
		n                int
		pollErr, readErr error
	}
	done := make(chan result, 1)
	go func() {
		var got result
		got.ready, got.pollErr = pollReader.Poll(-1)
		if got.pollErr != nil {
			got.n, got.readErr = pollReader.Read(make([]byte, 1))
		}
		done <- got
	}()

	if !pollReader.Cancel() {
		t.Errorf("expected cancellation to be success")
	}

	select {
	case got := <-done:
		if want := (result{pollErr: ErrCanceled, readErr: ErrCanceled}); got != want {
			t.Errorf("expected %+v but got %+v", want, got)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("expected cancellation to unblock the poll")
	}
	if err := pollReader.Close(); err != nil {
		t.Errorf("expected no error, but got %s", err)
	}

	// Test that read is still possible after cancellation.
	pollReader, err = newPollReader(pr)
	if err != nil {
		t.Errorf("expected no error, but got %s", err)
	}
	msg := "hello"
	n, err := pw.Write([]byte(msg))
	if n != 5 {
		t.Errorf("expected 5 bytes written but got %d", n)
	}
	if err != nil {
		t.Errorf("expected no error, but got %s", err)
	}
	p := make([]byte, 5)
	n, err = pollReader.Read(p)
	if n != 5 {
		t.Errorf("expected 5 bytes written but got %d", n)
	}
	if err != nil {
		t.Errorf("expected no error, but got %s", err)
	}
	if string(p[:n]) != msg[:n] {
		t.Errorf("expected to read %q but got %q", msg[:n], string(p[:n]))
	}
}
