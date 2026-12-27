package server

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

func readHandoffTimes(t *testing.T, dir string) (records []handoffRecord) {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(dir, handoffTimesFile))
	if err != nil {
		t.Fatal(err)
	}
	for line := range bytes.Lines(data) {
		var record handoffRecord
		if err := json.Unmarshal(line, &record); err != nil {
			t.Fatalf("%s: %v", line, err)
		}
		records = append(records, record)
	}
	return records
}

func TestHandoffTimesKeepTheNewest(t *testing.T) {
	dir := t.TempDir()
	for i := range handoffTimesLimit + 5 {
		times := startHandoffTimes(nil)
		times.record.Panes = i
		times.done("pack panes")
		times.finish(errors.New("refused"))
		times.save(dir)
	}
	records := readHandoffTimes(t, dir)
	if len(records) != handoffTimesLimit || records[0].Panes != 5 || records[len(records)-1].Panes != handoffTimesLimit+4 {
		t.Fatalf("%d records, panes %d to %d", len(records), records[0].Panes, records[len(records)-1].Panes)
	}
	if r := records[0]; r.Time == "" || r.Error != "refused" || len(r.Stages) != 1 || r.Stages[0].Name != "pack panes" {
		t.Errorf("record %+v", r)
	}
	info, err := os.Stat(filepath.Join(dir, handoffTimesFile))
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Errorf("mode %v, %v", info.Mode(), err)
	}
}

// A record that cannot be written at once must not hold up the handoff.
func TestHandoffTimesDoNotWaitForASlowDisk(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, handoffTimesFile)
	if err := syscall.Mkfifo(path, 0o600); err != nil { // reading it waits for a writer
		t.Fatal(err)
	}
	began := time.Now()
	startHandoffTimes(nil).save(dir)
	if took := time.Since(began); took > 10*handoffTimesWait {
		t.Errorf("waited %v", took)
	}
	writer, err := os.OpenFile(path, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	writer.Close()
	for until := time.Now().Add(5 * time.Second); ; time.Sleep(time.Millisecond) {
		if info, err := os.Stat(path); err == nil && info.Mode().IsRegular() {
			return // finished later
		}
		if time.Now().After(until) {
			t.Fatal("the record was given up")
		}
	}
}
