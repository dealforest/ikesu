// Package macdialog implements the pure-Go macOS approval dialog bridge daemon.
package macdialog

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/bridge/core"
)

const (
	PluginID  = "kazuph.mac-dialog-decisions"
	RunLabel  = "mac-dialog-decisions"
	Responder = "mac-dialog"

	DefaultPresentDelay        = 250 * time.Millisecond
	DefaultAnswerRetryInterval = 15 * time.Second
	DefaultAnswerRetryLimit    = 120
)

// Config holds resolved settings and paths for the Mac dialog bridge.
type Config struct {
	PluginID            string
	ConfigDir           string
	ConfigPath          string
	StateDir            string
	Enabled             bool
	IkesuBin            string
	HelperCmd           []string
	AppPath             string
	PresentDelay        time.Duration
	LaterDur            time.Duration
	AnswerRetryInterval time.Duration
	AnswerRetryLimit    int
	Version             string
	Owner               string
	Root                string
}

type configDisk struct {
	Enabled        *bool    `json:"enabled"`
	IkesuBin       string   `json:"ikesu_bin"`
	HelperCommand  []string `json:"helper_command"`
	AppPath        string   `json:"app_path"`
	PresentDelayMS *float64 `json:"present_delay_ms"`
	LaterMinutes   *float64 `json:"later_minutes"`
}

// IsVersionedIkesuPath reports whether value points inside a Homebrew Cellar or retained release dir.
func IsVersionedIkesuPath(value string) bool {
	if value == "" {
		return false
	}
	abs, err := filepath.Abs(value)
	if err != nil {
		abs = filepath.Clean(value)
	}
	parts := strings.Split(abs, string(filepath.Separator))
	if slices.Contains(parts, "Cellar") {
		return true
	}
	for i, part := range parts {
		if part == "releases" && i >= 3 && parts[i-1] == "ikesu" && parts[i-2] == "lib" && parts[i-3] == ".local" {
			return true
		}
	}
	return false
}

// ResolveNonVersionedIkesuBin finds a stable non-versioned ikesu binary path for child invocations.
func ResolveNonVersionedIkesuBin(configured string, preferFixed bool, getenv func(string) string) string {
	if getenv == nil {
		getenv = os.Getenv
	}
	home := getenv("HOME")
	if home == "" {
		home, _ = os.UserHomeDir()
	}
	fixed := filepath.Join(home, ".local", "bin", "ikesu")
	if preferFixed {
		if info, err := os.Stat(fixed); err == nil && !info.IsDir() && info.Mode().Perm()&0111 != 0 {
			return fixed
		}
	}
	if configured != "" && configured != "ikesu" && !IsVersionedIkesuPath(configured) {
		if _, err := os.Stat(configured); err == nil {
			return configured
		}
	}
	candidates := []string{filepath.Join(home, ".local", "bin", "ikesu")}
	for _, dir := range filepath.SplitList(getenv("PATH")) {
		if dir != "" {
			candidates = append(candidates, filepath.Join(dir, "ikesu"))
		}
	}
	candidates = append(candidates, "/opt/homebrew/bin/ikesu")
	for _, c := range candidates {
		if IsVersionedIkesuPath(c) {
			continue
		}
		if info, err := os.Stat(c); err == nil && !info.IsDir() && info.Mode().Perm()&0111 != 0 {
			return c
		}
	}
	if lp, err := exec.LookPath("ikesu"); err == nil {
		return lp
	}
	return core.ResolvedExecutable()
}

