package core

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"syscall"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/childenv"
)

const watchRetryInterval = 2 * time.Second

// WatchEvent is one decoded JSON line from `ikesu decision watch --all-machines`.
type WatchEvent struct {
	Event    string        `json:"event"`
	Machine  Machine       `json:"machine"`
	Decision *api.Decision `json:"decision,omitempty"`
	Reason   string        `json:"reason,omitempty"`
}

// watchEndWait is how long a watch may take to end its connections.
const watchEndWait = 2 * time.Second

// WatchStream spawns `ikesu decision watch --all-machines` and streams WatchEvents until ctx is cancelled.
func WatchStream(ctx context.Context, ikesuBin string, logFn func(string), onEvent func(WatchEvent)) {
	if logFn == nil {
		logFn = func(string) {}
	}
	for {
		if ctx.Err() != nil {
			return
		}
		err := watchOnce(ctx, ikesuBin, logFn, onEvent)
		if ctx.Err() != nil {
			return
		}
		// watchOnce only returns after the watch process ended.
		logFn(fmt.Sprintf("decision watch が切れました: %v", err))
		logFn("decision watch を再接続します")
		select {
		case <-ctx.Done():
			return
		case <-time.After(watchRetryInterval):
		}
	}
}

func watchOnce(ctx context.Context, ikesuBin string, logFn func(string), onEvent func(WatchEvent)) error {
	ctx, stop := context.WithCancel(ctx)
	defer stop()
	cmd := childenv.CommandContext(ctx, ikesuBin, "decision", "watch", "--all-machines")
	// The watch ends its own SSH connections. Killed at once, it would leave them,
	// and the watches at their other ends, behind.
	cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGTERM) }
	cmd.WaitDelay = watchEndWait
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		return err
	}
	scanner := bufio.NewScanner(stdout)
	scanner.Buffer(make([]byte, 64*1024), 16*1024*1024)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		var ev WatchEvent
		if err := json.Unmarshal([]byte(line), &ev); err != nil {
			limit := min(len(line), 120)
			logFn(fmt.Sprintf("watch の JSON でない行を捨てました: %s", line[:limit]))
			continue
		}
		onEvent(ev)
	}
	scanErr := scanner.Err()
	if scanErr != nil {
		stop() // nobody reads what it writes from here on
	}
	waitErr := cmd.Wait()
	if errText := strings.TrimSpace(stderr.String()); errText != "" {
		for _, l := range strings.Split(errText, "\n") {
			if t := strings.TrimSpace(l); t != "" {
				logFn("watch stderr: " + t)
			}
		}
	}
	if scanErr != nil {
		return scanErr
	}
	if waitErr != nil {
		return fmt.Errorf("decision watch exited (%w)", waitErr)
	}
	return errors.New("decision watch exited (code 0)")
}

// CommandResult holds the stdout, stderr, and exit code of an ikesu CLI subprocess.
type CommandResult struct {
	Code        int
	Interrupted bool
	Stdout      string
	Stderr      string
}

// RunIkesu executes an ikesu CLI subcommand (e.g. decision answer / reach) and captures output.
func RunIkesu(ctx context.Context, ikesuBin string, args ...string) CommandResult {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	cmd := childenv.CommandContext(ctx, ikesuBin, args...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	code := 0
	interrupted := false
	if err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			code = exitErr.ExitCode()
			if ws, ok := exitErr.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
				interrupted = true
			}
		} else {
			code = 1
		}
		if ctx.Err() != nil {
			interrupted = true
		}
		if stderr.Len() == 0 {
			stderr.WriteString(err.Error())
		}
	}
	return CommandResult{
		Code:        code,
		Interrupted: interrupted,
		Stdout:      stdout.String(),
		Stderr:      stderr.String(),
	}
}

// GetDecision fetches the authoritative saved state of a decision from machineID.
func GetDecision(ctx context.Context, ikesuBin, machineID, decisionID string) (api.Decision, error) {
	args := []string{"decision", "get", decisionID}
	if machineID != "" && machineID != "local" {
		args = append(args, "--machine", machineID)
	}
	res := RunIkesu(ctx, ikesuBin, args...)
	if res.Code != 0 {
		msg := strings.TrimSpace(res.Stderr)
		if msg == "" {
			msg = strings.TrimSpace(res.Stdout)
		}
		if msg == "" {
			msg = fmt.Sprintf("decision get exited %d", res.Code)
		}
		return api.Decision{}, errors.New(msg)
	}
	var env struct {
		Result struct {
			Decision *api.Decision `json:"decision"`
		} `json:"result"`
		Decision *api.Decision `json:"decision"`
	}
	if err := json.Unmarshal([]byte(res.Stdout), &env); err == nil {
		if env.Result.Decision != nil {
			return *env.Result.Decision, nil
		}
		if env.Decision != nil {
			return *env.Decision, nil
		}
	}
	var direct api.Decision
	if err := json.Unmarshal([]byte(res.Stdout), &direct); err == nil && direct.DecisionID != "" {
		return direct, nil
	}
	return api.Decision{}, errors.New("invalid decision response")
}
