package cli

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

const browserHelp = `ikesu browser commands:
  ikesu browser open [<url-or-path>] [--side left|right|swap] [--workspace <id>]
  ikesu browser close [--workspace <id>]
  ikesu browser sync open|close --workspace <id>  (report layout without controlling other windows)
  ikesu browser side <left|right|swap> [--workspace <id>]
  ikesu browser url <url-or-path> [--workspace <id>]
  ikesu browser reload [--workspace <id>]
  ikesu browser status [--workspace <id>]
  ikesu browser watch

Targeting:
  Without --workspace, commands act on the calling pane's space (never the active space). Outside a pane, pass --workspace explicitly.

Examples (AI recipes):
  ikesu browser open http://localhost:5173/preview --side left
  ikesu browser open ./docs/report.html --side right
  ikesu browser open ./out                 # a folder: previews of its files, updated live (no gallery HTML needed)
  ikesu browser side swap
  ikesu browser close
`

type browserWatchLine struct {
	Event   string           `json:"event"`
	Action  string           `json:"action,omitempty"`
	Browser api.BrowserState `json:"browser"`
}

func resolveBrowserTargetURL(raw, cwd string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", nil
	}
	lower := strings.ToLower(trimmed)
	if strings.HasPrefix(lower, "http://") || strings.HasPrefix(lower, "https://") || strings.HasPrefix(lower, "file://") {
		return api.NormalizeBrowserURL(trimmed)
	}
	if strings.HasPrefix(trimmed, "~") {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			if trimmed == "~" {
				trimmed = home
			} else if strings.HasPrefix(trimmed, "~/") {
				trimmed = filepath.Join(home, trimmed[2:])
			}
		}
	}
	isPathLike := strings.HasPrefix(trimmed, "/") || strings.HasPrefix(trimmed, "./") || strings.HasPrefix(trimmed, "../")
	if !isPathLike && cwd != "" {
		candidate := filepath.Join(cwd, trimmed)
		if _, err := os.Stat(candidate); err == nil {
			trimmed = candidate
			isPathLike = true
		}
	}
	if isPathLike {
		abs := trimmed
		if !filepath.IsAbs(abs) && cwd != "" {
			abs = filepath.Join(cwd, abs)
		}
		abs = filepath.Clean(abs)
		return (&url.URL{Scheme: "file", Path: abs}).String(), nil
	}
	return api.NormalizeBrowserURL(trimmed)
}

func (r *runner) browserCLI(args []string) int {
	if len(args) == 0 || args[0] == "help" || args[0] == "--help" || args[0] == "-h" {
		fmt.Fprint(r.out(), browserHelp)
		return 0
	}
	cwd, _ := os.Getwd()
	switch args[0] {
	case "status", "close", "reload":
		p := api.BrowserCommandParams{}
		for i := 1; i < len(args); {
			if args[i] != "--workspace" {
				return usageErr(r, browserHelp)
			}
			v, ok := flagValue(args, &i)
			if !ok {
				return usageErr(r, "missing value for --workspace")
			}
			p.WorkspaceID = v
		}
		method := "browser." + args[0]
		return r.printResult("cli:browser:"+args[0], method, p)

	case "sync":
		if len(args) != 4 || (args[1] != "open" && args[1] != "close") || args[2] != "--workspace" || strings.TrimSpace(args[3]) == "" {
			return usageErr(r, browserHelp)
		}
		open := args[1] == "open"
		return r.printResult("cli:browser:sync", api.MethodBrowserSync, api.BrowserCommandParams{WorkspaceID: args[3], Open: &open})

	case "side":
		p := api.BrowserCommandParams{}
		for i := 1; i < len(args); {
			switch args[i] {
			case "--workspace":
				v, ok := flagValue(args, &i)
				if !ok {
					return usageErr(r, "missing value for --workspace")
				}
				p.WorkspaceID = v
			default:
				if strings.HasPrefix(args[i], "-") || p.Side != "" {
					return usageErr(r, browserHelp)
				}
				p.Side = args[i]
				i++
			}
		}
		if p.Side == "" {
			return usageErr(r, browserHelp)
		}
		return r.printResult("cli:browser:side", api.MethodBrowserSide, p)

	case "url":
		p := api.BrowserCommandParams{}
		for i := 1; i < len(args); {
			switch args[i] {
			case "--workspace":
				v, ok := flagValue(args, &i)
				if !ok {
					return usageErr(r, "missing value for --workspace")
				}
				p.WorkspaceID = v
			default:
				if strings.HasPrefix(args[i], "-") || p.URL != "" {
					return usageErr(r, browserHelp)
				}
				normalized, err := resolveBrowserTargetURL(args[i], cwd)
				if err != nil {
					return usageErr(r, err.Error())
				}
				p.URL = normalized
				i++
			}
		}
		if p.URL == "" {
			return usageErr(r, browserHelp)
		}
		return r.printResult("cli:browser:url", api.MethodBrowserURL, p)

	case "open":
		p := api.BrowserCommandParams{}
		for i := 1; i < len(args); {
			switch args[i] {
			case "--side":
				v, ok := flagValue(args, &i)
				if !ok {
					return usageErr(r, "missing value for --side")
				}
				p.Side = v
			case "--workspace":
				v, ok := flagValue(args, &i)
				if !ok {
					return usageErr(r, "missing value for --workspace")
				}
				p.WorkspaceID = v
			default:
				if strings.HasPrefix(args[i], "-") || p.URL != "" {
					return usageErr(r, browserHelp)
				}
				normalized, err := resolveBrowserTargetURL(args[i], cwd)
				if err != nil {
					return usageErr(r, err.Error())
				}
				p.URL = normalized
				i++
			}
		}
		return r.printResult("cli:browser:open", api.MethodBrowserOpen, p)

	case "watch":
		if len(args) != 1 {
			return usageErr(r, "usage: ikesu browser watch")
		}
		return r.browserWatch()

	default:
		return usageErr(r, browserHelp)
	}
}

