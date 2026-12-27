package server

import (
	"bytes"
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
	handoffTimesFile  = "live-handoffs.log"
	handoffTimesLimit = 100
	handoffTimesWait  = 200 * time.Millisecond
)

// save adds the record to the newest ones in dir, one JSON object per line. A
// slow disk must not hold up the answer to the handoff or the panes, so a
// record that takes too long is left to finish, or to be lost at the exit.
func (t *handoffTimes) save(dir string) {
	saved := make(chan struct{})
	go func() {
		defer close(saved)
		if err := t.write(filepath.Join(dir, handoffTimesFile)); err != nil {
			fmt.Fprintln(os.Stderr, "ikesu handoff times:", err)
		}
	}()
	select {
	case <-saved:
	case <-time.After(handoffTimesWait):
	}
}

func (t *handoffTimes) write(path string) error {
	line, err := json.Marshal(t.record)
	if err != nil {
		return err
	}
	old, err := os.ReadFile(path)
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	lines := bytes.SplitAfter(old, []byte("\n"))
	if extra := len(lines) - handoffTimesLimit; extra > 0 { // the last element is empty
		lines = lines[extra:]
	}
	data := append(append(bytes.Join(lines, nil), line...), '\n')
	next := path + ".new"
	if err := os.WriteFile(next, data, 0o600); err != nil {
		return err
	}
	return os.Rename(next, path)
}
