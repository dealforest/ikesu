package cli

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"slices"
	"strings"

	"github.com/kazuph/ikesu/internal/childenv"
	"github.com/kazuph/ikesu/internal/machine"
)

func (r *runner) upgradeRemotes() (skipped []string, changed bool, err error) {
	profiles, err := r.catalog().Read()
	if err != nil {
		return nil, false, fmt.Errorf("read machines: %w", err)
	}
	for _, p := range profiles {
		if !p.Enabled {
			continue
		}
		before, err := r.upgradeRemoteVersion(p)
		var status *exec.ExitError
		if errors.As(err, &status) && status.ExitCode() == 255 {
			fmt.Fprintf(r.out(), "%s: unavailable -> unavailable; not updated: %v\n", p.Label, err)
			skipped = append(skipped, p.Label)
			continue
		}
		if err != nil {
			return skipped, changed, fmt.Errorf("%s: cannot query remote ikesu version: %w", p.Label, err)
		}
		help, err := r.upgradeSSH(p, "upgrade", "--help")
		if errors.As(err, &status) && status.ExitCode() == 255 {
			fmt.Fprintf(r.out(), "%s: %s -> unavailable; not updated: %v\n", p.Label, before, err)
			skipped = append(skipped, p.Label)
			continue
		}
		if err != nil || !strings.Contains(help, "Usage: ikesu upgrade ") {
			return skipped, changed, fmt.Errorf("%s: %s -> %s; this machine must first be updated with scripts/ikesu-upgrade.sh", p.Label, before, before)
		}
		fmt.Fprintf(r.out(), "Updating %s (%s)...\n", p.Label, before)
		output, err := r.upgradeRemoteMachine(p)
		after, probeErr := r.upgradeRemoteVersion(p)
		if probeErr != nil {
			after = "unavailable"
		}
		if err != nil {
			return skipped, changed, fmt.Errorf("%s: %s -> %s; upgrade failed: %w", p.Label, before, after, err)
		}
		if probeErr != nil {
			return skipped, changed, fmt.Errorf("%s: %s -> %s; cannot verify remote entry version: %w", p.Label, before, after, probeErr)
		}
		changed = changed || !slices.Contains(strings.Split(output, "\n"), "Already up to date")
		fmt.Fprintf(r.out(), "%s: %s -> %s\n", p.Label, before, after)
	}
	return skipped, changed || len(skipped) > 0, nil
}

func (r *runner) upgradeSSH(p machine.Profile, args ...string) (string, error) {
	return checkedUpgradeCommand(childenv.Command("ssh", machine.ForwardArgs(p, r.remoteMachineBinary(), args)...))
}

func (r *runner) upgradeRemoteMachine(p machine.Profile) (string, error) {
	cmd := childenv.Command("ssh", machine.ForwardArgs(p, r.remoteMachineBinary(), []string{"upgrade"})...)
	var output, stderr bytes.Buffer
	cmd.Stdout = io.MultiWriter(r.out(), &output)
	cmd.Stderr = io.MultiWriter(r.errOut(), &stderr)
	err := cmd.Run()
	if err != nil {
		return "", fmt.Errorf("%w: %s", err, strings.TrimSpace(stderr.String()))
	}
	return output.String(), nil
}

func (r *runner) upgradeRemoteVersion(p machine.Profile) (string, error) {
	line, err := r.upgradeSSH(p, "--version")
	if err != nil {
		return "", err
	}
	return parseUpgradeVersion(line)
}
