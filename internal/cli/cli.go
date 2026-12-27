// Package cli implements the non-interactive ikesu subcommands (pane,
// workspace, tab, server stop). Each command sends one request to the
// session's API socket and prints the raw response, matching herdr's CLI
// conventions: success responses go to stdout, errors to stderr, and
// silent "ok" commands print nothing.
package cli

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/distribution"
)

// Options configures a CLI invocation.
type Options struct {
	// Session selects the session directory; "" means the default session.
	Session string
	Version string
	// Explicit reports whether --session was given on the command line.
	// Explicit sessions ignore the IKESU_SOCKET_PATH pane override.
	Explicit bool
	Stdout   io.Writer
	Stderr   io.Writer
	// Getenv overrides environment lookup (tests); nil uses os.Getenv.
	Getenv func(string) string
	// Pid overrides the caller process id for pane.current; 0 = os.Getpid().
	Pid uint32
}

func (o Options) getenv(key string) string {
	if o.Getenv == nil {
		return os.Getenv(key)
	}
	return o.Getenv(key)
}

func (o Options) pid() uint32 {
	if o.Pid != 0 {
		return o.Pid
	}
	return uint32(os.Getpid())
}

func (o Options) stdout() io.Writer {
	if o.Stdout != nil {
		return o.Stdout
	}
	return os.Stdout
}

func (o Options) stderr() io.Writer {
	if o.Stderr != nil {
		return o.Stderr
	}
	return os.Stderr
}

// Run executes one CLI command and returns its exit code.
func Run(args []string, o Options) int {
	if o.Session == "" {
		o.Session = api.DefaultSession
	}
	if !o.Explicit {
		socket := api.APISocket(o.Session, false, o.getenv)
		name := filepath.Base(filepath.Dir(socket))
		if api.ValidSessionName(name) && socket == api.APISocket(name, true, o.getenv) {
			o.Session = name
		}
	}
	r := &runner{o: o}
	if len(args) == 0 {
		fmt.Fprintln(r.errOut(), "usage: ikesu <pane|workspace|tab|server|send|inbox|msg|run|log|agent> <command> ...")
		return 2
	}
	switch args[0] {
	case "tb":
		return r.distributionCLI(distribution.TerminalBrowser, args[1:])
	case "mac-dialog":
		return r.distributionCLI(distribution.MacDialog, args[1:])
	case "session":
		return r.sessionCLI(args[1:])
	case "status":
		return r.statusCLI(args[1:])
	case "guard":
		return r.guardCLI(args[1:])
	case "decision":
		return r.decisionCLI(args[1:])
	case "browser":
		return r.browserCLI(args[1:])
	case "bridge":
		return r.bridgeCLI(args[1:])
	case "config":
		return r.configCLI(args[1:])
	case "wait":
		return r.waitCLI(args[1:])
	case "plugin":
		return r.pluginCLI(args[1:])
	case "sidebar":
		return r.sidebarCLI(args[1:])
	case "machine":
		return r.machineCLI(args[1:])
	case "upgrade":
		return r.upgradeCLI(args[1:])
	case "pane":
		return r.pane(args[1:])
	case "worktree":
		return r.worktree(args[1:])
	case "workspace":
		return r.workspace(args[1:])
	case "tab":
		return r.tab(args[1:])
	case "server":
		return r.server(args[1:])
	case "send":
		return r.sendCLI(args[1:])
	case "inbox":
		return r.inboxCLI(args[1:])
	case "msg":
		return r.msgCLI(args[1:])
	case "run":
		return r.runCLI(args[1:])
	case "log":
		return r.logCLI(args[1:])
	case "agent":
		return r.agentCLI(args[1:])
	case "help", "--help", "-h":
		return r.helpCLI()
	case "__pane-run":
		return r.paneRunWrapper(args[1:])
	default:
		fmt.Fprintf(r.errOut(), "unknown command: %s\n", args[0])
		return 2
	}
}

type runner struct {
	o Options
	// guardExecStarted は、guard exec が判定を通してコマンドを走らせに行ったか（走らせられなかった
	// 失敗を、判定で止めたことと見分ける）。
	guardExecStarted bool
}

func (r *runner) out() io.Writer    { return r.o.stdout() }
func (r *runner) errOut() io.Writer { return r.o.stderr() }

func (r *runner) socketPath() string {
	return api.APISocket(r.o.Session, r.o.Explicit, r.o.getenv)
}

const requestTimeout = 15 * time.Second

// liveHandoffTimeout bounds server.live_handoff. The server bounds each
// stage at 30 s (accepted input, the session-ledger wait, the transfer,
// the final message), then flushes display clients; past this the request
// fails closed and the server's own deadlines roll the handoff back.
var liveHandoffTimeout = 3 * time.Minute

// request sends one API request and returns the raw response line. Any
// transport failure is converted into a server_not_running error response,
// matching herdr's CLI behavior.
func (r *runner) request(id, method string, params any) ([]byte, error) {
	return r.requestBefore(id, method, params, time.Time{})
}

func (r *runner) callerPaneID() string {
	paneID := strings.TrimSpace(r.o.getenv("IKESU_PANE_ID"))
	if paneID == "" {
		return ""
	}
	if r.o.Explicit {
		inheritedSocket := strings.TrimSpace(r.o.getenv("IKESU_SOCKET_PATH"))
		if inheritedSocket == "" || filepath.Clean(r.socketPath()) != filepath.Clean(inheritedSocket) {
			return ""
		}
	}
	return paneID
}

