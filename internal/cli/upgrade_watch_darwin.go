package cli

import (
	"context"
	"fmt"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/kazuph/ikesu/internal/childenv"
	"github.com/kazuph/ikesu/internal/monitor"
)

func watchExecutable(ctx context.Context, pid int, releases string) (string, error) {
	// lsof can report other mapped text objects. Match the executable selected
	// by the kernel as well so a mapped release file cannot qualify a process.
	executable, err := monitor.Executable(pid)
	if err != nil {
		return "", err
	}
	if !strings.HasPrefix(executable, releases+string(filepath.Separator)) {
		return executable, nil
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
