package cli

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"maps"
	"net"
	"os"
	"os/signal"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/machine"
	"github.com/kazuph/ikesu/internal/platform"
	"golang.org/x/sys/unix"
)

// Retry bounds reuse saved-endpoint supervision (SPEC G11 P4).
const decisionRetryInitial = 500 * time.Millisecond
const decisionRetryLimit = 120 * time.Second
const decisionRetryStable = 60 * time.Second
const decisionAuthRetry = 10 * time.Minute // SPEC G9 watch authentication delay.

type decisionMachine struct {
	ID    string `json:"id"`
	Label string `json:"label"`
}
type decisionWatchLine struct {
	Event    string          `json:"event"`
	Machine  decisionMachine `json:"machine"`
	Decision *api.Decision   `json:"decision,omitempty"`
	Reason   string          `json:"reason,omitempty"`
}

func recoverDelivery(previous, current api.Decision) api.Decision {
	if current.Delivery != nil {
		switch current.Delivery.Status {
		case "pending", "delivered", "failed":
			return current
		}
	}
	if previous.Delivery != nil {
		copy := *previous.Delivery
		copy.Status, copy.Reason = "failed", "サーバーの再起動"
		current.Delivery = &copy
	}
	return current
}

func decisionWatchEvent(kind string, d api.Decision, seen map[string]string) (string, error) {
	switch kind {
	case "decision_created":
		if _, known := seen[d.DecisionID]; known {
			return "", nil
		}
		if d.Status != "pending" {
			return "", fmt.Errorf("created decision is not pending")
		}
		return "created", nil
	case "decision_resolved":
		if seen[d.DecisionID] == d.Status {
			return "", nil
		}
		switch d.Status {
		case "answered", "expired", "cancelled":
		default:
			return "", fmt.Errorf("resolved decision is still pending")
		}
		return "resolved", nil
	}
	return "", nil
}

func watchRetry(previous time.Duration, auth bool) time.Duration {
	if auth {
		return decisionAuthRetry
	}
	if previous == 0 {
		return decisionRetryInitial
	}
	return min(decisionRetryLimit, previous*2)
}
func waitDecisionRetry(ctx context.Context, delay time.Duration) bool {
	timer := time.NewTimer(delay)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-timer.C:
		return true
	}
}
func sendWatch(ctx context.Context, lines chan<- decisionWatchLine, line decisionWatchLine) bool {
	select {
	case lines <- line:
		return true
	case <-ctx.Done():
		return false
	}
}

