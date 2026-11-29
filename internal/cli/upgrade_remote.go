package cli

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"strings"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/childenv"
	"github.com/kazuph/ikesu/internal/machine"
)

func (r *runner) confirmedUpgradeProfile(plan api.UpgradeMachine) (machine.Profile, bool, error) {
	profiles, err := r.catalog().Read()
	if err != nil {
		return machine.Profile{}, false, err
	}
	var found machine.Profile
	count := 0
	for _, p := range profiles {
		if p.ID == plan.ID {
			found = p
			count++
		}
	}
	return found, count == 1 && found.Enabled && found.UpgradeMachine() == plan, nil
}

func (r *runner) upgradeRemote(row *api.UpgradeMachineResult, persist func() error) error {
	p, ok, err := r.confirmedUpgradeProfile(row.Machine)
	if err != nil {
		row.Reason = err.Error()
		return fmt.Errorf("read machines: %w", err)
	}
	if !ok {
		row.Reason = "catalog entry changed after confirmation"
		return nil
	}
	help, err := checkedUpgradeCommand(r.upgradeSSH(p, "upgrade", "--help"))
	var status *exec.ExitError
	if errors.As(err, &status) && status.ExitCode() == 255 {
		row.Status, row.Reason = api.UpgradeUnreachable, err.Error()
		return nil
	}
	if err != nil || !strings.Contains(help, "--json") {
		row.Status = api.UpgradeFailed
		row.Reason = "this machine must first be updated with scripts/ikesu-upgrade.sh"
		return fmt.Errorf("%s: %s", p.Label, row.Reason)
	}
	if _, matches, err := r.confirmedUpgradeProfile(row.Machine); err != nil || !matches {
		row.Reason = "catalog entry changed after confirmation"
		if err != nil {
			row.Reason = err.Error()
			return fmt.Errorf("read machines: %w", err)
		}
		return nil
	}
	row.Status, row.Reason = api.UpgradeUnknown, "connection ended before a verified result"
	if err := persist(); err != nil {
		return err
	}
	fmt.Fprintf(r.out(), "Updating %s...\n", p.Label)
	cmd := r.upgradeSSH(p, "upgrade", "--json")
	var stderr bytes.Buffer
	cmd.Stderr = io.MultiWriter(r.out(), &stderr)
	output, runErr := cmd.Output()
	var report api.UpgradeResult
	if err := json.Unmarshal(output, &report); err != nil || len(report.Machines) != 1 ||
		report.Machines[0].Machine.ID != "local" {
		row.Reason = strings.TrimSpace(fmt.Sprintf("no verified remote result (%v): %s", runErr, stderr.String()))
		return fmt.Errorf("%s: %s", p.Label, row.Reason)
	}
	result := report.Machines[0]
	if result.Status == api.UpgradeSucceeded && !releaseVersion.MatchString(result.After) {
		row.Reason = "remote upgrade did not verify the entry version"
		return fmt.Errorf("%s: %s", p.Label, row.Reason)
	}
	if (runErr != nil && result.Status == api.UpgradeSucceeded) ||
		(result.Status != api.UpgradeSucceeded && result.Status != api.UpgradeFailed) {
		row.Reason = "remote upgrade returned an inconsistent result"
		return fmt.Errorf("%s: %s", p.Label, row.Reason)
	}
	result.Machine = row.Machine
	*row = result
	if row.Status != api.UpgradeSucceeded {
		return fmt.Errorf("%s: upgrade failed: %s", p.Label, row.Reason)
	}
	return nil
}

func (r *runner) upgradeSSH(p machine.Profile, args ...string) *exec.Cmd {
	return childenv.Command("ssh", machine.ForwardArgs(p, r.remoteMachineBinary(), args)...)
}
