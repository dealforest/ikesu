package client

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/teststate"
	"github.com/kazuph/ikesu/internal/tui"
)

func TestUpgradeWaitEmptyPreservesBlockedSocketQueue(t *testing.T) {
	server, stream := shutdownSocketPair(t)
	peer := endpoint.Current()
	c := &endpointConnection{writer: &writer{conn: stream, available: peer.Generation, methods: peer.Methods}, wake: make(chan struct{}, 1)}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- c.writeQueued(ctx) }()
	if err := c.enqueue(msg{Type: "input", Data: strings.Repeat("e", 1<<20)}); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadFull(server, make([]byte, 1)); err != nil {
		t.Fatal(err)
	}
	deadline, stop := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer stop()
	m := &machineClient{ctx: ctx, settings: &localSettings{}, active: "local", endpoints: map[string]*managedEndpoint{"local": {connection: c}}}
	incoming := make(chan input.Event)
	close(incoming)
	if err := m.prepareUpgrade(deadline, &machineInputState{}, incoming); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("blocked write: %v", err)
	}
	c.queueMu.Lock()
	pending := len(c.queue)
	c.queueMu.Unlock()
	if pending != 1 {
		t.Fatalf("pending input lost: %d", pending)
	}
	cancel()
	stream.Close()
	<-done
}

func TestUpgradeWaitEmptyCompletesAfterDelivery(t *testing.T) {
	server, stream := shutdownSocketPair(t)
	peer := endpoint.Current()
	c := &endpointConnection{writer: &writer{conn: stream, available: peer.Generation, methods: peer.Methods}, wake: make(chan struct{}, 1)}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- c.writeQueued(ctx) }()
	if err := c.enqueue(msg{Type: "input", Data: "YQ=="}); err != nil {
		t.Fatal(err)
	}
	var message msg
	if err := json.NewDecoder(server).Decode(&message); err != nil {
		t.Fatal(err)
	}
	if message.Data != "YQ==" {
		t.Fatalf("unexpected input: %+v", message)
	}
	deadline, stop := context.WithTimeout(context.Background(), time.Second)
	defer stop()
	if err := c.waitEmpty(deadline); err != nil {
		t.Fatal(err)
	}
	cancel()
	stream.Close()
	<-done
}

func upgradeInputFixture(t *testing.T) (*machineClient, *machineInputState, func() string) {
	t.Helper()
	teststate.Setenv(t, "IKESU_STATE_DIR", t.TempDir())
	peer := endpoint.Current()
	c := &endpointConnection{writer: &writer{available: peer.Generation, methods: peer.Methods}, wake: make(chan struct{}, 1)}
	m := &machineClient{ctx: t.Context(), session: "paste", settings: &localSettings{upgrade: &upgradeCandidate{}}, active: "local", regions: &render.Output{},
		size: tui.Winsize{Cols: 80, Rows: 24}, endpoints: map[string]*managedEndpoint{"local": {connection: c, snapshot: &render.Input{State: model.New(".", 80, 24)}}}}
	if err := os.MkdirAll(api.SessionDir("paste"), 0o700); err != nil {
		t.Fatal(err)
	}
	sent := func() string {
		var text strings.Builder
		for _, message := range c.queue {
			data, err := base64.StdEncoding.DecodeString(message.Data)
			if err != nil {
				t.Fatal(err)
			}
			text.Write(data)
		}
		return text.String()
	}
	return m, &machineInputState{}, sent
}

func typedKey(key string) input.Event {
	return (&input.Framer{}).Push([]byte(key))[0]
}

// Half a paste must neither be handed to the next client nor be cut in two:
// the upgrade waits. The keys typed before it go out before it, once.
func TestUpgradeWaitsForTheEndOfAPaste(t *testing.T) {
	m, reader, sent := upgradeInputFixture(t)
	reader.framer.Push([]byte("\x1b[200~first half"))
	m.held = []input.Event{typedKey("a")}
	reader.unsent = []input.Event{typedKey("c")}
	incoming := make(chan input.Event, 1)
	incoming <- typedKey("b")
	close(incoming)
	for range 2 { // asked again while the paste still arrives
		if err := m.prepareUpgrade(t.Context(), reader, incoming); !errors.Is(err, upgradeInputWait) {
			t.Fatalf("upgrade went on during a paste: %v", err)
		}
		if reader.stuckAt.Load() != 0 {
			t.Fatal("a paste counts towards the limit")
		}
	}
	if sent() != "abc" || len(m.held)+len(reader.unsent) != 0 {
		t.Fatalf("sent %q, left %+v %+v", sent(), m.held, reader.unsent)
	}
	for _, event := range reader.framer.Push([]byte(", second half\x1b[201~d")) {
		if err := m.input(event); err != nil {
			t.Fatal(err)
		}
	}
	if want := "abc\x1b[200~first half, second half\x1b[201~d"; sent() != want {
		t.Fatalf("sent %q, want %q", sent(), want)
	}
	log, err := os.ReadFile(filepath.Join(api.SessionDir("paste"), "client-upgrade.log"))
	if err != nil || strings.Count(string(log), "input is still arriving") != 1 || strings.Contains(string(log), "half") {
		t.Fatalf("log %q: %v", log, err)
	}
}

