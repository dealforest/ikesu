package platform

import (
	"errors"
	"os"
	"testing"
)

func TestForegroundJobMarksIncompleteWhenLiveMemberCannotBeRead(t *testing.T) {
	t.Parallel()
	const pgid = 500
	errDenied := errors.New("permission denied")

	baseProbe := func() foregroundProbe {
		return foregroundProbe{
			list: func(int) ([]int, bool) { return []int{500, 501}, true },
			pgrp: func(pid int) (int, bool, error) { return pgid, false, nil },
			name: func(pid int) (string, error) {
				if pid == 500 {
					return "codex", nil
				}
				return "child", nil
			},
			args: func(pid int) []string {
				if pid == 500 {
					return []string{"codex"}
				}
				return []string{"child"}
			},
			sudo: func(int) bool { return false },
		}
	}

	t.Run("complete group keeps Incomplete false", func(t *testing.T) {
		job := foregroundJobWith(pgid, baseProbe())
		if job.Incomplete {
			t.Fatalf("expected complete job, got %+v", job)
		}
		if len(job.Processes) != 2 {
			t.Fatalf("got %d processes, want 2: %+v", len(job.Processes), job.Processes)
		}
	})

	t.Run("live member with unreadable name sets Incomplete while keeping readable members", func(t *testing.T) {
		p := baseProbe()
		p.name = func(pid int) (string, error) {
			if pid == 500 {
				return "codex", nil
			}
			return "", errDenied
		}
		job := foregroundJobWith(pgid, p)
		if !job.Incomplete {
			t.Fatalf("expected Incomplete=true when live member name is unreadable: %+v", job)
		}
		if len(job.Processes) != 1 || job.Processes[0].PID != 500 || job.Processes[0].Name != "codex" {
			t.Fatalf("readable member must remain for pane detection, got %+v", job.Processes)
		}
	})

	t.Run("live member with empty name sets Incomplete", func(t *testing.T) {
		p := baseProbe()
		p.name = func(pid int) (string, error) {
			if pid == 500 {
				return "codex", nil
			}
			return "", nil
		}
		job := foregroundJobWith(pgid, p)
		if !job.Incomplete {
			t.Fatalf("expected Incomplete=true when live member has empty name: %+v", job)
		}
		if len(job.Processes) != 1 {
			t.Fatalf("got %+v", job.Processes)
		}
	})

	t.Run("member exiting between pgrp and name is not Incomplete", func(t *testing.T) {
		p := baseProbe()
		looks := 0
		p.pgrp = func(pid int) (int, bool, error) {
			if pid == 501 {
				looks++
				if looks >= 2 {
					return 0, true, errors.New("gone")
				}
			}
			return pgid, false, nil
		}
		p.name = func(pid int) (string, error) {
			if pid == 501 {
				return "", errors.New("gone")
			}
			return "codex", nil
		}
		job := foregroundJobWith(pgid, p)
		if job.Incomplete {
			t.Fatalf("exited member must not mark job Incomplete: %+v", job)
		}
		if len(job.Processes) != 1 || job.Processes[0].PID != 500 {
			t.Fatalf("got %+v", job.Processes)
		}
	})

	t.Run("member moving to another group before name is not Incomplete", func(t *testing.T) {
		p := baseProbe()
		looks := 0
		p.pgrp = func(pid int) (int, bool, error) {
			if pid == 501 {
				looks++
				if looks >= 2 {
					return pgid + 1, false, nil
				}
			}
			return pgid, false, nil
		}
		p.name = func(pid int) (string, error) {
			if pid == 501 {
				return "", nil
			}
			return "codex", nil
		}
		job := foregroundJobWith(pgid, p)
		if job.Incomplete {
			t.Fatalf("member that left group must not mark job Incomplete: %+v", job)
		}
	})

	t.Run("unreadable pgrp on member sets Incomplete", func(t *testing.T) {
		p := baseProbe()
		p.pgrp = func(pid int) (int, bool, error) {
			if pid == 501 {
				return 0, false, errDenied
			}
			return pgid, false, nil
		}
		job := foregroundJobWith(pgid, p)
		if !job.Incomplete {
			t.Fatalf("unreadable member pgrp must set Incomplete: %+v", job)
		}
	})

	t.Run("list failure sets Incomplete", func(t *testing.T) {
		p := baseProbe()
		p.list = func(int) ([]int, bool) { return nil, false }
		job := foregroundJobWith(pgid, p)
		if !job.Incomplete {
			t.Fatalf("failed group listing must set Incomplete: %+v", job)
		}
	})

	t.Run("partial list failure sets Incomplete while keeping confirmed members", func(t *testing.T) {
		p := baseProbe()
		p.list = func(int) ([]int, bool) { return []int{500}, false }
		job := foregroundJobWith(pgid, p)
		if !job.Incomplete {
			t.Fatalf("partial group listing must set Incomplete: %+v", job)
		}
		if len(job.Processes) != 1 || job.Processes[0].PID != 500 || job.Processes[0].Name != "codex" {
			t.Fatalf("confirmed members must be kept for pane detection and question lookup, got %+v", job.Processes)
		}
	})

	t.Run("empty list while leader still in group sets Incomplete", func(t *testing.T) {
		p := baseProbe()
		p.list = func(int) ([]int, bool) { return nil, true }
		job := foregroundJobWith(pgid, p)
		if !job.Incomplete {
			t.Fatalf("empty listing with live leader must set Incomplete: %+v", job)
		}
	})

	t.Run("empty list when leader exited is not Incomplete", func(t *testing.T) {
		p := baseProbe()
		p.list = func(int) ([]int, bool) { return nil, true }
		p.pgrp = func(int) (int, bool, error) { return 0, true, errors.New("gone") }
		job := foregroundJobWith(pgid, p)
		if job.Incomplete {
			t.Fatalf("empty listing for ended group must not set Incomplete: %+v", job)
		}
	})

	t.Run("member leaving group after name read is excluded without setting Incomplete", func(t *testing.T) {
		p := baseProbe()
		looks := 0
		p.pgrp = func(pid int) (int, bool, error) {
			if pid == 501 {
				looks++
				if looks >= 2 {
					return pgid + 1, false, nil
				}
			}
			return pgid, false, nil
		}
		job := foregroundJobWith(pgid, p)
		if job.Incomplete {
			t.Fatalf("member leaving group mid-read must not mark Incomplete: %+v", job)
		}
		if len(job.Processes) != 1 || job.Processes[0].PID != 500 {
			t.Fatalf("member that left group mid-read must not be included: %+v", job.Processes)
		}
	})

	t.Run("unreadable pgrp on post-read confirmation sets Incomplete and excludes member", func(t *testing.T) {
		p := baseProbe()
		looks := 0
		p.pgrp = func(pid int) (int, bool, error) {
			if pid == 501 {
				looks++
				if looks >= 2 {
					return 0, false, errDenied
				}
			}
			return pgid, false, nil
		}
		job := foregroundJobWith(pgid, p)
		if !job.Incomplete {
			t.Fatalf("unreadable pgrp on post-read check must set Incomplete: %+v", job)
		}
		if len(job.Processes) != 1 || job.Processes[0].PID != 500 {
			t.Fatalf("unconfirmed member must not be included: %+v", job.Processes)
		}
	})

	t.Run("non-positive pids in listing are ignored", func(t *testing.T) {
		p := baseProbe()
		p.list = func(int) ([]int, bool) { return []int{500, 0, -1}, true }
		job := foregroundJobWith(pgid, p)
		if job.Incomplete || len(job.Processes) != 1 {
			t.Fatalf("got %+v", job)
		}
	})

	t.Run("only non-positive pids while leader is alive sets Incomplete", func(t *testing.T) {
		p := baseProbe()
		p.list = func(int) ([]int, bool) { return []int{0, -1}, true }
		job := foregroundJobWith(pgid, p)
		if !job.Incomplete || len(job.Processes) != 0 {
			t.Fatalf("got %+v", job)
		}
	})

	t.Run("real current process group is complete and includes self", func(t *testing.T) {
		pg := os.Getpid()
		if g, gone, err := processGroup(pg); err != nil || gone {
			t.Fatalf("processGroup(self): g=%d gone=%v err=%v", g, gone, err)
		} else {
			pg = g
		}
		job := foregroundJobWith(pg, foregroundProbe{
			list: groupPids,
			pgrp: processGroup,
			name: procNameResult,
			args: procArgs,
			sudo: foregroundSudo,
		})
		if job.Incomplete {
			t.Fatalf("current process group unexpectedly Incomplete: %+v", job)
		}
		foundSelf := false
		for _, pr := range job.Processes {
			if pr.PID == os.Getpid() && pr.Name != "" {
				foundSelf = true
			}
		}
		if !foundSelf {
			t.Fatalf("self pid %d not found in real group %d: %+v", os.Getpid(), pg, job.Processes)
		}
	})
}