// LoadConfig loads mac-dialog-decisions configuration from disk and environment variables.
func LoadConfig(version string, getenv func(string) string) (Config, error) {
	if getenv == nil {
		getenv = os.Getenv
	}
	home := getenv("HOME")
	if home == "" {
		var err error
		home, err = os.UserHomeDir()
		if err != nil {
			return Config{}, err
		}
	}
	configDir := getenv("IKESU_PLUGIN_CONFIG_DIR")
	if configDir == "" {
		configDir = filepath.Join(home, ".config", "ikesu", "plugins", "config", PluginID)
	}
	configPath := getenv("MAC_DIALOG_CONFIG")
	if configPath == "" {
		configPath = filepath.Join(configDir, "config.json")
	}

	var disk configDisk
	if raw, err := os.ReadFile(configPath); err == nil {
		if jerr := json.Unmarshal(raw, &disk); jerr != nil {
			return Config{}, jerr
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return Config{}, err
	}

	stateDir := getenv("MAC_DIALOG_STATE_DIR")
	if stateDir == "" {
		stateDir = getenv("IKESU_PLUGIN_STATE_DIR")
	}
	if stateDir == "" {
		stateDir = filepath.Join(home, ".local", "state", "ikesu", "plugins", PluginID)
	}

	enabled := true
	if disk.Enabled != nil {
		enabled = *disk.Enabled
	}
	if envEnabled := getenv("MAC_DIALOG_ENABLED"); envEnabled != "" {
		if envEnabled == "0" || strings.EqualFold(envEnabled, "false") {
			enabled = false
		} else if envEnabled == "1" || strings.EqualFold(envEnabled, "true") {
			enabled = true
		}
	}

	var helperCmd []string
	if rawHelper := getenv("MAC_DIALOG_HELPER_CMD"); rawHelper != "" {
		var parsed []string
		if err := json.Unmarshal([]byte(rawHelper), &parsed); err != nil {
			return Config{}, fmt.Errorf("MAC_DIALOG_HELPER_CMD の JSON が読めません: %w", err)
		}
		if len(parsed) > 0 {
			helperCmd = parsed
		}
	} else if len(disk.HelperCommand) > 0 {
		helperCmd = append([]string(nil), disk.HelperCommand...)
	}

	appPath := getenv("MAC_DIALOG_APP_PATH")
	if appPath == "" {
		appPath = disk.AppPath
	}

	presentDelay := DefaultPresentDelay
	if envDelay := getenv("MAC_DIALOG_PRESENT_DELAY_MS"); envDelay != "" {
		if v, err := strconv.ParseFloat(envDelay, 64); err == nil && v >= 0 {
			presentDelay = time.Duration(v * float64(time.Millisecond))
		}
	} else if disk.PresentDelayMS != nil && *disk.PresentDelayMS >= 0 {
		presentDelay = time.Duration(*disk.PresentDelayMS * float64(time.Millisecond))
	}

	laterDur := core.DefaultLaterDuration
	if envLater := getenv("MAC_DIALOG_LATER_MS"); envLater != "" {
		if v, err := strconv.ParseFloat(envLater, 64); err == nil && v >= 0 {
			laterDur = time.Duration(v * float64(time.Millisecond))
		}
	} else if disk.LaterMinutes != nil && *disk.LaterMinutes >= 0 {
		laterDur = time.Duration(*disk.LaterMinutes * float64(time.Minute))
	}

	configuredBin := ""
	if disk.IkesuBin != "" && !IsVersionedIkesuPath(disk.IkesuBin) {
		configuredBin = disk.IkesuBin
	} else if envBin := getenv("IKESU_BIN_PATH"); envBin != "" && !IsVersionedIkesuPath(envBin) {
		configuredBin = envBin
	}
	preferFixed := disk.IkesuBin == "" || IsVersionedIkesuPath(disk.IkesuBin)
	ikesuBin := ResolveNonVersionedIkesuBin(configuredBin, preferFixed, getenv)

	return Config{
		PluginID:            PluginID,
		ConfigDir:           configDir,
		ConfigPath:          configPath,
		StateDir:            stateDir,
		Enabled:             enabled,
		IkesuBin:            ikesuBin,
		HelperCmd:           helperCmd,
		AppPath:             appPath,
		PresentDelay:        presentDelay,
		LaterDur:            laterDur,
		AnswerRetryInterval: DefaultAnswerRetryInterval,
		AnswerRetryLimit:    DefaultAnswerRetryLimit,
		Version:             version,
	}, nil
}
