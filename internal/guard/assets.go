package guard

import (
	"encoding/json"
	"fmt"
	"github.com/kazuph/ikesu/internal/childenv"
	"github.com/kazuph/ikesu/internal/filewatch"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type Marker struct {
	OutsidePane bool    `json:"-"`
	Pane        string  `json:"pane_id"`
	Agent       string  `json:"agent"`
	Cwd         string  `json:"launch_cwd"`
	Workspace   string  `json:"workspace_id"`
	Tab         string  `json:"tab_id"`
	Socket      string  `json:"socket"`
	Mode        string  `json:"mode"`
	ProbePath   string  `json:"probe_path,omitempty"`
	Policy      *Config `json:"-"`
}

// A quiet pane is polled on its existing cwd cadence, so the effective upper
// bound is this interval plus one foreground-process check interval (1.5s).
const guardAncestorCheckInterval = 5 * time.Second

type Assets struct {
	mu                                      sync.Mutex
	Root, Pane, Bin, MarkerPath, Executable string
	Config                                  Config
	pathWatch                               *filewatch.Watcher //nolint:unused // used by watch_darwin.go
	watchChanges                            func()
	watchInstalled                          bool
	watchGeneration                         atomic.Uint64
	checkedGeneration                       uint64
	checkedAt                               time.Time
	checkedConfig                           Config
	intactChecks                            uint64
	checkedAssets                           map[string]os.FileInfo
	checkedMeta                             Marker
	checkedNative                           executableIdentity
	native                                  executableIdentity
	nativeErr                               error
	meta                                    Marker
	active                                  string
	closed                                  bool
	injected, prompt                        bool
	mode, unsupported, issue                string
	issueText                               atomic.Pointer[string]
}

func quote(s string) string { return "'" + strings.ReplaceAll(s, "'", "'\\''") + "'" }
func NewAssets(root, pane, exe string, c Config) *Assets {
	return newAssets(root, pane, exe, c, os.Stat)
}

func newAssets(root, pane, exe string, c Config, stat func(string) (os.FileInfo, error)) *Assets {
	a := &Assets{Root: root, Pane: pane, Bin: filepath.Join(root, "guard", "bin", pane), MarkerPath: filepath.Join(root, "guard", "agent-panes", pane+".json"), Executable: exe, Config: c}
	if info, err := stat(exe); err == nil {
		a.native, a.nativeErr = executableFileIdentity(info)
	}
	return a
}

// Paths returns the immutable root and marker locations of these assets.
func (a *Assets) Paths() (root, marker string) {
	return a.Root, a.MarkerPath
}

func (a *Assets) Prepare(env []string, cwd string) ([]string, error) {
	m := EnvMap(env)
	a.meta = Marker{Pane: m["IKESU_PANE_ID"], Cwd: cwd, Workspace: m["IKESU_WORKSPACE_ID"], Tab: m["IKESU_TAB_ID"], Socket: m["IKESU_SOCKET_PATH"], Mode: a.Config.EffectiveMode()}
	if !a.Config.Active() {
		return env, nil
	}
	if a.nativeErr != nil {
		return nil, a.nativeErr
	}
	if m["IKESU_PANE_ID"] == "" {
		return env, nil
	}
	if !has([]string{"record", "enforce"}, a.Config.EffectiveMode()) || a.Config.Timeout() <= 0 {
		return nil, fmt.Errorf("invalid guard mode or timeout")
	}
	for _, cmd := range a.Config.Commands() {
		if cmd == "" || filepath.Base(cmd) != cmd || strings.ContainsAny(cmd, "\n\r\t '$;(){}") {
			return nil, fmt.Errorf("invalid guard target: %q", cmd)
		}
	}
	if err := a.validateManaged(true); err != nil {
		return nil, err
	}
	if e := os.MkdirAll(a.Bin, 0700); e != nil {
		return nil, e
	}
	if e := os.MkdirAll(filepath.Dir(a.MarkerPath), 0700); e != nil {
		return nil, e
	}
	// A newly spawned pane must never inherit a previous pane's marker.
	if e := a.remove(); e != nil {
		return nil, e
	}
	a.meta = Marker{Pane: m["IKESU_PANE_ID"], Cwd: cwd, Workspace: m["IKESU_WORKSPACE_ID"], Tab: m["IKESU_TAB_ID"], Socket: m["IKESU_SOCKET_PATH"], Mode: a.Config.EffectiveMode(), ProbePath: trustedProbePath(EnvMap(childenv.Scrub(env))["PATH"])}
	m["IKESU_GUARD_BIN"] = a.Bin
	m["IKESU_GUARD_MARKER"] = a.MarkerPath
	m["IKESU_GUARD_LAUNCH_CWD"] = cwd
	m["IKESU_GUARD_EXECUTABLE"] = a.RuntimePath()
	if a.Config.EffectiveMode() == "enforce" {
		m["IKESU_GUARD_ENFORCING"] = "1"
	} else {
		delete(m, "IKESU_GUARD_ENFORCING")
	}
	m["PATH"] = a.Bin + string(os.PathListSeparator) + m["PATH"]
	shellDir := filepath.Join(a.Root, "guard", "shell", a.Pane)
	if e := os.MkdirAll(shellDir, 0700); e != nil {
		return nil, e
	}
	if e := a.prepareStartup(m, shellDir); e != nil {
		return nil, e
	}
	a.injected, a.mode = true, a.Config.EffectiveMode()

	return environment(m), nil
}

// Pin identity at the generated entry point, before the CLI sees the caller's
// environment, including the server socket captured when the assets are published.
func (a *Assets) identity() string {
	return "IKESU_GUARD_MARKER=" + quote(a.MarkerPath) + " IKESU_PANE_ID=" + quote(a.meta.Pane) + " IKESU_SOCKET_PATH=" + quote(a.meta.Socket) + " IKESU_SOCKET_PATH_EXPLICIT=1"
}
func (a *Assets) invocation() string {
	return a.identity() + " " + quote(a.RuntimePath())
}
func (a *Assets) shellActive() string {
	if len(a.Config.Commands()) == 0 {
		return "-e " + quote(a.MarkerPath)
	}
	return "-e " + quote(a.MarkerPath) + " || -e " + quote(filepath.Join(a.Bin, a.Config.Commands()[0]))
}
func (a *Assets) shellFunctions() string {
	return a.shellCore() + a.shellWrappers()
}

// shellCore defines the forwarding functions. Each sets a local flag first so
// the DEBUG hook can tell its own lines from a trap that runs in its frame.
func (a *Assets) shellCore() string {
	if len(a.Config.Commands()) == 0 {
		return ""
	}
	// 行の判定を省いた行（近道）から呼ばれたときは、IKESU_GUARD_STOP_SHELL に非対話シェルの
	// PID を渡す。guard exec は判定で止めたとき、そのシェルを止める（行の判定で止めたときと同じ）。
	// 止めた理由を標準出力へ写すかどうかは、guard exec が IKESU_GUARD_STDOUT_ID で決める
	// （引数で渡すと、旧版の ikesu へ戻したときに包み関数が全部失敗するため）。
	return fmt.Sprintf(`_ikesu_guard_plain_pending=
_ikesu_guard_forward() {
 local _ikesu_guard_in_wrapper=1
 local _ikesu_guard_stop_shell=
 if [[ ${_ikesu_guard_plain_pending-} == 1 && $- != *i* ]]; then _ikesu_guard_stop_shell=$$; fi
 _ikesu_guard_plain_pending=
 if [[ %s ]]; then
  if [[ -n "${BASH_VERSION:-}" && ${_ikesu_guard_reason_name+x} ]]; then
   (
    set +o functrace
%s    IKESU_GUARD_STOP_SHELL=$_ikesu_guard_stop_shell %s guard exec --via shell-func -- "$@"
   ) || return $?
  else IKESU_GUARD_STOP_SHELL=$_ikesu_guard_stop_shell %s guard exec --via shell-func -- "$@"; fi
 else builtin command "$@"; fi
}
_ikesu_guard_command() {
 local _ikesu_guard_in_wrapper=1
 if [[ "${1:-}" != -* ]]; then
 case "${1:-}" in %s) _ikesu_guard_forward "$@" || return $?; return 0;; esac
 fi
 builtin command "$@"
}
`, a.shellActive(), bashRequestReasonRestore, a.invocation(), a.invocation(), strings.Join(a.Config.Commands(), "|"))
}

// shellWrappers defines the user-facing names unless the user already has them.
func (a *Assets) shellWrappers() string {
	var b strings.Builder
	for _, cmd := range a.Config.Commands() {
		fmt.Fprintf(&b, `if ! typeset -f %s >/dev/null 2>&1 && ! alias %s >/dev/null 2>&1; then
function %s { _ikesu_guard_forward %s "$@" || return $?; }
fi
`, quote(cmd), quote(cmd), cmd, quote(cmd))
	}
	if len(a.Config.Commands()) > 0 {
		b.WriteString(`if ! typeset -f command >/dev/null 2>&1 && ! alias command >/dev/null 2>&1; then
command() { _ikesu_guard_command "$@" || return $?; }
fi
`)
	}
	return b.String()
}

func (a *Assets) lineHook() string {
	return fmt.Sprintf(`
if [[ -o interactive ]]; then
 _ikesu_guard_accept_line() {
  if [[ %s ]]; then
   %s guard line --via accept-line -- "${BUFFER-}" || { zle redisplay; return 0; }
  fi
  zle .accept-line
 }
 if ! zle -l accept-line >/dev/null 2>&1; then zle -N accept-line _ikesu_guard_accept_line; fi
fi
`, a.shellActive(), a.invocation())
}

func (a *Assets) Sync(agent string) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	generation := a.watchGeneration.Load()
	configChanged := !reflect.DeepEqual(a.Config, a.checkedConfig)
	identityChanged := !reflect.DeepEqual(a.meta, a.checkedMeta) || a.native != a.checkedNative
	changed := generation != a.checkedGeneration
	due := time.Since(a.checkedAt) >= guardAncestorCheckInterval
	if agent != "" && a.active == agent && a.issue == "" && a.watchInstalled && !changed && !configChanged && !identityChanged && !due {
		return nil
	}
	if agent != "" && a.active == agent && a.issue == "" && a.watchInstalled && !configChanged && !identityChanged && a.checkedAssets != nil {
		// Ancestor notifications include changes belonging to other panes.
		// Keep ancestor and executable trust checks at their existing deadline.
		if a.validateManaged(true) == nil && a.coverageReason() == "" {
			if a.unchangedCheckedAssets(generation) {
				if changed {
					a.refreshChanges()
				}
				if a.watchInstalled {
					a.checkedGeneration = generation
					if due {
						a.checkedAt = time.Now()
					}
					return nil
				}
			}
		}
	}
	before, snapshotOK := a.assetSnapshot()
	oldAgent := a.active
	err := a.sync(agent)
	if changed || configChanged || oldAgent != a.active || !a.watchInstalled {
		a.refreshChanges()
	}
	if err == nil && a.issue == "" {
		a.checkedAt = time.Now()
		a.checkedGeneration = generation
		a.checkedConfig = cloneConfig(a.Config)
		a.checkedMeta, a.checkedNative = a.meta, a.native
		a.checkedAssets = nil
		if after, ok := a.assetSnapshot(); snapshotOK && ok && sameAssetSnapshot(before, after) && a.watchGeneration.Load() == generation {
			a.checkedAssets = after
		}
	} else {
		a.checkedAt = time.Time{}
		a.checkedAssets = nil
	}
	return err
}

