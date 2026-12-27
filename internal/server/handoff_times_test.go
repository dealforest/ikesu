package server

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

// readHandoffTimes waits for want records: a slow disk may still write one
// when the handoff has been answered.
func readHandoffTimes(t *testing.T, dir string, want int) (records []handoffRecord) {
	t.Helper()
	for until := time.Now().Add(5 * time.Second); ; time.Sleep(time.Millisecond) {
		records = nil
		names, err := filepath.Glob(filepath.Join(dir, handoffTimesDir, "*.json"))
		if err != nil {
			t.Fatal(err)
		}
		for _, name := range names {
			var record handoffRecord
			if data, err := os.ReadFile(name); err == nil && json.Unmarshal(data, &record) == nil {
				records = append(records, record)
			}
		}
		if len(records) == want && len(names) == want {
			return records
		}
		if time.Now().After(until) {
			t.Fatalf("%d of %d records", len(records), want)
		}
	}
}

func TestHandoffTimesKeepTheNewest(t *testing.T) {
	dir := t.TempDir()
	other := filepath.Join(dir, handoffTimesDir, "0-notes.txt")
	for i := range handoffTimesLimit + 5 {
		times := startHandoffTimes(nil)
		times.began = time.Date(2030, 1, 1, 0, 0, i, 0, time.UTC)
		times.record.Panes = i
		times.done("pack panes")
		times.finish(errors.New("refused"))
		if err := times.write(filepath.Join(dir, handoffTimesDir)); err != nil {
			t.Fatal(err)
		}
		if i == 0 {
			if err := os.WriteFile(other, nil, 0o600); err != nil {
				t.Fatal(err)
			}
		}
	}
	records := readHandoffTimes(t, dir, handoffTimesLimit)
	if records[0].Panes != 5 || records[len(records)-1].Panes != handoffTimesLimit+4 {
		t.Fatalf("panes %d to %d", records[0].Panes, records[len(records)-1].Panes)
	}
	if r := records[0]; r.Time == "" || r.Error != "refused" || len(r.Stages) != 1 || r.Stages[0].Name != "pack panes" {
		t.Errorf("record %+v", r)
	}
	if _, err := os.Stat(other); err != nil {
		t.Errorf("removed a file of someone else: %v", err)
	}
	names, err := filepath.Glob(filepath.Join(dir, handoffTimesDir, "*.json"))
	if err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(names[0]); err != nil || info.Mode().Perm() != 0o600 {
		t.Errorf("mode of a record: %v, %v", info, err)
	}
}

// A record that cannot be written at once must not hold up the handoff, and
// the ones after it must not pile up behind it.
func TestHandoffTimesDoNotWaitForASlowDisk(t *testing.T) {
	s := &Server{dir: t.TempDir()}
	stuck := startHandoffTimes(nil)
	dir := filepath.Join(s.dir, handoffTimesDir)
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	name := filepath.Join(dir, stuck.began.UTC().Format(handoffTimesName))
	if err := syscall.Mkfifo(name, 0o600); err != nil { // opening it waits for a reader
		t.Fatal(err)
	}
	returned := make(chan struct{})
	go func() {
		s.saveHandoffTimes(stuck)
		s.saveHandoffTimes(startHandoffTimes(nil))
		close(returned)
	}()
	select {
	case <-returned:
	case <-time.After(3 * time.Second):
		t.Error("the handoff waited for its record")
	}
	reader, err := os.OpenFile(name, os.O_RDONLY, 0) // lets the write go on, also after a failure
	if err != nil {
		t.Fatal(err)
	}
	var record handoffRecord
	if err := json.NewDecoder(reader).Decode(&record); err != nil || record.Time != stuck.record.Time {
		t.Errorf("the late record: %+v, %v", record, err)
	}
	reader.Close()
	<-returned
	for until := time.Now().Add(5 * time.Second); s.savingHandoffTimes.Load(); time.Sleep(time.Millisecond) {
		if time.Now().After(until) {
			t.Fatal("the late record did not finish")
		}
	}
	if names, err := filepath.Glob(filepath.Join(dir, "*.json")); err != nil || len(names) != 1 {
		t.Errorf("%d records behind the late one, %v", len(names)-1, err)
	}
	s.saveHandoffTimes(startHandoffTimes(nil))
	if names, err := filepath.Glob(filepath.Join(dir, "*.json")); err != nil || len(names) != 2 {
		t.Errorf("%d records after the disk recovered, %v", len(names), err)
	}
}
