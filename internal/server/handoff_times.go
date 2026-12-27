package server

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"time"
)

// handoffTimes measures one live handoff. No pane is drawn and no key is
// handled while it runs, and it grows with the panes' history.
type handoffTimes struct {
	began, last time.Time
	record      handoffRecord
}

type handoffRecord struct {
	Time          string         `json:"time"`
	To            string         `json:"to,omitempty"`
	Panes         int            `json:"panes"`
	TerminalBytes int            `json:"terminal_bytes"`
	TotalMS       int64          `json:"total_ms"`
	Stages        []handoffStage `json:"stages"`
	Error         string         `json:"error,omitempty"`
}

type handoffStage struct {
	Name string `json:"name"`
	MS   int64  `json:"ms"`
}

func startHandoffTimes(to *string) *handoffTimes {
	now := time.Now()
	t := &handoffTimes{began: now, last: now, record: handoffRecord{Time: now.UTC().Format(time.RFC3339Nano)}}
	if to != nil {
		t.record.To = *to
	}
	return t
}

// done ends the stage that has run since the last call.
func (t *handoffTimes) done(stage string) {
	now := time.Now()
	t.record.Stages = append(t.record.Stages, handoffStage{stage, now.Sub(t.last).Milliseconds()})
	t.last = now
}

func (t *handoffTimes) finish(err error) {
	t.record.TotalMS = time.Since(t.began).Milliseconds()
	if err != nil {
		t.record.Error = err.Error()
	}
}

const (
	handoffTimesDir   = "live-handoffs"
	handoffTimesLimit = 100
	handoffTimesWait  = 200 * time.Millisecond
	handoffTimesName  = "20060102T150405.000000000Z.json"
)

// saveHandoffTimes keeps the record next to the newest ones in dir. A slow disk must not
// hold up the answer to the handoff or the panes, so a record that takes too
// long is left to finish, or to be lost at the exit. While one is stuck no
// other is written.
func (s *Server) saveHandoffTimes(t *handoffTimes) {
	if !s.savingHandoffTimes.CompareAndSwap(false, true) {
		return
	}
	saved := make(chan struct{})
	go func() {
		defer close(saved)
		defer s.savingHandoffTimes.Store(false)
		if err := t.write(filepath.Join(s.dir, handoffTimesDir)); err != nil {
			fmt.Fprintln(os.Stderr, "ikesu handoff times:", err)
		}
	}()
	select {
	case <-saved:
	case <-time.After(handoffTimesWait):
	}
}

// write gives every handoff its own file: the next server may write one while
// this server still does.
func (t *handoffTimes) write(dir string) error {
	data, err := json.Marshal(t.record)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	name := filepath.Join(dir, t.began.UTC().Format(handoffTimesName))
	if err := os.WriteFile(name, append(data, '\n'), 0o600); err != nil {
		return err
	}
	entries, err := os.ReadDir(dir) // by name, the oldest first
	if err != nil {
		return err
	}
	var names []string
	for _, entry := range entries {
		if _, err := time.Parse(handoffTimesName, entry.Name()); err == nil {
			names = append(names, entry.Name())
		}
	}
	for _, name := range names[:max(0, len(names)-handoffTimesLimit)] {
		if err := os.Remove(filepath.Join(dir, name)); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	return nil
}
