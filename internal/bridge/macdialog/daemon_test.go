package macdialog

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/bridge/core"
)

type fakeDialogHandle struct {
	linesCh  chan string
	exitedCh chan DialogExit

	mu        sync.Mutex
	responses []map[string]any
	closed    bool
	closeOnce sync.Once
}

func newFakeDialogHandle() *fakeDialogHandle {
	return &fakeDialogHandle{
		linesCh:  make(chan string, 16),
		exitedCh: make(chan DialogExit, 1),
	}
}

func (f *fakeDialogHandle) Lines() <-chan string      { return f.linesCh }
func (f *fakeDialogHandle) Exited() <-chan DialogExit { return f.exitedCh }
func (f *fakeDialogHandle) Respond(msg map[string]any) {
	f.mu.Lock()
	f.responses = append(f.responses, msg)
	f.mu.Unlock()
}
func (f *fakeDialogHandle) Close() {
	f.closeOnce.Do(func() {
		f.mu.Lock()
		f.closed = true
		f.mu.Unlock()
		close(f.linesCh)
		f.exitedCh <- DialogExit{}
		close(f.exitedCh)
	})
}
func (f *fakeDialogHandle) isClosed() bool {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.closed
}
func (f *fakeDialogHandle) emit(v any) {
	b, _ := json.Marshal(v)
	f.linesCh <- string(b)
}
func (f *fakeDialogHandle) finish(err error) {
	f.closeOnce.Do(func() {
		close(f.linesCh)
		f.exitedCh <- DialogExit{Err: err}
		close(f.exitedCh)
	})
}

type fakeClientViews struct {
	mu        sync.Mutex
	displayed bool
	changed   func()
}

func (c *fakeClientViews) Start(changed func()) {
	c.mu.Lock()
	c.changed = changed
	c.mu.Unlock()
}
func (c *fakeClientViews) Stop() {}
func (c *fakeClientViews) Displayed(context.Context, api.Decision, string) (bool, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.displayed, nil
}
func (c *fakeClientViews) setDisplayed(v bool) {
	c.mu.Lock()
	c.displayed = v
	fn := c.changed
	c.mu.Unlock()
	if fn != nil {
		fn()
	}
}

func sampleDecision(id string) *api.Decision {
	return &api.Decision{
		DecisionID: id,
		Kind:       "agent_prompt",
		Status:     "pending",
		Title:      "Continue deployment?",
		AllowText:  true,
		Origin: &api.DecisionOrigin{
			Agent:  "codex",
			Reason: "screen_prompt",
			PaneID: "p1",
		},
		Options: []api.DecisionOption{
			{ID: "yes", Label: "Yes"},
			{ID: "no", Label: "No"},
		},
	}
}

