package server

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/dispatch"
)

func TestUpgradeNoticesPersistAndQueueAcrossHandoff(t *testing.T) {
	old := newTestServer(t, "upgrade-notices")
	finished := time.Now().Add(-48 * time.Hour).UnixMilli()
	dir := t.TempDir()
	jobs := []dispatch.Job{
		{ID: "j2", LogPath: filepath.Join(dir, "two.log"), Completion: upgradeJobCompletion, FinishedMs: &finished},
		{ID: "j1", LogPath: filepath.Join(dir, "one.log"), Completion: upgradeJobCompletion, FinishedMs: &finished},
	}
	notified := func(job dispatch.Job) bool {
		t.Helper()
		_, err := os.Stat(job.LogPath + api.UpgradeNotifiedSuffix)
		if err != nil && !os.IsNotExist(err) {
			t.Fatal(err)
		}
		return err == nil
	}
	first := nextUpgradeNotice(jobs)
	if first == nil || first.ID != "j1" {
		t.Fatalf("late first notice: %+v", first)
	}
	old.deliverUpgradeNotice(first)
	if notified(*first) {
		t.Fatal("notification consumed with no client")
	}
	old.client = &clientConn{}
	old.deliverUpgradeNotice(first)
	state := old.app.HandoffState()
	if !notified(jobs[1]) || notified(jobs[0]) || state.UpgradeToast == nil ||
		!strings.Contains(state.UpgradeToast.Body, "j1") {
		t.Fatalf("first notice missing or second delivered early: %+v", state.UpgradeToast)
	}

	successor := newTestServer(t, "upgrade-successor")
	successor.client = &clientConn{}
	successor.app.RestoreHandoff(state)
	next := nextUpgradeNotice(jobs)
	if next == nil || next.ID != "j2" {
		t.Fatalf("completed notice rediscovered: %+v", next)
	}
	successor.deliverUpgradeNotice(next)
	restored := successor.app.HandoffState().UpgradeToast
	if notified(*next) || restored == nil || *restored != *state.UpgradeToast {
		t.Fatalf("handoff overwrote or recreated first notification: %+v", restored)
	}
	successor.app.DismissToast()
	successor.deliverUpgradeNotice(next)
	if !notified(*next) || nextUpgradeNotice(jobs) != nil {
		t.Fatal("pending notices were lost or repeated")
	}
}

func TestUpgradeNoticeUsesStructuredMachineResults(t *testing.T) {
	job := dispatch.Job{ID: "j7", LogPath: filepath.Join(t.TempDir(), "job.log")}
	report := api.UpgradeResult{Machines: []api.UpgradeMachineResult{
		{Machine: api.UpgradeMachine{Label: "Already done"}, Status: api.UpgradeSucceeded},
		{Machine: api.UpgradeMachine{Label: "First"}, Status: api.UpgradeFailed},
		{Machine: api.UpgradeMachine{Label: "Unconfirmed"}, Status: api.UpgradeUnknown},
		{Machine: api.UpgradeMachine{Label: "Second"}, Status: api.UpgradeUnstarted},
		{Machine: api.UpgradeMachine{Label: "Offline"}, Status: api.UpgradeUnreachable},
		{Machine: api.UpgradeMachine{Label: "Local"}, Status: api.UpgradeUnstarted},
	}}
	if err := writeJobRecord(job.LogPath+api.UpgradeResultSuffix, report); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(job.LogPath, []byte("[stdout] Machines not updated: wrong host\n"), 0600); err != nil {
		t.Fatal(err)
	}
	n := upgradeJobNotice(job)
	for _, text := range []string{"First (failed)", "Unconfirmed (unknown)", "Second (unstarted)", "Offline (unreachable)", "Local (unstarted)"} {
		if !strings.Contains(n.body, text) {
			t.Fatalf("missing %q in %+v", text, n)
		}
	}
	if strings.Contains(n.body, "wrong host") || strings.Contains(n.body, "Already done") {
		t.Fatal(n)
	}
}