// The first bytes of a character whose rest never comes stop an upgrade only
// for a while, and the next client says that something is missing.
func TestUpgradeGivesUpAnUnfinishedKey(t *testing.T) {
	m, reader, _ := upgradeInputFixture(t)
	reader.framer.Push([]byte("\xe3\x81"))
	reader.framer.FlushTimeout()
	incoming := make(chan input.Event)
	close(incoming)
	if err := m.prepareUpgrade(t.Context(), reader, incoming); !errors.Is(err, upgradeInputWait) {
		t.Fatalf("upgrade did not wait at all: %v", err)
	}
	reader.stuckAt.Add(int64(-upgradeInputLimit))
	if err := m.prepareUpgrade(t.Context(), reader, incoming); err != nil {
		t.Fatalf("upgrade still waits: %v", err)
	}
	variable, err := m.settings.upgrade.state.environment()
	if err != nil || !strings.Contains(variable, "入力途中の文字を捨てました") || strings.Contains(variable, "pending_input") {
		t.Fatalf("environment %q: %v", variable, err)
	}
}

// Only an unchanged half character counts towards the limit. What comes after
// one waited long starts anew, above all the cut start of a paste: given up,
// the rest of that paste would be keys for the shell.
func TestUpgradeWaitsForACutPasteStartAfterALongWait(t *testing.T) {
	for cut := 1; cut <= len(pasteStart); cut++ {
		m, reader, sent := upgradeInputFixture(t)
		incoming := make(chan input.Event)
		close(incoming)
		attempt := func(what string) {
			t.Helper()
			if err := m.prepareUpgrade(t.Context(), reader, incoming); !errors.Is(err, upgradeInputWait) {
				t.Fatalf("cut %d, %s: %v", cut, what, err)
			}
		}
		read := func(data string) {
			t.Helper()
			for _, event := range normalizeMachineInput(reader.framer.Push([]byte(data))) {
				if err := m.input(event); err != nil {
					t.Fatal(err)
				}
			}
			reader.noteStuck(true)
		}
		read("\xe3")
		attempt("half a character")
		reader.stuckAt.Add(int64(-2 * upgradeInputLimit))
		read("\x81") // the same character goes on
		attempt("more of it")
		reader.stuckAt.Add(int64(-2 * upgradeInputLimit))
		read("\x82" + pasteStart + "one")
		attempt("a paste")
		read(pasteEnd + pasteStart[:cut])
		attempt("the cut start of a second paste")
		read(pasteStart[cut:] + "rm\r" + pasteEnd)
		if want := "あ" + pasteStart + "one" + pasteEnd + pasteStart + "rm\r" + pasteEnd; sent() != want {
			t.Fatalf("cut %d: sent %q, want %q", cut, sent(), want)
		}
		if err := m.settings.upgrade.state.Dropped; err != "" {
			t.Fatalf("cut %d: %s", cut, err)
		}
	}
}

// A reader stopped while it hands events over leaves its flag set; the
// upgrade must not wait for input that is not there.
func TestUpgradeForgetsAStaleInputFlag(t *testing.T) {
	m, reader, _ := upgradeInputFixture(t)
	reader.pending.Store(true)
	m.endpoints["local"].paste = &clipboardPaste{} // defers the upgrade for another reason
	incoming := make(chan input.Event)
	close(incoming)
	var wait upgradeWait
	if err := m.prepareUpgrade(t.Context(), reader, incoming); !errors.As(err, &wait) || wait == upgradeInputWait {
		t.Fatalf("deferred for %v", err)
	}
	if reader.pending.Load() {
		t.Fatal("the next attempt waits for input that is not there")
	}
}