func cloneConfig(c Config) Config {
	if c.Enabled != nil {
		v := *c.Enabled
		c.Enabled = &v
	}
	if c.AskTimeoutSeconds != nil {
		v := *c.AskTimeoutSeconds
		c.AskTimeoutSeconds = &v
	}
	if c.Targets != nil {
		c.Targets = append([]string{}, c.Targets...)
	}
	if c.DangerWords != nil {
		c.DangerWords = append([]string{}, c.DangerWords...)
	}
	if c.ProtectedPatterns != nil {
		c.ProtectedPatterns = append([]string{}, c.ProtectedPatterns...)
	}
	if c.WranglerAllow != nil {
		c.WranglerAllow = append([]string{}, c.WranglerAllow...)
	}
	if c.AWSSpaceProfiles != nil {
		c.AWSSpaceProfiles = append([]string{}, c.AWSSpaceProfiles...)
	}
	return c
}
func (a *Assets) sync(agent string) error {
	return a.syncWithRuntime(agent, false)
}

func (a *Assets) syncWithRuntime(agent string, runtimePublished bool) error {
	if a.closed {
		return nil
	}
	if agent == "" || !a.Config.Active() {
		a.active = ""
		return a.clearCoverage()
	}
	if err := a.validateManaged(true); err != nil {
		return a.setIssue(err.Error())
	}
	reason := a.coverageReason()
	if reason != "" {
		_ = a.remove()
		return a.setIssue(reason)
	}
	if a.active == agent && a.intact() {
		return a.setIssue("")
	}
	if e := os.MkdirAll(a.Bin, 0700); e != nil {
		return a.setIssue(e.Error())
	}
	if e := os.MkdirAll(filepath.Dir(a.MarkerPath), 0700); e != nil {
		return a.setIssue(e.Error())
	}
	if !runtimePublished {
		if err := os.MkdirAll(filepath.Dir(a.RuntimePath()), 0700); err != nil {
			return a.setIssue(err.Error())
		}
		if err := a.publishRuntime(); err != nil {
			return a.setIssue(err.Error())
		}
	}
	// Publish only after all forwarding entries exist. Repair deleted assets
	// even when the detected agent has not changed.
	for _, cmd := range a.Config.Commands() {
		s := shimScript(a.identity(), a.RuntimePath(), cmd)
		path := filepath.Join(a.Bin, cmd)
		if e := writeGenerated(path, []byte(s), 0700); e != nil {
			_ = a.remove()
			return a.setIssue(e.Error())
		}
	}
	policy := a.Config
	a.meta.Agent, a.meta.Mode, a.meta.Policy = agent, a.Config.EffectiveMode(), &policy
	b, e := json.Marshal(struct {
		Marker
		Policy *Config `json:"guard_config"`
	}{a.meta, &policy})
	if e != nil {
		return a.setIssue(e.Error())
	}
	tmp, e := os.CreateTemp(filepath.Dir(a.MarkerPath), ".marker-")
	if e != nil {
		return a.setIssue(e.Error())
	}
	defer os.Remove(tmp.Name())
	_, e = tmp.Write(b)
	ce := tmp.Close()
	if e != nil {
		return a.setIssue(e.Error())
	}
	if ce != nil {
		return a.setIssue(ce.Error())
	}
	if e = os.Rename(tmp.Name(), a.MarkerPath); e != nil {
		return a.setIssue(e.Error())
	}
	a.active = agent
	return a.setIssue("")
}

func (a *Assets) remove() error {
	if err := a.validateManaged(false); err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	if e := os.Remove(a.MarkerPath); e != nil && !os.IsNotExist(e) {
		return e
	}
	entries, e := os.ReadDir(a.Bin)
	if os.IsNotExist(e) {
		return nil
	}
	if e != nil {
		return e
	}
	for _, f := range entries {
		if e = os.Remove(filepath.Join(a.Bin, f.Name())); e != nil {
			return e
		}
	}
	return nil
}
func (a *Assets) Close() error {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.stopChanges()
	a.active = ""
	a.closed = true
	// Descendants can outlive the pane and still carry its generated PATH.
	// Keep the forwarding entries so those descendants continue to reach guard.
	if err := a.validateManaged(false); err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	if err := os.Remove(a.MarkerPath); err != nil && !os.IsNotExist(err) {
		return err
	}
	return a.setIssue("")
}

// RestoreInherited removes a previous pane's generated shell chain before
// another pane gets its own identity. Its original user environment survives.
func RestoreInherited(env []string) []string {
	return childenv.Scrub(env)
}
