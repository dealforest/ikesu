package server

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/dispatch"
)

const upgradeJobCompletion = api.UpgradeJobCompletion

func (s *Server) startUpgradeJob(id string, machines []api.UpgradeMachine) api.Response {
	if s.inputHandoffFrozen || s.closing.Load() != 0 {
		return api.Failure(id, api.ErrInvalidRequest, "server is handing off or shutting down")
	}
	if machines == nil {
		return api.Failure(id, api.ErrInvalidRequest, "confirmed machines are required")
	}
	confirmed, err := json.Marshal(machines)
	if err != nil {
		return api.Failure(id, api.ErrInvalidRequest, err.Error())
	}
	return s.runStartJob(id, api.RunStartParams{
		Label: api.UpgradeJobLabel,
		Argv:  []string{s.executable, "--session", s.session, "upgrade", "--all-machines", "--confirmed-machines", string(confirmed)},
	}, true, guardBridgeProcess{}, processIdentity{})
}

type upgradeNotice struct{ title, body, kind string }

func nextUpgradeNotice(jobs []dispatch.Job) *dispatch.Job {
	var next *dispatch.Job
	// CommandRows orders newest records first; break tied finish times by
	// submission order. Pending notices have no age limit.
	for i := len(jobs) - 1; i >= 0; i-- {
		job := &jobs[i]
		if job.Completion != upgradeJobCompletion || job.FinishedMs == nil || job.LogPath == "" {
			continue
		}
		if next != nil && *next.FinishedMs <= *job.FinishedMs {
			continue
		}
		if _, err := os.Stat(job.LogPath + api.UpgradeNotifiedSuffix); os.IsNotExist(err) {
			next = job
		}
	}
	return next
}

// Claim and publish on the app loop, where live-handoff cannot interleave.
// The active toast itself is transferred to the successor if still visible.
func (s *Server) deliverUpgradeNotice(job *dispatch.Job) {
	if job == nil || s.inputHandoffFrozen || s.closing.Load() != 0 || !s.hasClient() || s.app.NotificationBusy() {
		return
	}
	notice := upgradeJobNotice(*job)
	file, err := os.OpenFile(job.LogPath+api.UpgradeNotifiedSuffix, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		if !os.IsExist(err) {
			fmt.Fprintf(os.Stderr, "ikesu upgrade notice %s: %v\n", job.ID, err)
		}
		return
	}
	_ = file.Close()
	s.app.ShowUpgradeToast(notice.title, notice.body, notice.kind)
}

func upgradeJobNotice(job dispatch.Job) upgradeNotice {
	title, kind := api.UpgradeJobLabel+" succeeded", "info"
	success := job.Status == "exited" && job.ExitCode != nil && *job.ExitCode == 0
	if !success {
		title, kind = api.UpgradeJobLabel+" failed", "error"
	}
	var report api.UpgradeResult
	data, err := os.ReadFile(job.LogPath + api.UpgradeResultSuffix)
	if err != nil || json.Unmarshal(data, &report) != nil || len(report.Machines) == 0 {
		return upgradeNotice{title, "Machine results unknown (" + job.ID + ")", kind}
	}
	var unupdated []string
	upToDate := success
	for _, row := range report.Machines {
		if row.Status != api.UpgradeSucceeded {
			label := notificationText(row.Machine.Label, 80)
			unupdated = append(unupdated, fmt.Sprintf("%s (%s)", label, row.Status))
		}
		upToDate = upToDate && row.Status == api.UpgradeSucceeded && !row.Changed
	}
	body := "Job " + job.ID
	if len(unupdated) != 0 {
		body = fmt.Sprintf("Machines not updated: %s (%s)", strings.Join(unupdated, ", "), job.ID)
	} else if upToDate {
		body = "Already up to date (" + job.ID + ")"
	}
	return upgradeNotice{title, body, kind}
}