func (r *runner) requestBefore(id, method string, params any, deadline time.Time) ([]byte, error) {
	dialTimeout := 3 * time.Second
	if !deadline.IsZero() {
		remaining := time.Until(deadline)
		if remaining <= 0 {
			return nil, os.ErrDeadlineExceeded
		}
		if remaining < dialTimeout {
			dialTimeout = remaining
		}
	}
	conn, err := net.DialTimeout("unix", r.socketPath(), dialTimeout)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	if method == api.MethodServerLiveHandoff {
		if limit := time.Now().Add(liveHandoffTimeout); deadline.IsZero() || limit.Before(deadline) {
			deadline = limit
		}
	}
	if deadline.IsZero() {
		deadline = time.Now().Add(requestTimeout)
	}
	_ = conn.SetDeadline(deadline)
	if method == api.MethodServerProfile || method == api.MethodPaneWaitForOutput || method == api.MethodDecisionWait {
		_ = conn.SetDeadline(time.Time{})
	}
	if method == api.MethodAgentPrompt {
		if p, ok := params.(api.AgentPromptParams); ok && p.Wait != nil {
			_ = conn.SetDeadline(time.Time{})
		}
	}
	if err := api.WriteRequest(conn, api.Request{
		ID:           id,
		Method:       method,
		Params:       api.MarshalParams(params),
		CallerPaneID: r.callerPaneID(),
	}); err != nil {
		return nil, err
	}
	rd := bufio.NewReader(conn)
	line, err := readRawLine(rd)
	if err != nil {
		return nil, err
	}
	return line, nil
}

// serverNotRunning synthesizes the same error shape herdr prints when the
// API socket is unreachable.
func (r *runner) serverNotRunning(id string) []byte {
	socket := r.socketPath()
	start := "ikesu"
	if r.o.Explicit && r.o.Session != "" {
		start = "ikesu --session " + r.o.Session
	}
	resp := api.Failure(id, api.ErrServerNotRunning,
		fmt.Sprintf("no ikesu server is running at %s; run `%s` to start or attach it", socket, start))
	raw, _ := json.Marshal(resp)
	return raw
}

// printResult sends a request and prints the raw response: errors go to
// stderr with exit 1, successes to stdout with exit 0.
func (r *runner) printResult(id, method string, params any) int {
	raw, err := r.request(id, method, params)
	if err != nil {
		raw = r.serverNotRunning(id)
	}
	var resp api.Response
	if err := json.Unmarshal(raw, &resp); err != nil {
		fmt.Fprintf(r.errOut(), "ikesu: invalid server response: %v\n", err)
		return 1
	}
	if resp.Err != nil {
		fmt.Fprintln(r.errOut(), string(raw))
		return 1
	}
	fmt.Fprintln(r.out(), string(raw))
	return 0
}

// sendOK sends a request that succeeds silently (herdr's send_ok_request):
// nothing is printed on success.
func (r *runner) sendOK(method string, params any) int {
	raw, err := r.request("cli:request", method, params)
	if err != nil {
		raw = r.serverNotRunning("cli:request")
	}
	var resp api.Response
	if err := json.Unmarshal(raw, &resp); err != nil {
		fmt.Fprintf(r.errOut(), "ikesu: invalid server response: %v\n", err)
		return 1
	}
	if resp.Err != nil {
		fmt.Fprintln(r.errOut(), string(raw))
		return 1
	}
	return 0
}

// currentPaneID resolves the caller's pane via pane.current.
func (r *runner) currentPaneID(callerPaneID *string) (string, error) {
	pid := r.o.pid()
	raw, err := r.request("cli:pane:current", api.MethodPaneCurrent, api.PaneCurrentParams{
		CallerPaneID:    callerPaneID,
		CallerProcessID: &pid,
	})
	if err != nil {
		raw = r.serverNotRunning("cli:pane:current")
	}
	var resp api.Response
	if err := json.Unmarshal(raw, &resp); err != nil {
		return "", err
	}
	if resp.Err != nil {
		return "", resp.Err
	}
	var res api.PaneCurrentResult
	if err := json.Unmarshal(resp.Result, &res); err != nil {
		return "", err
	}
	if res.Pane.PaneID == "" {
		return "", fmt.Errorf("pane.current response did not include pane id")
	}
	return res.Pane.PaneID, nil
}

// envPaneID returns the IKESU_PANE_ID set inside ikesu panes.
func (r *runner) envPaneID() string {
	return strings.TrimSpace(r.o.getenv("IKESU_PANE_ID"))
}

func usageErr(r *runner, usage string) int {
	fmt.Fprintln(r.errOut(), usage)
	return 2
}

func flagValue(args []string, i *int) (string, bool) {
	if *i+1 >= len(args) {
		return "", false
	}
	v := args[*i+1]
	*i += 2
	return v, true
}

func parseFloatFlag(flag, value string) (float64, error) {
	n, err := strconv.ParseFloat(value, 64)
	if err != nil || !isFinite(n) {
		return 0, fmt.Errorf("invalid value for %s: %s", flag, value)
	}
	return n, nil
}

func isFinite(f float64) bool {
	return f == f && f <= 1e308 && f >= -1e308
}

// readRawLine reads one newline-terminated JSON line and returns the bytes
// without the trailing newline.
func readRawLine(r *bufio.Reader) ([]byte, error) {
	line, err := r.ReadBytes('\n')
	if err != nil {
		return nil, err
	}
	return line[:len(line)-1], nil
}

func parseNavDirection(value string) (string, error) {
	switch value {
	case "left", "right", "up", "down":
		return value, nil
	default:
		return "", fmt.Errorf("invalid direction %q (want left|right|up|down)", value)
	}
}
