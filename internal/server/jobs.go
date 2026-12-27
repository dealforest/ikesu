package server

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/dispatch"
	"github.com/kazuph/ikesu/internal/platform"
)

// Pane-less background jobs (ikesu run). A job is a command dispatch row in
// the SQLite store plus a detached child process whose output streams to a
// log file under StateDir()/job-logs. Completion writes one nudge into the
// caller's jobs-room mailbox; delivery follows the regular mailbox
// pipeline.

// jobProcs keeps server-local numbering and cancellation-monitor ownership.
// The runner process and its durable records survive this server.
type jobProcsT struct {
	mu         sync.Mutex
	seq        int // next external job number, seeded from the store
	cancelling map[string]bool
	stopping   bool
	stop       chan struct{}
	wg         sync.WaitGroup
	cancelMu   sync.Mutex
}

func (j *jobProcsT) nextID() string {
	j.mu.Lock()
	defer j.mu.Unlock()
	j.seq++
	return fmt.Sprintf("j%04d", j.seq)
}

func (s *Server) seedJobSeq() error {
	s.jobProcs.mu.Lock()
	seeded := s.jobProcs.seq != 0
	s.jobProcs.mu.Unlock()
	if seeded { // the numbers in use are known
		return nil
	}
	store, err := s.db()
	if err != nil {
		return err
	}
	last, err := store.MaxJobSeq()
	if err != nil {
		return err
	}
	files, err := dispatch.MaxJobFileSeq(dispatch.JobLogDir(s.session))
	if err != nil {
		return err
	}
	s.jobProcs.mu.Lock()
	s.jobProcs.seq = max(s.jobProcs.seq, int(last), int(files))
	s.jobProcs.mu.Unlock()
	return nil
}

func (s *Server) jobLogPath(jobID, label string) string {
	return dispatch.JobLogPath(jobID, label, s.session)
}

// runStart handles run.start: insert the row, spawn the detached process,
// and hand execution and logging to a detached runner.
func (s *Server) runStart(id string, p api.RunStartParams, peer processIdentity) api.Response {
	return s.runStartJob(id, p, false, s.guardBridgeLaunch(peer, p.Argv), peer)
}

func (s *Server) runStartJob(id string, p api.RunStartParams, upgrade bool, bridge guardBridgeProcess, peer processIdentity) api.Response {
	if len(p.Argv) == 0 || strings.TrimSpace(p.Argv[0]) == "" {
		return api.Failure(id, api.ErrInvalidRequest, "argv must not be empty")
	}
	if p.Pane != nil {
		return s.runStartPane(id, p)
	}
	completion := p.Completion
	if completion == "" {
		completion = "summary"
	}
	if upgrade {
		completion = upgradeJobCompletion
	} else if completion != "summary" && completion != "full" && completion != "none" {
		return api.Failure(id, api.ErrInvalidRequest,
			`completion must be "summary", "full", or "none"`)
	}
	label := p.Label
	// Nonempty callers are validated even when notifications are disabled.
	callerAgent := ""
	callerPane := ""
	callerGeneration := ""
	if p.CallerPane == "" && completion != "none" && !upgrade {
		return api.Failure(id, api.ErrInvalidRequest, "caller pane is required; specify --caller <pane>")
	}
	if p.CallerPane != "" {
		t, err := s.resolveTarget(p.CallerPane, completion != "none")
		if err != nil {
			return api.Failure(id, err.Code, err.Message)
		}
		callerPane = fmtPaneID(t.pid)
		callerGeneration = s.app.State().PaneGeneration(t.pid)
		callerAgent, _ = s.mailboxName(t.pid)
		if completion != "none" && (!s.isAgentPane(t.pid) || callerAgent == "") {
			return api.Failure(id, api.ErrAgentNotFound, "caller pane has no agent mailbox")
		}
	}
	cwd := s.cwd
	if p.Cwd != "" {
		cwd = p.Cwd
	}
	if err := s.app.CheckPruneCwd(cwd); err != nil {
		return api.Failure(id, api.ErrInvalidRequest, err.Error())
	}
	// guard の効いたペインから頼まれた job は、ペインで打ったのと同じ判定に掛け、子にペインの
	// シムを渡す（BUG-1）。ブリッジ（サーバーが起動を確かめたもの）と版上げの job は除く。
	var jobEnv []string
	guardPane := 0
	if !upgrade && bridge.Kind == "" {
		var guardErr *api.Error
		if jobEnv, guardPane, guardErr = s.guardJobPane(peer, cwd, p.Argv); guardErr != nil {
			return api.Failure(id, guardErr.Code, guardErr.Message)
		}
	}
	store, err := s.db()
	if err != nil {
		return api.Failure(id, api.ErrJobStore, err.Error())
	}
	cmdText := strings.Join(p.Argv, " ")
	if err := s.seedJobSeq(); err != nil {
		return api.Failure(id, api.ErrJobStore, err.Error())
	}
	jobID := s.jobProcs.nextID()
	logPath := s.jobLogPath(jobID, label)
	if upgrade {
		p.Argv = append(p.Argv, "--result-file", logPath+api.UpgradeResultSuffix)
	}
	if err := store.InsertPaneCommand(jobID, label, cmdText, cwd,
		callerPane, callerAgent, completion, logPath, callerGeneration); err != nil {
		return api.Failure(id, api.ErrJobStore, err.Error())
	}

	if err := s.startJobRunner(store, jobID, logPath, cwd, p.Argv, jobEnv, bridge, guardPane); err != nil {
		// A command whose group could not be confirmed gone keeps its row
		// non-terminal; the runner's record lets reconciliation finish it.
		var started *jobStartError
		if !errors.As(err, &started) || started.Gone {
			s.finishJob(store, jobID, nil)
		}
		return api.Failure(id, api.ErrJobStore, err.Error())
	}
	s.invalidateJobCache()

	return api.Success(id, api.RunStartedResult{
		Type: "run_started", Job: jobID, Label: label, Mode: "background",
	})
}

