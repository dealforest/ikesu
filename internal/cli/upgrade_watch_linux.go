package cli

import (
	"context"

	"github.com/kazuph/ikesu/internal/monitor"
)

func watchExecutable(_ context.Context, pid int, _ string) (string, error) {
	return monitor.Executable(pid)
}
