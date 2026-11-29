package server

import (
	"fmt"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/dispatch"
)

const upgradeJobCompletion = "upgrade-toast"

func (s *Server) startUpgradeJob(id string) api.Response {
	if s.inputHandoffFrozen || s.closing.Load() != 0 {
		return api.Failure(id, api.ErrInvalidRequest, "server is handing off or shutting down")
	}
	return s.runStartJob(id, api.RunStartParams{
		Label: api.UpgradeJobLabel,
		Argv:  []string{s.executable, "--session", s.session, "upgrade", "--all-machines"},
	}, true)
}

type upgradeNotice struct{ title, body, kind string }

// Read the durable result even when another server reconciled the job just
// before handing over this session. Drop expired IDs along with their rows.
func upgradeNotices(jobs []dispatch.Job, seen map[string]bool, now time.Time) ([]upgradeNotice, map[string]bool) {
	var notices []upgradeNotice
	recent := map[string]bool{}
	for _, job := range jobs {
		if job.Completion != upgradeJobCompletion || job.FinishedMs == nil ||
			now.Sub(time.UnixMilli(*job.FinishedMs)) > jobRecentCompletion {
			continue
		}
		recent[job.ID] = true
		if !seen[job.ID] {
			notices = append(notices, upgradeJobNotice(job))
		}
	}
	return notices, recent
}

func upgradeJobNotice(job dispatch.Job) upgradeNotice {
	title, kind := api.UpgradeJobLabel+" succeeded", "info"
	success := job.Status == "exited" && job.ExitCode != nil && *job.ExitCode == 0
	if !success {
		title, kind = api.UpgradeJobLabel+" failed", "error"
	}
	body := "Job " + job.ID
	for _, line := range strings.Split(readLogTail(job.LogPath, 40), "\n") {
		line, stdout := strings.CutPrefix(line, "[stdout] ")
		if !stdout {
			continue
		}
		if strings.HasPrefix(line, "Machines not updated: ") {
			body = fmt.Sprintf("%s (%s)", notificationText(line, 240), job.ID)
		} else if line == "Already up to date on all machines" && success {
			body = "Already up to date (" + job.ID + ")"
		}
	}
	return upgradeNotice{title, body, kind}
}
