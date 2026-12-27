//go:build linux

package platform

import (
	"errors"
	"testing"
)

func TestFilterGroupPidsFailsClosedOnUnreadableProcess(t *testing.T) {
	t.Parallel()
	errDenied := errors.New("permission denied")

	pids, ok := filterGroupPids(500, []int{500, 501, 502}, func(pid int) (int, bool, error) {
		switch pid {
		case 500:
			return 500, false, nil
		case 501:
			return 0, true, errors.New("gone")
		default:
			return 600, false, nil
		}
	})
	if !ok || len(pids) != 1 || pids[0] != 500 {
		t.Fatalf("complete scan got (%v, %v), want ([500], true)", pids, ok)
	}

	if pids, ok := filterGroupPids(500, []int{500, 501}, func(pid int) (int, bool, error) {
		if pid == 501 {
			return 0, false, errDenied
		}
		return 500, false, nil
	}); ok || pids != nil {
		t.Fatalf("unreadable process must fail scan, got (%v, %v)", pids, ok)
	}
}