func (s *Server) runStartPane(id string, p api.RunStartParams) api.Response {
	if p.CallerPane == "" || p.Pane.JobID == "" || len(p.Pane.JobID) > 200 || strings.Trim(p.Pane.JobID, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-") != "" {
		return api.Failure(id, api.ErrInvalidRequest, "caller pane and valid job id are required")
	}
	target, apiErr := s.resolveTarget(p.CallerPane, false)
	if apiErr != nil {
		return api.Failure(id, apiErr.Code, apiErr.Message)
	}
	caller := fmtPaneID(target.pid)
	generation := s.app.State().PaneGeneration(target.pid)
	store, err := s.db()
	if err != nil {
		return api.Failure(id, api.ErrJobStore, err.Error())
	}
	var cwd *string
	if p.Cwd != "" {
		cwd = &p.Cwd
	}
	split := s.paneSplit(&api.Request{ID: id}, api.PaneSplitParams{TargetPaneID: &caller, Direction: p.Pane.Direction, Cwd: cwd, Env: map[string]string{}})
	if split.Err != nil {
		return split
	}
	var pane api.PaneInfoResult
	if err := json.Unmarshal(split.Result, &pane); err != nil {
		return api.Failure(id, api.ErrJobStore, err.Error())
	}
	jobCwd := p.Cwd
	if jobCwd == "" && pane.Pane.Cwd != nil {
		jobCwd = *pane.Pane.Cwd
	}
	if err := store.InsertPaneCommand(p.Pane.JobID, p.Label, p.Argv[0], jobCwd, caller, caller, "summary", s.jobLogPath(p.Pane.JobID, p.Label), generation); err != nil {
		s.paneClose(id, pane.Pane.PaneID)
		return api.Failure(id, api.ErrJobStore, err.Error())
	}
	s.invalidateJobCache()
	return api.Success(id, api.RunStartedResult{Type: "run_started", Job: p.Pane.JobID, Label: p.Label, Mode: "pane", Pane: &pane.Pane.PaneID, CallerPane: caller})
}

// finishJob records the terminal state for a job that never ran; the
// row is still 'queued', so a plain finish is a no-op and it ends as
// 'cancelled'.
func (s *Server) finishJob(store *dispatch.Store, jobID string, exitCode *int64) {
	defer s.invalidateJobCache()
	if ok, _ := store.MarkCommandFinished(jobID, exitCode); !ok {
		_, _ = store.MarkCommandCancelled(jobID)
	}
}

func labelOrDash(s string) string {
	if s == "" {
		return "-"
	}
	return s
}