func (r *runner) browserWatch() int {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGINT, syscall.SIGTERM, syscall.SIGPIPE)
	defer signal.Stop(signals)
	go func() {
		select {
		case <-signals:
			cancel()
		case <-ctx.Done():
		}
	}()

	stopPipe := watchOutputClosed(r.out(), cancel)
	defer stopPipe()

	lines := make(chan browserWatchLine, 16)
	done := make(chan struct{})
	go func() {
		defer close(done)
		delay := time.Duration(0)
		for ctx.Err() == nil {
			started := time.Now()
			_ = r.watchBrowserConnection(ctx, lines)
			if ctx.Err() != nil {
				return
			}
			if time.Since(started) >= decisionRetryStable {
				delay = 0
			}
			delay = watchRetry(delay, false)
			if !waitDecisionRetry(ctx, delay) {
				return
			}
		}
	}()
	defer func() { cancel(); <-done }()

	encoder := json.NewEncoder(r.out())
	for {
		select {
		case <-ctx.Done():
			return 0
		case line := <-lines:
			if err := encoder.Encode(line); err != nil {
				cancel()
				return 0
			}
			if f, ok := r.out().(interface{ Flush() error }); ok {
				if err := f.Flush(); err != nil {
					cancel()
					return 0
				}
			}
		}
	}
}

func (r *runner) watchBrowserConnection(ctx context.Context, lines chan<- browserWatchLine) error {
	dialer := net.Dialer{Timeout: 3 * time.Second}
	conn, err := dialer.DialContext(ctx, "unix", r.socketPath())
	if err != nil {
		return err
	}
	defer conn.Close()

	finished := make(chan struct{})
	defer close(finished)
	go func() {
		select {
		case <-ctx.Done():
			conn.Close()
		case <-finished:
		}
	}()

	subReq := api.Request{
		ID:     "cli:browser:watch",
		Method: api.MethodEventsSubscribe,
		Params: api.MarshalParams(api.EventsSubscribeParams{
			Subscriptions: []api.Subscription{{Type: "browser.updated"}},
		}),
	}
	if err := api.WriteRequest(conn, subReq); err != nil {
		return err
	}
	reader := bufio.NewReader(conn)
	resp, err := api.ReadResponse(reader)
	if err != nil {
		return err
	}
	if resp.Err != nil {
		return resp.Err
	}

	rawStatus, err := r.request("cli:browser:watch:status", api.MethodBrowserStatus, api.BrowserCommandParams{Global: true})
	if err != nil {
		return err
	}
	var statusResp api.Response
	if err := json.Unmarshal(rawStatus, &statusResp); err != nil {
		return err
	}
	if statusResp.Err != nil {
		return statusResp.Err
	}
	var statusResult api.BrowserStatusResult
	if err := json.Unmarshal(statusResp.Result, &statusResult); err != nil {
		return err
	}
	snapshotRev := statusResult.Browser.Revision
	select {
	case lines <- browserWatchLine{Event: "snapshot", Action: "snapshot", Browser: statusResult.Browser}:
	case <-ctx.Done():
		return ctx.Err()
	}

	for {
		raw, err := reader.ReadBytes('\n')
		if err != nil {
			return err
		}
		var env api.EventEnvelope
		if json.Unmarshal(raw, &env) != nil || env.Event != "browser_updated" {
			continue
		}
		var ev api.BrowserEvent
		if json.Unmarshal(env.Data, &ev) != nil {
			continue
		}
		if ev.Browser.Revision <= snapshotRev {
			continue
		}
		snapshotRev = ev.Browser.Revision
		select {
		case lines <- browserWatchLine{Event: "updated", Action: ev.Action, Browser: ev.Browser}:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
}
