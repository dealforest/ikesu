package cli

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"golang.org/x/sys/unix"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/childenv"
	"github.com/kazuph/ikesu/internal/retained"
)

const upgradeUsage = "Usage: ikesu upgrade [--session <name>]... [--brew <absolute-path>] [--all-machines] [--json]"
const upgradeHelp = upgradeUsage + "\nUpdate through Homebrew and live-handoff running sessions without starting stopped sessions."

var releaseVersion = regexp.MustCompile(`^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$`)

type upgradeOptions struct {
	brew       string
	sessions   []string
	all        bool
	json       bool
	confirmed  []api.UpgradeMachine
	resultPath string
}

func parseUpgrade(args []string) (upgradeOptions, error) {
	var opts upgradeOptions
	for i := 0; i < len(args); i++ {
		key, value, equals := strings.Cut(args[i], "=")
		switch key {
		case "--all-machines", "--json":
			if equals {
				return opts, fmt.Errorf("%s does not take a value", key)
			}
			opts.all = opts.all || key == "--all-machines"
			opts.json = opts.json || key == "--json"
		case "--session", "--brew", "--confirmed-machines", "--result-file":
			if !equals {
				i++
				if i == len(args) {
					return opts, fmt.Errorf("%s requires a value", key)
				}
				value = args[i]
			}
			switch key {
			case "--session":
				if !api.ValidSessionName(value) || strings.ContainsRune(value, 0) {
					return opts, fmt.Errorf("invalid session name %q", value)
				}
				opts.sessions = append(opts.sessions, value)
			case "--brew":
				if !filepath.IsAbs(value) {
					return opts, fmt.Errorf("--brew requires an absolute path")
				}
				opts.brew = value
			case "--confirmed-machines":
				if err := json.Unmarshal([]byte(value), &opts.confirmed); err != nil || opts.confirmed == nil {
					return opts, fmt.Errorf("invalid confirmed machines")
				}
			case "--result-file":
				if !filepath.IsAbs(value) {
					return opts, fmt.Errorf("--result-file requires an absolute path")
				}
				opts.resultPath = value
			}
		default:
			return opts, fmt.Errorf("unknown upgrade option: %s", args[i])
		}
	}
	if opts.confirmed != nil && !opts.all {
		return opts, fmt.Errorf("--confirmed-machines requires --all-machines")
	}
	return opts, nil
}

func (r *runner) upgradeCLI(args []string) int {
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h" || args[0] == "help") {
		fmt.Fprintln(r.out(), upgradeHelp)
		return 0
	}
	opts, err := parseUpgrade(args)
	if err != nil {
		return usageErr(r, err.Error()+"\n"+upgradeUsage)
	}
	if r.o.Explicit {
		opts.sessions = append([]string{r.o.Session}, opts.sessions...)
	}
	if len(opts.sessions) == 0 {
		opts.sessions = []string{api.DefaultSession}
	}
	output := r.out()
	if opts.json {
		r.o.Stdout = r.errOut()
	}
	report := api.UpgradeResult{}
	home, err := os.UserHomeDir()
	if err == nil {
		err = r.upgrade(home, opts, &report)
	}
	if opts.json {
		err = errors.Join(err, json.NewEncoder(output).Encode(report))
	}
	if err != nil {
		fmt.Fprintln(r.errOut(), err)
		return 1
	}
	return 0
}