// runCancel handles run.cancel, following SPEC G9: the runner pid must be
// the leader of a process group of the same number; only then is the row
// moved to 'cancelling' and SIGTERM sent to the group. The response is
// 'cancelling' — finishCancel escalates to SIGKILL and only marks the job
// 'cancelled' once the whole group is gone.
func (s *Server) runCancel(id string, p api.RunCancelParams) api.Response {
	jobID := strings.TrimSpace(p.JobID)
	if jobID == "" {
		return api.Failure(id, api.ErrJobNotFound, "job_id must not be empty")
	}
	store, err := s.db()
	if err != nil {
		return api.Failure(id, api.ErrJobStore, err.Error())
	}
	job, err := store.CommandRow(jobID)
	if err != nil || job == nil {
		return api.Failure(id, api.ErrJobNotFound,
			fmt.Sprintf("job not found: %s", jobID))
	}
	if job.Status != "running" {
		return api.Failure(id, api.ErrJobNotFound,
			fmt.Sprintf("job %s is not running (status=%s)", job.ID, job.Status))
	}
	// The persisted PID retains the real command identity across handoffs.
	pgid := 0
	if job.RunnerPID != nil {
		pgid = int(*job.RunnerPID)
	}
	if pgid <= 0 {
		// No runner pid recorded — nothing left to signal.
		if err := s.recordCancellation(store, *job, true); err != nil {
			return api.Failure(id, api.ErrJobStore, err.Error())
		}
		return api.Success(id, api.RunCancelledResult{
			Type: "run_cancelled", Job: job.ID, Status: "cancelled", Signal: "none",
		})
	}
	manifest, managedErr := managedJobRecord(*job)
	managed := managedErr == nil
	if managedErr != nil && !os.IsNotExist(managedErr) {
		return api.Failure(id, api.ErrJobStore, managedErr.Error())
	}
	if managed {
		return s.runManagedCancel(id, store, *job, manifest)
	}
	if err := syscall.Kill(pgid, 0); err == syscall.ESRCH {
		// Runner already gone → the group may still have orphans;
		// kill(-pgid, 0) decides whether anything remains.
		if !processGroupAlive(pgid) {
			if err := s.recordCancellation(store, *job, true); err != nil {
				return api.Failure(id, api.ErrJobStore, err.Error())
			}
			s.invalidateJobCache()
			return api.Success(id, api.RunCancelledResult{
				Type: "run_cancelled", Job: job.ID, Status: "cancelled", Signal: "none",
			})
		}
		return api.Failure(id, api.ErrJobStore,
			fmt.Sprintf("job %s runner pid %d is gone but process group %d still lives; refusing to signal", job.ID, pgid, pgid))
	}
	// An unmanaged runner (run --pane) records its start identity when it
	// marks the job running. Only a live pid with that same identity is the
	// runner; anything else may be an unrelated process that reused the pid.
	recorded, err := store.CommandRunnerIdentity(job.ID)
	if err != nil {
		return api.Failure(id, api.ErrJobStore, err.Error())
	}
	current, known := platform.ProcessIdentity(pgid)
	if !known {
		return api.Failure(id, api.ErrJobStore,
			fmt.Sprintf("job %s runner pid %d identity unavailable; refusing to signal", job.ID, pgid))
	}
	if recorded == "" {
		// Started by a release that recorded no identity: prove the runner
		// by its start time, or end the row without signalling anyone.
		if why := verifyLegacyRunner(*job, pgid); why != "" {
			if err := s.recordCancellationReason(store, *job, true, legacyUnverifiedCancel(why)); err != nil {
				return api.Failure(id, api.ErrJobStore, err.Error())
			}
			s.invalidateJobCache()
			return api.Success(id, api.RunCancelledResult{
				Type: "run_cancelled", Job: job.ID, Status: "cancelled", Signal: "none",
			})
		}
		recorded = current
	}
	if current != recorded {
		// The recorded runner is gone and its pid was reused. A live process
		// group keeps its number reserved, so the runner's own group ended with
		// it: finish the job without signalling the new owner of the pid.
		if err := s.recordCancellation(store, *job, true); err != nil {
			return api.Failure(id, api.ErrJobStore, err.Error())
		}
		s.invalidateJobCache()
		return api.Success(id, api.RunCancelledResult{
			Type: "run_cancelled", Job: job.ID, Status: "cancelled", Signal: "none",
		})
	}
	// SPEC: verify the runner pid is the leader of a process group of the
	// same number before acquiring 'cancelling' and signalling.
	if g, err := syscall.Getpgid(pgid); err != nil || g != pgid {
		return api.Failure(id, api.ErrJobStore,
			fmt.Sprintf("job %s runner pid %d is not a process group leader; refusing to signal", job.ID, pgid))
	}
	identity, err := jobProcessIdentity(pgid)
	if err != nil {
		return api.Failure(id, api.ErrJobStore, "process start identity unavailable; refusing to signal: "+err.Error())
	}
	ok, err := store.MarkCommandCancelling(job.ID)
	if err != nil {
		return api.Failure(id, api.ErrJobStore, err.Error())
	}
	if !ok {
		return api.Failure(id, api.ErrJobNotFound,
			fmt.Sprintf("job %s is not running (status=%s)", job.ID, job.Status))
	}
	_ = syscall.Kill(-pgid, syscall.SIGTERM)
	s.invalidateJobCache()
	s.startJobMonitor(job.ID, func(stop <-chan struct{}) error {
		s.finishCancel(job.ID, jobRunnerRecord{PID: pgid, Identity: identity}, stop)
		return nil
	})
	return api.Success(id, api.RunCancelledResult{
		Type: "run_cancelled", Job: job.ID, Status: "cancelling", Signal: "TERM",
	})
}

