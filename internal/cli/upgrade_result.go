package cli

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"github.com/kazuph/ikesu/internal/api"
)

func saveUpgradeResult(path string, report *api.UpgradeResult) error {
	if path == "" {
		return nil
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".upgrade-result-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	err = json.NewEncoder(f).Encode(report)
	if err == nil {
		err = f.Sync()
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}

func printUpgradeResult(out io.Writer, report *api.UpgradeResult, all bool) {
	var notUpdated []string
	upToDate := len(report.Machines) > 0
	for _, row := range report.Machines {
		label := row.Machine.Label
		if row.Machine.ID == "local" {
			label = "local"
		}
		if row.Status == api.UpgradeSucceeded {
			fmt.Fprintf(out, "%s: %s -> %s\n", label, versionOrUnavailable(row.Before), versionOrUnavailable(row.After))
		} else {
			fmt.Fprintf(out, "%s: %s -> %s; %s: %s\n", label, versionOrUnavailable(row.Before), versionOrUnavailable(row.After), row.Status, row.Reason)
			notUpdated = append(notUpdated, label)
		}
		upToDate = upToDate && row.Status == api.UpgradeSucceeded && !row.Changed
	}
	if all && len(notUpdated) > 0 {
		fmt.Fprintf(out, "Machines not updated: %s\n", strings.Join(notUpdated, ", "))
	}
	if upToDate {
		message := "Already up to date"
		if all {
			message += " on all machines"
		}
		fmt.Fprintln(out, message)
	}
}

func versionOrUnavailable(version string) string {
	if version == "" {
		return "unavailable"
	}
	return version
}
