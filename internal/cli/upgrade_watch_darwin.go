package cli

import (
	"context"
	"fmt"
	"path/filepath"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"

	"github.com/kazuph/ikesu/internal/childenv"
	"github.com/kazuph/ikesu/internal/monitor"
)

func watchExecutable(ctx context.Context, pid int, releases string) (string, error) {
	// lsof can report other mapped text objects. Match the executable selected
	// by the kernel as well so a mapped release file cannot qualify a process.
	executable, err := monitor.Executable(pid)
	if err != nil || !strings.HasPrefix(executable, releases+string(filepath.Separator)) {
		return "", fmt.Errorf("not a retained executable")
	}
	cmd := childenv.CommandContext(ctx, "/usr/sbin/lsof", "-p", strconv.Itoa(pid), "-a", "-d", "txt", "-Fn")
	output, err := cmd.Output()
	if err != nil {
		return "", err
	}
	for _, line := range strings.Split(string(output), "\n") {
		if line == "n"+executable {
			return executable, nil
		}
	}
	return "", fmt.Errorf("executable absent from lsof text entries")
}

func terminateDecisionWatch(p decisionWatchProcess) error {
	if err := p.recheck(); err != nil {
		return err
	}
	return unix.Kill(p.id.PID, unix.SIGTERM)
}
