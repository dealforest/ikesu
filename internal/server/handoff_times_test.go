package server

import (
	"bytes"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"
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