// An older client hands over what it read, and takes over again when the new
// one cannot start. Wherever the paste was cut, its content is in no
// environment, its line ends run nothing, and the key after it is a key.
func TestRollbackKeepsAPasteAPasteWhereverItIsCut(t *testing.T) {
	const content = "secret\rrm\r"
	const stream = pasteStart + content + pasteEnd + "x"
	for cut := 1; cut < len(stream)-1; cut++ {
		var old, again input.Framer
		if len(old.Push([]byte(stream[:cut]))) > 1 {
			t.Fatalf("cut %d is no unfinished paste", cut)
		}
		state := upgradeState{PendingInput: old.PendingBytes(), Reason: "why"}
		variable, err := state.environment()
		if err != nil {
			t.Fatal(err)
		}
		var next upgradeState
		if err := json.Unmarshal([]byte(strings.TrimPrefix(variable, upgradeEnv+"=")), &next); err != nil {
			t.Fatal(err)
		}
		if strings.ContainsAny(string(next.PendingInput), "secrtm\r") {
			t.Fatalf("cut %d: %q is in the environment", cut, next.PendingInput)
		}
		if lost := cut > len(pasteStart); lost != strings.Contains(next.Reason, "届いていません") {
			t.Errorf("cut %d: reason %q", cut, next.Reason)
		}
		var pastes, keys []string
		for _, event := range append(again.Push(next.PendingInput), again.Push([]byte(stream[cut:]))...) {
			if event.Kind == input.KindPaste {
				pastes = append(pastes, event.Text)
			} else if event.Kind == input.KindKey {
				keys = append(keys, string(event.Raw))
			}
		}
		if len(pastes) != 1 || !strings.HasSuffix(content, pastes[0]) || len(keys) != 1 || keys[0] != "x" || again.Pending() {
			t.Errorf("cut %d (%q left): pastes %q, keys %q, pending %v", cut, stream[cut:], pastes, keys, again.Pending())
		}
	}
	for _, other := range []string{"secret", "\xe3\x81", "\x1b]52;c;c2Vj", "\x1b[115"} {
		if got := pasteFraming([]byte(other)); got != "" {
			t.Errorf("%q leaves %q", other, got)
		}
	}
}

// The client closes its connection only after the server handled the input:
// one that has not read it, or holds it for a frame, would lose it.
func TestUpgradeWaitsUntilTheServerHandledTheInput(t *testing.T) {
	older := slices.DeleteFunc(endpoint.Current().Methods, func(method string) bool { return method == "input_receipt" })
	screen := func(processed uint64) endpointEvent {
		return endpointEvent{id: "local", message: msg{Type: "snapshot", ProcessedInput: processed, snapshot: &render.Input{State: model.New(".", 80, 24)}}}
	}
	// It read the key, which says nothing: it may hold it for a frame.
	answered := []endpointEvent{{id: "local", message: msg{Type: "oyagoi_check_result", WorkspaceGeneration: "client-upgrade"}}}
	for name, test := range map[string]struct {
		events    []endpointEvent
		older     string // sent to a server without receipts
		processed uint64
		notice    bool
		slow      bool
		end       bool
		wait      bool
	}{
		"handled":                      {events: []endpointEvent{screen(1), screen(2)}},
		"already handled":              {processed: 2},
		"held for a frame":             {events: []endpointEvent{screen(1)}, notice: true, slow: true},
		"the connection ends":          {events: []endpointEvent{screen(1), {id: "local", err: io.EOF}}, notice: true},
		"an old connection ends":       {events: []endpointEvent{{id: "local", attempt: 9, err: io.EOF}, screen(2)}},
		"the user detaches":            {events: []endpointEvent{{id: "local", message: msg{Type: "detached"}}}, end: true},
		"the server exits":             {events: []endpointEvent{{id: "local", message: msg{Type: "exit"}}}, end: true},
		"the server is replaced again": {events: []endpointEvent{{id: "local", message: msg{Type: "restart"}}}, wait: true},
		"an older server got a key":    {older: "k", events: answered, notice: true},
		"an older server got nothing":  {older: "\x1b[I", events: answered},
	} {
		t.Run(name, func(t *testing.T) {
			m, reader, _ := upgradeInputFixture(t)
			out, err := os.OpenFile(os.DevNull, os.O_WRONLY, 0)
			if err != nil {
				t.Fatal(err)
			}
			defer out.Close()
			m.out, m.events = out, make(chan endpointEvent)
			e := m.endpoints["local"]
			e.connection.sentInput, e.processedInput = 2, test.processed
			if test.older != "" {
				e.connection.sentInput, e.processedInput, e.connection.writer.methods = 0, 0, older
				if err := m.sendInput("local", []byte(test.older)); err != nil {
					t.Fatal(err)
				}
				queued := len(e.connection.queue)
				defer func() {
					if len(e.connection.queue) != queued {
						t.Error("the server is asked although its answer says nothing")
					}
				}()
			}
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			go func() {
				for _, event := range test.events {
					select {
					case m.events <- event:
					case <-ctx.Done():
					}
				}
			}()
			start := time.Now()
			err = m.awaitInputRead(ctx)
			if took := time.Since(start); (took >= inputReadWait) != test.slow || took > inputReadWait+time.Second {
				t.Fatalf("took %v", took)
			}
			var end pumpEnd
			if errors.As(err, &end) != test.end || err != nil && !test.end {
				t.Fatalf("result %v", err)
			}
			if dropped := m.settings.upgrade.state.Dropped; (dropped != "") != (test.notice || test.wait) {
				t.Fatalf("notice %q", dropped)
			}
			if reader == nil || test.wait != e.restarting {
				t.Fatal("the replacement was not noticed")
			}
		})
	}
}