func TestDaemonBurstAnswerAndSnapshot(t *testing.T) {
	t.Parallel()
	stateDir := t.TempDir()
	var answerMu sync.Mutex
	var recordedArgs [][]string

	var spawnMu sync.Mutex
	handles := map[string]*fakeDialogHandle{}
	specs := map[string]core.DialogSpec{}
	spawnCh := make(chan string, 4)

	d := NewDaemon(DaemonOptions{
		Config: Config{
			StateDir:            stateDir,
			PresentDelay:        15 * time.Millisecond,
			LaterDur:            2 * time.Minute,
			AnswerRetryInterval: 20 * time.Millisecond,
			AnswerRetryLimit:    3,
			Version:             "0.4.221",
			Owner:               "owner-1",
			Root:                "/tmp/mac",
		},
		Watch: func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		RunAnswer: func(_ context.Context, args []string) core.CommandResult {
			answerMu.Lock()
			recordedArgs = append(recordedArgs, args)
			answerMu.Unlock()
			return core.CommandResult{Code: 0}
		},
		SpawnDialog: func(_ string, spec core.DialogSpec) (DialogHandle, error) {
			h := newFakeDialogHandle()
			spawnMu.Lock()
			handles[spec.DecisionID] = h
			specs[spec.DecisionID] = spec
			spawnMu.Unlock()
			spawnCh <- spec.DecisionID
			return h, nil
		},
	})

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := d.Start(ctx); err != nil {
		t.Fatal(err)
	}
	defer d.Stop()

	d.HandleWatchEvent(core.WatchEvent{
		Event:    "created",
		Machine:  core.Machine{ID: "local", Label: "Air-3"},
		Decision: sampleDecision("d1"),
	})
	d.HandleWatchEvent(core.WatchEvent{
		Event:    "created",
		Machine:  core.Machine{ID: "m2", Label: "mini"},
		Decision: sampleDecision("d2"),
	})

	gotIDs := []string{<-spawnCh, <-spawnCh}
	if !slices.Contains(gotIDs, "d1") || !slices.Contains(gotIDs, "d2") {
		t.Fatalf("unexpected spawned IDs: %v", gotIDs)
	}

	spawnMu.Lock()
	h1 := handles["d1"]
	h2 := handles["d2"]
	s1 := specs["d1"]
	spawnMu.Unlock()

	if s1.DaemonOwner != "owner-1" || s1.ResultPath == "" {
		t.Fatalf("expected daemon owner/result path in spec: %+v", s1)
	}
	winDeadline := time.Now().Add(time.Second)
	for time.Now().Before(winDeadline) && d.Snapshot().Windows < 2 {
		time.Sleep(5 * time.Millisecond)
	}
	st := d.Snapshot()
	if !st.AllMachines || st.Windows != 2 || st.Pending != 2 || st.Version != "0.4.221" {
		t.Fatalf("unexpected snapshot: %+v", st)
	}

	h1.emit(map[string]any{"event": "shown"})
	h1.emit(map[string]any{"result": "answer", "option_ids": []string{"yes"}, "text": "go"})
	h1.finish(nil)
	h2.emit(map[string]any{"result": "later"})
	h2.finish(nil)

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		answerMu.Lock()
		n := len(recordedArgs)
		answerMu.Unlock()
		if n == 1 && d.Snapshot().Snoozed == 1 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}

	answerMu.Lock()
	defer answerMu.Unlock()
	if len(recordedArgs) != 1 {
		t.Fatalf("expected 1 answer call, got %d", len(recordedArgs))
	}
	want := []string{"decision", "answer", "d1", "yes", "--responder", "mac-dialog", "--machine", "local", "--text", "go"}
	if !slices.Equal(recordedArgs[0], want) {
		t.Fatalf("answer args = %v, want %v", recordedArgs[0], want)
	}
}