// orphanGroup reports whether an orphaned job's process group still lives
// and belongs to it: a live leader must carry the identity recorded at
// start; a reaped leader's group number stays reserved while members live.
func (s *Server) orphanGroup(store *dispatch.Store, j dispatch.Job) (int, string, bool) {
	if j.RunnerPID == nil || *j.RunnerPID <= 0 {
		return 0, "", false
	}
	pgid := int(*j.RunnerPID)
	if !processGroupAlive(pgid) {
		return pgid, "", false
	}
	identity, err := store.CommandRunnerIdentity(j.ID)
	if err != nil {
		return pgid, "", true // unknown: never call it gone
	}
	if current, ok := platform.ProcessIdentity(pgid); ok && identity != "" && current != identity {
		return pgid, identity, false // the pid was reused; the job's group ended
	}
	return pgid, identity, true
}

// resumeUnmanagedCancel restarts the cancel monitor of a run --pane job left
// 'cancelling' when a live handoff (or its rollback) or a restart stopped
// the previous monitor. It kills a surviving group with the identity
// recorded at start and ends the row only once the group is gone.
// startJobMonitor ignores a job whose monitor already runs.
func (s *Server) resumeUnmanagedCancel(store *dispatch.Store, job dispatch.Job) {
	pgid := 0
	if job.RunnerPID != nil {
		pgid = int(*job.RunnerPID)
	}
	identity, err := store.CommandRunnerIdentity(job.ID)
	if err != nil {
		return
	}
	s.startJobMonitor(job.ID, func(stop <-chan struct{}) error {
		if pgid <= 0 {
			s.cancelIfCancelling(job.ID, "")
			return nil
		}
		if identity == "" {
			var why string
			if identity, why = legacyCancelIdentity(job, pgid); why != "" {
				s.cancelIfCancelling(job.ID, legacyUnverifiedCancel(why))
				return nil
			}
		}
		s.finishCancel(job.ID, jobRunnerRecord{PID: pgid, Identity: identity}, stop)
		return nil
	})
}

// legacyRunnerStartSkew bounds the error between a process start time and
// the row's started_at: Linux derives the start from a whole-second boot
// time, and a clock step moves either side.
const legacyRunnerStartSkew = time.Second

// verifyLegacyRunner decides whether the live process pgid is still the
// runner of a run --pane job started by a release that recorded no
// runner_identity (0.4.318 and earlier). That runner wrote its own pid and
// started_at after it had started, and a pid is reused only after its holder
// exited, so a process that started at or before started_at is the runner.
// It returns "" when verified, otherwise why it cannot be.
func verifyLegacyRunner(job dispatch.Job, pgid int) string {
	if job.StartedMs == nil {
		return "no start time recorded"
	}
	start, ok := jobProcessStart(pgid)
	if !ok {
		return fmt.Sprintf("start time of pid %d unavailable", pgid)
	}
	started := time.UnixMilli(*job.StartedMs)
	if start.After(started.Add(legacyRunnerStartSkew)) {
		return fmt.Sprintf("pid %d now belongs to a process started %s, after the job started %s",
			pgid, start.UTC().Format(time.RFC3339Nano), started.UTC().Format(time.RFC3339Nano))
	}
	if g, err := syscall.Getpgid(pgid); err != nil || g != pgid {
		return fmt.Sprintf("pid %d does not lead its process group", pgid)
	}
	return ""
}