func (r *runner) decisionWatch(args []string) int {
	all := false
	if len(args) == 1 && args[0] == "--all-machines" {
		all = true
	} else if len(args) != 0 {
		return usageErr(r, "usage: ikesu decision watch [--all-machines]")
	}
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
	if session, err := strconv.Atoi(os.Getenv(machine.EndWithEnv)); err == nil && session > 0 {
		go endWithProcess(ctx, session, lookAtProcess, decisionSessionInterval, cancel)
	}
	lines := make(chan decisionWatchLine)
	var workers sync.WaitGroup
	workers.Add(1)
	go func() { defer workers.Done(); r.watchLocal(ctx, lines) }()
	if all {
		workers.Add(1)
		go func() { defer workers.Done(); r.watchRemoteMachines(ctx, lines) }()
	}
	defer func() { cancel(); workers.Wait() }()
	encoder := json.NewEncoder(r.out())
	var checkEntry <-chan time.Time
	entry, watchUpgrade := currentDecisionWatchEntry(r.o.Version)
	if watchUpgrade {
		ticker := time.NewTicker(decisionWatchUpgradeInterval)
		defer ticker.Stop()
		checkEntry = ticker.C
	}
	for {
		select {
		case <-ctx.Done():
			return 0
		case <-checkEntry:
			// Only the server manages delivery. The successor will read its
			// current state, and this loop has already flushed any line it wrote.
			if entry.changed(ctx) {
				return 0
			}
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

const decisionCatalogInterval = 2 * time.Second

func (r *runner) watchRemoteMachines(ctx context.Context, lines chan<- decisionWatchLine) {
	type remoteWorker struct {
		profile machine.Profile
		label   *atomic.Pointer[string]
		cancel  context.CancelFunc
		done    chan struct{}
	}
	catalog := r.catalog()
	running := map[string]remoteWorker{}
	defer func() {
		for _, worker := range running {
			worker.cancel()
		}
		for _, worker := range running {
			<-worker.done
		}
	}()
	ticker := time.NewTicker(decisionCatalogInterval)
	defer ticker.Stop()
	for ctx.Err() == nil {
		// An unreadable catalog cannot tell us which machines were removed.
		if profiles, err := catalog.Read(); err == nil {
			saved := make(map[string]machine.Profile, len(profiles))
			for _, profile := range profiles {
				saved[profile.ID] = profile
				if worker, exists := running[profile.ID]; exists && *worker.label.Load() != profile.Label {
					worker.label.Store(&profile.Label)
				}
			}
			for id, worker := range running {
				profile, exists := saved[id]
				reason := ""
				switch {
				case !exists:
					reason = "machine was removed"
				case !profile.Enabled:
					reason = "machine is disconnected"
				case profile.Target != worker.profile.Target || profile.Session != worker.profile.Session:
					reason = "machine connection changed"
				default:
					continue
				}
				worker.cancel()
				<-worker.done
				delete(running, id)
				line := decisionWatchLine{Event: "machine_down", Machine: decisionMachine{ID: id, Label: *worker.label.Load()}, Reason: reason}
				if !sendWatch(ctx, lines, line) {
					return
				}
			}
			for _, profile := range profiles {
				if _, exists := running[profile.ID]; exists || !profile.Enabled {
					continue
				}
				child, cancel := context.WithCancel(ctx)
				done := make(chan struct{})
				label := new(atomic.Pointer[string])
				label.Store(&profile.Label)
				running[profile.ID] = remoteWorker{profile: profile, label: label, cancel: cancel, done: done}
				go func() {
					defer close(done)
					r.watchRemote(child, profile, func() decisionMachine {
						return decisionMachine{ID: profile.ID, Label: *label.Load()}
					}, lines)
				}()
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

// Poll an owned descriptor without altering stdout or the user's terminal.
// A pipe consumer that exits while the stream is idle still ends the watch.
const decisionSessionInterval = 2 * time.Second

// lookAtProcess returns what tells process pid from a later one with its number,
// or "" if that cannot be read. ended is only true when there is no such process.
func lookAtProcess(pid int) (identity string, ended bool) {
	identity, _ = platform.ProcessIdentity(pid)
	return identity, identity == "" && unix.Kill(pid, 0) == unix.ESRCH
}

// endWithProcess cancels once process pid has ended. Tailscale's SSH server
// keeps the output open after the connection has gone, so a watch it had
// started would never see watchOutputClosed.
func endWithProcess(ctx context.Context, pid int, look func(int) (string, bool), interval time.Duration, cancel context.CancelFunc) {
	first, ended := look(pid)
	tick := time.NewTicker(interval)
	defer tick.Stop()
	// Pid 1 took over a command whose session had ended before it began.
	for !ended && pid != 1 {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
			var now string
			now, ended = look(pid)
			if first == "" {
				first = now
			}
			ended = ended || now != "" && now != first
		}
	}
	cancel()
}

func watchOutputClosed(out io.Writer, cancel context.CancelFunc) func() {
	file, ok := out.(*os.File)
	if !ok {
		return func() {}
	}
	fd, err := unix.Dup(int(file.Fd()))
	if err != nil {
		return func() {}
	}
	unix.CloseOnExec(fd)
	wake, finish, err := os.Pipe()
	if err != nil {
		unix.Close(fd)
		return func() {}
	}
	done := make(chan struct{})
	go func() {
		defer close(done)
		if outputPipeClosed(fd, int(wake.Fd())) {
			cancel()
		}
	}()
	return func() { finish.Close(); <-done; wake.Close(); unix.Close(fd) }
}
func (r *runner) watchLocal(ctx context.Context, lines chan<- decisionWatchLine) {
	owner := decisionMachine{ID: "local", Label: machine.LocalLabel}
	delay := time.Duration(0)
	deliveries := map[string]api.Decision{}
	for ctx.Err() == nil {
		started := time.Now()
		err := r.watchLocalConnection(ctx, owner, lines, deliveries)
		if ctx.Err() != nil {
			return
		}
		reason := "server disconnected"
		if err != nil {
			reason = err.Error()
		}
		if !sendWatch(ctx, lines, decisionWatchLine{Event: "machine_down", Machine: owner, Reason: reason}) {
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
}
func (r *runner) watchLocalConnection(ctx context.Context, owner decisionMachine, lines chan<- decisionWatchLine, deliveries map[string]api.Decision) error {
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
	if err := api.WriteRequest(conn, api.Request{ID: "cli:decision:watch", Method: api.MethodEventsSubscribe, Params: api.MarshalParams(api.EventsSubscribeParams{Subscriptions: []api.Subscription{{Type: "decision.created"}, {Type: "decision.resolved"}}})}); err != nil {
		return err
	}
	reader := bufio.NewReader(conn)
	response, err := api.ReadResponse(reader)
	if err != nil {
		return err
	}
	if response.Err != nil {
		return response.Err
	}
	// Subscribe first, then snapshot all statuses. Replayed journal entries
	// already represented by that snapshot are discarded, without a time heuristic.
	raw, err := r.request("cli:decision:watch:list", api.MethodDecisionList, api.DecisionListParams{Brief: true})
	if err != nil {
		return err
	}
	if err := json.Unmarshal(raw, &response); err != nil {
		return err
	}
	if response.Err != nil {
		return response.Err
	}
	var list api.DecisionListResult
	if err := json.Unmarshal(response.Result, &list); err != nil {
		return err
	}
	seen := map[string]string{}
	maps.Copy(seen, list.Resolved)
	content := map[string]string{}
	if !sendWatch(ctx, lines, decisionWatchLine{Event: "machine_up", Machine: owner}) {
		return ctx.Err()
	}
	for i := range list.Decisions {
		d := list.Decisions[i]
		seen[d.DecisionID] = d.Status
		encoded, _ := json.Marshal(d)
		content[d.DecisionID] = string(encoded)
		if d.Status == "pending" {
			if !sendWatch(ctx, lines, decisionWatchLine{Event: "created", Machine: owner, Decision: &d}) {
				return ctx.Err()
			}
		} else if d.Delivery != nil {
			if d.Delivery.Status == "pending" {
				deliveries[d.DecisionID] = d
			}
			if !sendWatch(ctx, lines, decisionWatchLine{Event: "resolved", Machine: owner, Decision: &d}) {
				return ctx.Err()
			}
		}
	}
	type eventRead struct {
		raw []byte
		err error
	}
	events := make(chan eventRead, 1)
	go func() {
		for {
			raw, err := reader.ReadBytes('\n')
			select {
			case events <- eventRead{raw, err}:
			case <-finished:
				return
			case <-ctx.Done():
				return
			}
			if err != nil {
				return
			}
		}
	}()
	// The screen-prompt scanner also uses a one-second refresh interval.
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for {
		var raw []byte
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-ticker.C:
			for id, previous := range deliveries {
				raw, err := r.request("cli:decision:watch:delivery", api.MethodDecisionGet, api.DecisionTargetParams{DecisionID: id})
				if err != nil {
					return err
				}
				var response api.Response
				if err := json.Unmarshal(raw, &response); err != nil {
					return err
				}
				if response.Err != nil {
					return response.Err
				}
				var result api.DecisionResult
				if err := json.Unmarshal(response.Result, &result); err != nil {
					return err
				}
				d := recoverDelivery(previous, result.Decision)
				encoded, err := json.Marshal(d)
				if err != nil {
					return err
				}
				if content[id] != string(encoded) {
					content[id] = string(encoded)
					if !sendWatch(ctx, lines, decisionWatchLine{Event: "updated", Machine: owner, Decision: &d}) {
						return ctx.Err()
					}
				}
				if d.Delivery.Status != "pending" {
					delete(deliveries, id)
				} else {
					deliveries[id] = d
				}
			}
			hasPending := false
			for _, status := range seen {
				if status == "pending" {
					hasPending = true
					break
				}
			}
			if !hasPending {
				continue
			}
			current, err := r.request("cli:decision:watch:refresh", api.MethodDecisionList, api.DecisionListParams{Status: "pending"})
			if err != nil {
				return err
			}
			var response api.Response
			if err := json.Unmarshal(current, &response); err != nil {
				return err
			}
			if response.Err != nil {
				return response.Err
			}
			var pending api.DecisionListResult
			if err := json.Unmarshal(response.Result, &pending); err != nil {
				return err
			}
			for i := range pending.Decisions {
				d := pending.Decisions[i]
				if seen[d.DecisionID] != "pending" {
					continue
				}
				encoded, err := json.Marshal(d)
				if err != nil {
					return err
				}
				if content[d.DecisionID] == string(encoded) {
					continue
				}
				content[d.DecisionID] = string(encoded)
				if !sendWatch(ctx, lines, decisionWatchLine{Event: "updated", Machine: owner, Decision: &d}) {
					return ctx.Err()
				}
			}
			continue
		case result := <-events:
			if result.err != nil {
				return result.err
			}
			raw = result.raw
		}
		var env api.EventEnvelope
		if err := json.Unmarshal(raw, &env); err != nil {
			return err
		}
		var d api.Decision
		if err := json.Unmarshal(env.Data, &d); err != nil {
			return err
		}
		event, err := decisionWatchEvent(env.Event, d, seen)
		if err != nil {
			return err
		}
		if event == "" {
			continue
		}
		seen[d.DecisionID] = d.Status
		if d.Delivery != nil && d.Delivery.Status == "pending" {
			deliveries[d.DecisionID] = d
		}
		encoded, _ := json.Marshal(d)
		content[d.DecisionID] = string(encoded)
		if !sendWatch(ctx, lines, decisionWatchLine{Event: event, Machine: owner, Decision: &d}) {
			return ctx.Err()
		}
	}
}