// An upgrade that is put off says what happened to the input, as long as it is
// put off, and the upgrade that happens says it once more on the new screen.
func TestDeferredUpgradesKeepTheNoticeAboutTheInput(t *testing.T) {
	m, _, _ := upgradeInputFixture(t)
	m.clientVersion, m.failedUpgrades = "0", map[upgradeIdentity]bool{}
	e := m.endpoints["local"]
	path := filepath.Join(t.TempDir(), "ikesu")
	if err := os.WriteFile(path, []byte("#!/bin/sh\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	info, sum, err := executableIdentity(path)
	if err != nil {
		t.Fatal(err)
	}
	next := func() {
		t.Helper()
		candidate := &upgradeCandidate{executable: &checkedExecutable{path: path, info: info, sum: sum}}
		if _, done := m.event(endpointEvent{id: "local", attempt: e.attempt, upgrade: &upgradeCheckResult{candidate: candidate}}); !done {
			t.Fatalf("no upgrade: %q", m.notice)
		}
	}
	next()
	m.settings.upgrade.state.Dropped += inputUnconfirmed
	for range 3 {
		m.upgradeFailed(upgradeWait("local input is waiting for reconnection before client upgrade"))
		if !strings.Contains(m.notice, inputUnconfirmed) {
			t.Fatalf("notice %q", m.notice)
		}
		next()
		if got := m.settings.upgrade.state.Dropped; got != inputUnconfirmed {
			t.Fatalf("the next upgrade says %q", got)
		}
	}
	m.upgradeFailed(upgradeWait("clipboard input is pending before client upgrade"))
	m.advance(m.noticeUntil) // it was on the screen long enough
	next()
	if got := m.settings.upgrade.state.Dropped; got != "" {
		t.Fatalf("an old notice comes back: %q", got)
	}
}

// Half a character that stays is given up by every attempt, but said once.
func TestDeferredUpgradesSayOnceThatInputWasCutOff(t *testing.T) {
	m, reader, _ := upgradeInputFixture(t)
	m.clientVersion, m.failedUpgrades = "0", map[upgradeIdentity]bool{}
	reader.framer.Push([]byte("\xe3"))
	m.endpoints["local"].paste = &clipboardPaste{} // puts the upgrade off
	incoming := make(chan input.Event)
	close(incoming)
	for range 3 {
		reader.stuckAt.Store(time.Now().Add(-2 * upgradeInputLimit).UnixNano())
		err := m.prepareUpgrade(t.Context(), reader, incoming)
		var wait upgradeWait
		if !errors.As(err, &wait) || wait == upgradeInputWait {
			t.Fatalf("deferred for %v", err)
		}
		m.upgradeFailed(err)
		if got := strings.Count(m.notice, "入力途中の文字を捨てました"); got != 1 {
			t.Fatalf("said %d times: %q", got, m.notice)
		}
		m.settings.upgrade = &upgradeCandidate{state: upgradeState{Dropped: m.lostInput}}
	}
}