func TestDaemonClientViewsSuppressionAndMachineReconcile(t *testing.T) {
	t.Parallel()
	stateDir := t.TempDir()
	views := &fakeClientViews{displayed: true}
	spawnCh := make(chan string, 4)

	var handleMu sync.Mutex
	var activeHandle *fakeDialogHandle

	var lookupMu sync.Mutex
	lookupStatus := "pending"

	d := NewDaemon(DaemonOptions{
		Config: Config{
			StateDir:     stateDir,
			PresentDelay: 10 * time.Millisecond,
			LaterDur:     time.Minute,
		},
		ClientViews: views,
		Watch:       func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GetDecision: func(_ context.Context, _, id string) (api.Decision, error) {
			lookupMu.Lock()
			st := lookupStatus
			lookupMu.Unlock()
			dec := *sampleDecision(id)
			dec.Status = st
			return dec, nil
		},
		SpawnDialog: func(_ string, spec core.DialogSpec) (DialogHandle, error) {
			h := newFakeDialogHandle()
			handleMu.Lock()
			activeHandle = h
			handleMu.Unlock()
			spawnCh <- spec.DecisionID
			return h, nil
		},
	})

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := d.Start(ctx); err != nil {
		t.Fatal(err)
	}
	defer d.Stop()

	d.HandleWatchEvent(core.WatchEvent{
		Event:    "created",
		Machine:  core.Machine{ID: "local", Label: "Air-3"},
		Decision: sampleDecision("d-vis"),
	})

	// While displayed by focused space, no window opens.
	select {
	case id := <-spawnCh:
		t.Fatalf("unexpected dialog spawn while focused: %s", id)
	case <-time.After(80 * time.Millisecond):
	}

	// Unfocus triggers window presentation.
	views.setDisplayed(false)
	select {
	case id := <-spawnCh:
		if id != "d-vis" {
			t.Fatalf("got %q, want d-vis", id)
		}
	case <-time.After(time.Second):
		t.Fatal("timed out waiting for unfocused dialog spawn")
	}
	openDeadline := time.Now().Add(time.Second)
	for time.Now().Before(openDeadline) && d.Snapshot().Windows < 1 {
		time.Sleep(5 * time.Millisecond)
	}

	// Machine down closes dialog cleanly; machine up reconciles resolved decision.
	d.HandleWatchEvent(core.WatchEvent{
		Event:   "machine_down",
		Machine: core.Machine{ID: "local"},
		Reason:  "disconnect",
	})
	deadline := time.Now().Add(time.Second)
	for time.Now().Before(deadline) {
		handleMu.Lock()
		h := activeHandle
		handleMu.Unlock()
		if d.Snapshot().Windows == 0 && h != nil && h.isClosed() {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	handleMu.Lock()
	wasClosed := activeHandle != nil && activeHandle.isClosed()
	handleMu.Unlock()
	if !wasClosed {
		t.Fatal("expected machine_down to close open handle")
	}

	lookupMu.Lock()
	lookupStatus = "answered"
	lookupMu.Unlock()
	d.HandleWatchEvent(core.WatchEvent{
		Event:   "machine_up",
		Machine: core.Machine{ID: "local"},
	})
	deadline = time.Now().Add(time.Second)
	for time.Now().Before(deadline) && d.Snapshot().Pending > 0 {
		time.Sleep(10 * time.Millisecond)
	}
	if d.Snapshot().Pending != 0 {
		t.Fatalf("expected pending=0 after machine_up reconcile, got %+v", d.Snapshot())
	}
}

func TestDaemonRetryOnUncertainCodexAnswerError(t *testing.T) {
	t.Parallel()
	stateDir := t.TempDir()
	var attempts int
	var mu sync.Mutex
	doneCh := make(chan struct{})

	d := NewDaemon(DaemonOptions{
		Config: Config{
			StateDir:            stateDir,
			PresentDelay:        5 * time.Millisecond,
			LaterDur:            time.Minute,
			AnswerRetryInterval: 20 * time.Millisecond,
			AnswerRetryLimit:    4,
		},
		Watch: func(ctx context.Context, _ func(core.WatchEvent)) { <-ctx.Done() },
		GetDecision: func(_ context.Context, _, id string) (api.Decision, error) {
			return *sampleDecision(id), nil
		},
		RunAnswer: func(_ context.Context, _ []string) core.CommandResult {
			mu.Lock()
			defer mu.Unlock()
			attempts++
			if attempts == 1 {
				return core.CommandResult{
					Code:   1,
					Stderr: `{"error":{"code":"screen_prompt_input_failed"}}`,
				}
			}
			close(doneCh)
			return core.CommandResult{Code: 0}
		},
		SpawnDialog: func(_ string, _ core.DialogSpec) (DialogHandle, error) {
			h := newFakeDialogHandle()
			go func() {
				h.emit(map[string]any{"result": "answer", "option_ids": []string{"yes"}})
				h.finish(nil)
			}()
			return h, nil
		},
	})

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := d.Start(ctx); err != nil {
		t.Fatal(err)
	}
	defer d.Stop()

	d.HandleWatchEvent(core.WatchEvent{
		Event:    "created",
		Machine:  core.Machine{ID: "mini", Label: "mini"},
		Decision: sampleDecision("d-retry"),
	})

	select {
	case <-doneCh:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for answer retry")
	}
	mu.Lock()
	got := attempts
	mu.Unlock()
	if got < 2 {
		t.Fatalf("expected >= 2 attempts, got %d", got)
	}
}

func TestNativeDialogHostMultiplexing(t *testing.T) {
	t.Parallel()
	tmp := t.TempDir()
	driver := filepath.Join(tmp, "fake-host.sh")
	script := `#!/usr/bin/env python3
import sys, json
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    op = msg.get("op")
    if op == "open":
        k = msg["key"]
        print(json.dumps({"key": k, "event": "shown"}), flush=True)
        print(json.dumps({"key": k, "result": "answer", "option_ids": ["ok"]}), flush=True)
        print(json.dumps({"key": k, "event": "closed"}), flush=True)
    elif op == "stop":
        break
`
	if err := os.WriteFile(driver, []byte(script), 0700); err != nil {
		t.Fatal(err)
	}

	host := NewNativeDialogHost(driver, tmp, nil)
	spec1 := filepath.Join(tmp, "w1.json")
	spec2 := filepath.Join(tmp, "w2.json")
	h1, err := host.Open(spec1)
	if err != nil {
		t.Fatal(err)
	}
	h2, err := host.Open(spec2)
	if err != nil {
		t.Fatal(err)
	}

	var got1, got2 []string
	for line := range h1.Lines() {
		got1 = append(got1, line)
	}
	<-h1.Exited()
	for line := range h2.Lines() {
		got2 = append(got2, line)
	}
	<-h2.Exited()
	host.Stop()

	if len(got1) != 2 || len(got2) != 2 {
		t.Fatalf("expected 2 lines per window, got w1=%v w2=%v", got1, got2)
	}
}