// legacyCancelIdentity gives the cancel monitor of a legacy row the identity
// to signal with. A runner that is gone together with its group needs none.
func legacyCancelIdentity(job dispatch.Job, pgid int) (identity, why string) {
	if syscall.Kill(pgid, 0) == syscall.ESRCH {
		if processGroupAlive(pgid) {
			return "", fmt.Sprintf("runner pid %d is gone but process group %d still lives", pgid, pgid)
		}
		return "", ""
	}
	if why := verifyLegacyRunner(job, pgid); why != "" {
		return "", why
	}
	identity, err := jobProcessIdentity(pgid)
	if err != nil {
		return "", fmt.Sprintf("start identity of pid %d unavailable: %v", pgid, err)
	}
	return identity, ""
}

func legacyUnverifiedCancel(why string) string {
	return "runner started by an older ikesu without a recorded identity could not be verified (" + why + "); marked cancelled without a signal, so its processes may still run"
}

// processGroupAlive reports whether any process still runs in group pgid
// (kill(-pgid, 0): ESRCH means gone; EPERM/nil means someone is alive).
func processGroupAlive(pgid int) bool {
	err := syscall.Kill(-pgid, 0)
	if err != nil && err != syscall.EPERM {
		return false
	}
	return processGroupHasLiveMembers(pgid)
}

// finishCancel is the cancel monitor: after the initial SIGTERM it gives
// the group 2 s, escalates to SIGKILL, and only then — once the whole
// group is confirmed gone — marks the job 'cancelled'. If the group
// outlives SIGKILL the row stays 'cancelling' (fail closed, SPEC G9).
func (s *Server) finishCancel(jobID string, manifest jobRunnerRecord, stop <-chan struct{}) {
	pgid := manifest.PID
	if waitJobGroupGone(pgid, 2*time.Second, stop) {
		s.cancelIfCancelling(jobID, "")
		return
	}
	if jobMonitorStopped(stop) {
		return
	}
	state := jobCancelState{VerifiedPGID: pgid, VerifiedIdentity: manifest.Identity}
	if err := signalCancellationGroup(manifest, state, syscall.SIGKILL); err != nil {
		fmt.Fprintf(os.Stderr, "ikesu job cancellation %s: %v; refusing to signal\n", jobID, err)
		return
	}
	if waitJobGroupGone(pgid, 30*time.Second, stop) {
		s.cancelIfCancelling(jobID, "")
	}
	// else: leave 'cancelling' — better to keep polling state honest than
	// to claim a process group is dead when it is not.
}

// cancelIfCancelling records 'cancelled' only while the row is still in
// the cancelling branch (it may already be 'exited' or cancelled by a
// concurrent monitor — either terminal is fine).
// A non-empty reason is noted in the notice, the job log and stderr.
func (s *Server) cancelIfCancelling(jobID, reason string) {
	store, err := s.db()
	if err != nil {
		return
	}
	if j, err := store.CommandRow(jobID); err == nil && j != nil && j.Status == "cancelling" {
		if err := s.recordCancellationReason(store, *j, false, reason); err != nil {
			fmt.Fprintf(os.Stderr, "ikesu job cancellation: %v\n", err)
		}
	}
}
func (s *Server) recordCancellation(store *dispatch.Store, j dispatch.Job, onLoop bool) error {
	return s.recordCancellationReason(store, j, onLoop, "")
}

// recordCancellationReason is recordCancellation with a note on why the job
// ended this way.
func (s *Server) recordCancellationReason(store *dispatch.Store, j dispatch.Job, onLoop bool, reason string) error {
	if manifest, err := managedJobRecord(j); err == nil {
		alive, probeErr := managedJobGroupAlive(manifest)
		if probeErr != nil {
			return probeErr
		}
		if alive {
			return nil
		}
		// The helper drains and closes the log before publishing this result.
		if _, err := completedJobRecord(j, manifest); err != nil {
			gone, probeErr := jobMonitorGone(manifest)
			if probeErr != nil {
				return probeErr
			}
			if !gone {
				return nil
			}
			reason = "completion unavailable: runner monitor disappeared: " + err.Error()
		}
	}
	body := ""
	if j.Completion != "none" {
		body = fmt.Sprintf("[ikesu run] cancelled label=%s job=%s details: ikesu log %s", labelOrDash(j.Label), j.ID, j.ID)
		if reason != "" {
			body += " reason: " + reason
		}
	}
	changed, err := store.CompleteJob(j.ID, j.Status, "cancelled", nil, time.Now().UnixMilli(), j.CallerPane, body)
	if err != nil {
		return err
	}
	if changed && reason != "" {
		fmt.Fprintf(os.Stderr, "ikesu job %s: %s\n", j.ID, reason)
		if f, e := openJobLog(j.LogPath); e == nil {
			_, _ = fmt.Fprintln(f, "\ncancellation_error: "+reason)
			_ = f.Close()
		}
	}
	if changed && body != "" {
		if onLoop {
			s.requestJobMail(j.CallerPane)
		} else {
			s.app.Do(func() { s.requestJobMail(j.CallerPane) })
		}
	}
	return nil
}