func (r *runner) upgrade(home string, opts upgradeOptions, report *api.UpgradeResult) (err error) {
	plan := opts.confirmed
	var catalogErr error
	if opts.all && plan == nil {
		plan, catalogErr = r.catalog().UpgradeMachines()
	}
	for _, m := range plan {
		report.Machines = append(report.Machines, api.UpgradeMachineResult{Machine: m, Status: api.UpgradeUnstarted})
	}
	report.Machines = append(report.Machines, api.UpgradeMachineResult{
		Machine: api.UpgradeMachine{ID: "local", Label: "Local"}, Status: api.UpgradeUnstarted,
	})
	local := &report.Machines[len(plan)]
	persist := func() error { return saveUpgradeResult(opts.resultPath, report) }
	defer func() {
		err = errors.Join(err, persist())
		printUpgradeResult(r.out(), report, opts.all)
	}()
	if catalogErr != nil {
		local.Reason = catalogErr.Error()
		return fmt.Errorf("read machines: %w", catalogErr)
	}
	if err := persist(); err != nil {
		return err
	}
	entry := filepath.Join(home, ".local", "bin", "ikesu")
	dir := filepath.Join(home, ".local", "lib", "ikesu")
	if err := os.MkdirAll(dir, 0700); err != nil {
		return err
	}
	lock, err := os.OpenFile(filepath.Join(dir, "upgrade.lock"), os.O_CREATE|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := unix.Flock(int(lock.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		if errors.Is(err, unix.EWOULDBLOCK) || errors.Is(err, unix.EAGAIN) {
			return fmt.Errorf("another upgrade is running")
		}
		return fmt.Errorf("lock upgrade: %w", err)
	}
	for i := range plan {
		if err := r.upgradeRemote(&report.Machines[i], persist); err != nil {
			return err
		}
		if err := persist(); err != nil {
			return err
		}
	}
	local.Status = api.UpgradeUnknown
	if err := persist(); err != nil {
		return err
	}
	changed, err := upgradeLocal(home, entry, opts, r.out(), r.errOut(), &local.Before, &local.After)
	if err != nil {
		local.Status, local.Reason = api.UpgradeFailed, err.Error()
		return err
	}
	local.Status, local.Changed = api.UpgradeSucceeded, changed
	return nil
}

func upgradeLocal(home, entry string, opts upgradeOptions, out, warnings io.Writer, before, after *string) (bool, error) {
	var probe string
	defer func() {
		if probe == "" {
			probe, _ = os.Executable()
		}
		fmt.Fprintln(out, "session versions:")
		for _, session := range opts.sessions {
			version, err := upgradePing(probe, session)
			switch {
			case err != nil:
				fmt.Fprintf(out, "  %s: unavailable (%v)\n", session, err)
			case version == "":
				fmt.Fprintf(out, "  %s: not running\n", session)
			default:
				fmt.Fprintf(out, "  %s: %s\n", session, version)
			}
		}
		if *after == "" {
			if version, err := binaryVersion(entry); err == nil {
				*after = version
			}
		}
		fmt.Fprintf(out, "entry version: %s (%s)\n", *after, entry)
	}()
	source, err := filepath.EvalSymlinks(entry)
	if err == nil {
		version, err := binaryVersion(source)
		if err != nil {
			return false, err
		}
		*before = version
		probe, err = retained.RetainRelease(source, version, home)
		if err != nil {
			return false, err
		}
	} else if !os.IsNotExist(err) {
		return false, err
	}
	brew, err := findUpgradeBrew(opts.brew)
	if err != nil {
		return false, err
	}
	latest, err := refreshUpgradeTap(brew)
	if err != nil {
		return false, err
	}
	fmt.Fprintf(out, "tap latest: %s\n", latest)
	command := []string{"install", "kazuph/tap/ikesu"}
	if installed, err := upgradeBrew(brew, "list", "--versions", "ikesu"); err == nil && installed != "" {
		command = []string{"upgrade", "ikesu"}
	}
	if _, err := upgradeBrew(brew, command...); err != nil {
		return false, err
	}
	prefix, err := upgradeBrew(brew, "--prefix", "ikesu")
	if err != nil {
		return false, err
	}
	if !filepath.IsAbs(prefix) {
		return false, fmt.Errorf("brew returned invalid ikesu prefix %q", prefix)
	}
	source, err = filepath.EvalSymlinks(filepath.Join(prefix, "bin", "ikesu"))
	if err != nil {
		return false, err
	}
	version, err := binaryVersion(source)
	if err != nil {
		return false, err
	}
	fmt.Fprintf(out, "brew version: %s (%s)\n", version, source)
	if version != latest {
		return false, fmt.Errorf("tap latest version %s differs from installed executable %s", latest, version)
	}
	target, err := retained.RetainRelease(source, version, home)
	if err != nil {
		return false, err
	}
	if actual, err := binaryVersion(target); err != nil || actual != version {
		return false, fmt.Errorf("retained executable version mismatch: %s (%v)", actual, err)
	}
	probe = target
	fmt.Fprintf(out, "retained: %s (%s)\n", version, target)
	changed := false
	for _, session := range opts.sessions {
		current, err := upgradePing(target, session)
		if err != nil {
			return false, err
		}
		if current == "" || current == version {
			continue
		}
		if _, err := checkedUpgradeCommand(childenv.Command(target, "--session", session, "server", "live-handoff", "--import-exe", target, "--expected-version", version)); err != nil {
			return false, fmt.Errorf("live-handoff failed for %s; remaining sessions and entry unchanged: %w", session, err)
		}
		if current, err = upgradePing(target, session); err != nil || current != version {
			return false, fmt.Errorf("handoff version verification failed for %s: %s (%v)", session, current, err)
		}
		changed = true
	}
	watches := findDecisionWatches(home, warnings)
	if link, err := os.Readlink(entry); err != nil || link != target {
		if err := publishUpgradeEntry(entry, target); err != nil {
			return false, err
		}
		changed = true
	}
	actual, err := binaryVersion(entry)
	if err != nil || actual != version {
		return false, fmt.Errorf("cannot verify updated entry version %q: got %q: %v", version, actual, err)
	}
	*after = actual
	observeDecisionWatches(watches, version, out, warnings)
	restartUpgradedBridges(home, target, version, out, warnings)
	return changed, nil
}

func binaryVersion(path string) (string, error) {
	line, err := checkedUpgradeCommand(childenv.Command(path, "--version"))
	if err != nil {
		return "", err
	}
	version, err := parseUpgradeVersion(line)
	if err != nil {
		return "", fmt.Errorf("%s: %w", path, err)
	}
	return version, nil
}

func parseUpgradeVersion(line string) (string, error) {
	version, ok := strings.CutPrefix(line, "ikesu ")
	if !ok || !releaseVersion.MatchString(version) {
		return "", fmt.Errorf("expected a stable ikesu version, got %q", line)
	}
	return version, nil
}

func checkedUpgradeCommand(cmd *exec.Cmd) (string, error) {
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		return "", fmt.Errorf("%s: %w: %s", strings.Join(cmd.Args, " "), err, strings.TrimSpace(string(out)+stderr.String()))
	}
	return strings.TrimSpace(string(out)), nil
}

var brewFallbackPaths = []string{"/opt/homebrew/bin/brew", "/usr/local/bin/brew", "/home/linuxbrew/.linuxbrew/bin/brew"}

func findUpgradeBrew(explicit string) (string, error) {
	if explicit != "" {
		return explicit, nil
	}
	if path, err := exec.LookPath("brew"); err == nil {
		return path, nil
	}
	for _, path := range brewFallbackPaths {
		if _, err := upgradeBrew(path, "--version"); err == nil {
			return path, nil
		}
	}
	return "", fmt.Errorf("brew not found (searched PATH and %s); specify --brew /absolute/path/to/brew", strings.Join(brewFallbackPaths, ", "))
}

func brewEnvironment(cmd *exec.Cmd) *exec.Cmd {
	cmd.Env = append(cmd.Env, "HOMEBREW_NO_INSTALL_CLEANUP=1", "HOMEBREW_NO_AUTO_UPDATE=1")
	return cmd
}

func upgradeBrew(path string, args ...string) (string, error) {
	return checkedUpgradeCommand(brewEnvironment(childenv.Command(path, args...)))
}

func refreshUpgradeTap(brew string) (string, error) {
	if _, err := upgradeBrew(brew, "tap", "kazuph/tap"); err != nil {
		return "", fmt.Errorf("cannot refresh kazuph/tap: %w", err)
	}
	repository, err := upgradeBrew(brew, "--repository", "kazuph/tap")
	if err != nil {
		return "", fmt.Errorf("cannot locate kazuph/tap: %w", err)
	}
	if !filepath.IsAbs(repository) {
		return "", fmt.Errorf("brew returned invalid kazuph/tap repository %q", repository)
	}
	if _, err := checkedUpgradeCommand(brewEnvironment(childenv.Command("git", "-C", repository, "pull", "--ff-only"))); err != nil {
		return "", fmt.Errorf("cannot refresh kazuph/tap: %w", err)
	}
	raw, err := upgradeBrew(brew, "info", "--json=v2", "kazuph/tap/ikesu")
	if err != nil {
		return "", err
	}
	var metadata struct {
		Formulae []struct {
			Versions struct{ Stable string }
		}
	}
	if json.Unmarshal([]byte(raw), &metadata) != nil || len(metadata.Formulae) != 1 || !releaseVersion.MatchString(metadata.Formulae[0].Versions.Stable) {
		return "", fmt.Errorf("tap did not return a stable ikesu version")
	}
	return metadata.Formulae[0].Versions.Stable, nil
}

func upgradePing(binary, session string) (string, error) {
	cmd := childenv.Command(binary, "--session", session, "server", "ping")
	raw, err := cmd.CombinedOutput()
	var reply struct {
		Error  *api.Error
		Result api.PongResult
	}
	if json.Unmarshal(raw, &reply) == nil {
		if err == nil && reply.Error == nil && reply.Result.Version != "" {
			return reply.Result.Version, nil
		}
		if reply.Error != nil && reply.Error.Code == api.ErrServerNotRunning {
			path := api.APISocket(session, true, nil)
			conn, dialErr := net.DialTimeout("unix", path, 3*time.Second)
			if errors.Is(dialErr, os.ErrNotExist) || errors.Is(dialErr, unix.ECONNREFUSED) {
				return "", nil
			}
			if conn != nil {
				conn.Close()
				return "", fmt.Errorf("server state unknown for %s: ping failed but its socket still accepts connections", session)
			}
			return "", fmt.Errorf("cannot establish server state for %s: %w", session, dialErr)
		}
	}
	return "", fmt.Errorf("server ping failed for %s: %v %s", session, err, strings.TrimSpace(string(raw)))
}

func publishUpgradeEntry(entry, target string) error {
	parent := filepath.Dir(entry)
	if err := os.MkdirAll(parent, 0755); err != nil {
		return err
	}
	dir, err := os.MkdirTemp(parent, ".ikesu-link-")
	if err != nil {
		return err
	}
	defer os.Remove(dir)
	link := filepath.Join(dir, "ikesu")
	if err := os.Symlink(target, link); err != nil {
		return err
	}
	defer os.Remove(link)
	return os.Rename(link, entry)
}
