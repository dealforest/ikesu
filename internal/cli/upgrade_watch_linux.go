package cli

import (
	"context"

	"golang.org/x/sys/unix"

	"github.com/kazuph/ikesu/internal/monitor"
)

func watchExecutable(_ context.Context, pid int, _ string) (string, error) {
	return monitor.Executable(pid)
}

func terminateDecisionWatch(p decisionWatchProcess) error {
	fd, err := unix.PidfdOpen(p.id.PID, 0)
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	if err := p.recheck(); err != nil {
		return err
	}
	return unix.PidfdSendSignal(fd, unix.SIGTERM, nil, 0)
}