func openJobLog(path string) (*os.File, error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return nil, err
	}
	return os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
}

// readLogTail returns the last n lines of a job log ("" on error).
func readLogTail(path string, n int) string {
	if path == "" {
		return ""
	}
	// Only the end of the log is read: the log holds the job's whole output.
	if info, err := os.Stat(path); err != nil || info.Size() == 0 {
		return ""
	}
	lines, err := dispatch.TailLogLines(path, n, dispatch.LogTailMaxBytes)
	if err != nil {
		return ""
	}
	return strings.Join(lines, "\n")
}

// abortOrphanedJobs ends jobs left active by a previous server instance
// without a runner record — the old runner cannot report back. A job whose
// process group is gone ends through CompleteJob, so its notice is committed
// with the terminal state: exactly one notice, and a later start finds the
// row terminal and adds none. A group that survived is killed first: the row
// becomes 'cancelling' and the cancel monitor marks it cancelled (with its
// notice) only once the group is confirmed gone.
func (s *Server) abortOrphanedJobs() {
	store, err := s.db()
	if err != nil {
		return
	}
	jobs, err := store.CommandRows(0)
	if err != nil {
		return
	}
	for _, j := range jobs {
		if j.Status == "queued" || j.Status == "running" || j.Status == "cancelling" {
			if _, err := managedJobRecord(j); err == nil {
				continue
			}
			if pgid, identity, alive := s.orphanGroup(store, j); alive {
				if j.Status == "running" {
					if ok, err := store.MarkCommandCancelling(j.ID); err != nil || !ok {
						continue
					}
					j.Status = "cancelling"
				}
				state := jobCancelState{VerifiedPGID: pgid, VerifiedIdentity: identity}
				if err := signalCancellationGroup(jobRunnerRecord{PID: pgid, Identity: identity}, state, syscall.SIGKILL); err != nil {
					fmt.Fprintf(os.Stderr, "ikesu job %s: abort after restart: %v; refusing to signal\n", j.ID, err)
				}
				s.resumeUnmanagedCancel(store, j)
				s.invalidateJobCache()
				continue
			}
			body := ""
			if j.Completion != "none" {
				body = fmt.Sprintf("[ikesu run] cancelled label=%s job=%s details: ikesu log %s reason: server restarted before the job reported completion", labelOrDash(j.Label), j.ID, j.ID)
			}
			if changed, err := store.CompleteJob(j.ID, j.Status, "cancelled", nil, time.Now().UnixMilli(), j.CallerPane, body); err != nil {
				fmt.Fprintf(os.Stderr, "ikesu job %s: abort after restart: %v\n", j.ID, err)
			} else if changed {
				s.invalidateJobCache()
			}
		}
	}
}

// jobSnapshot lists jobs newest-first and probes runner liveness once —
// the SPEC G2 workspace-dot snapshot. alive maps job id → runner alive;
// callers must not re-check processes while rendering. When the DB file
// has never been created there are no jobs; skip opening the store so
// the once-per-second refresh does not load the engine into the server.
func (s *Server) jobSnapshot() ([]dispatch.Job, map[string]bool) {
	if !dispatch.DBExists(s.session) {
		return nil, nil
	}
	store, err := s.db()
	if err != nil {
		return nil, nil
	}
	jobs, err := store.CommandRows(0)
	if err != nil {
		return nil, nil
	}
	alive := map[string]bool{}
	for _, j := range jobs {
		if (j.Status == "running" || j.Status == "cancelling") && j.RunnerPID != nil {
			alive[j.ID] = processGroupAlive(int(*j.RunnerPID))
		}
	}
	return jobs, alive
}
