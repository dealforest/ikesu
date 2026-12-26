package client

import (
	"context"
	"errors"
	"net"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
)

// holdFixture is a display of a machine whose server announced a handoff.
func holdFixture(t *testing.T) (m *machineClient, e *managedEndpoint, message func(msg)) {
	t.Helper()
	m, _, _ = upgradeInputFixture(t)
	e = m.endpoints["local"]
	e.shownPane = 7
	message = func(message msg) {
		t.Helper()
		m.event(endpointEvent{id: "local", attempt: e.attempt, message: message})
	}
	return m, e, message
}

func typeKeys(t *testing.T, m *machineClient, keys string) {
	t.Helper()
	for _, event := range (&input.Framer{}).Push([]byte(keys)) {
		if err := m.input(event); err != nil {
			t.Fatal(err)
		}
	}
}

// sentOn lists what was sent: the text, the answers, and the pane of held keys.
func sentOn(t *testing.T, c *endpointConnection) string {
	t.Helper()
	var out []string
	for _, message := range c.queue {
		text := message.Type
		if message.Type == "input" {
			data, err := decodeClipboardText(message.Data, "too long")
			if err != nil {
				t.Fatal(err)
			}
			text = string(data)
			if message.TargetPane != 0 {
				text += "@" + string(rune('0'+message.TargetPane))
			}
		}
		out = append(out, text)
	}
	return strings.Join(out, " ")
}

func reconnected(e *managedEndpoint) *endpointConnection {
	peer := endpoint.Current()
	e.connection = &endpointConnection{writer: &writer{available: peer.Generation, methods: peer.Methods}, wake: make(chan struct{}, 1)}
	return e.connection
}

func TestKeysTypedDuringAHandoffAreSentOnceAfterIt(t *testing.T) {
	m, e, message := holdFixture(t)
	old := e.connection
	typeKeys(t, m, "a")
	message(msg{Type: "input_hold"})
	typeKeys(t, m, "b\x1b[200~p\rq\x1b[201~")
	if got := sentOn(t, old); got != "a input_held" {
		t.Fatalf("sent %q before the handoff", got)
	}
	message(msg{Type: "restart", InputHeld: true, TargetPane: 7})
	typeKeys(t, m, "c")
	next := reconnected(e)
	m.endHold(e)
	typeKeys(t, m, "d")
	if got := sentOn(t, next); got != "b@7 \x1b[200~p\rq\x1b[201~@7 c@7 d" {
		t.Fatalf("sent %q after the handoff", got)
	}
	if m.notice != "" {
		t.Fatalf("notice %q", m.notice)
	}
	// The connection ends before the server handled them: say so, send nothing.
	m.fail("local", errors.New("gone"))
	if m.notice != endpoint.HeldInputLost || e.hold != nil {
		t.Fatalf("notice %q, hold %+v", m.notice, e.hold)
	}
}

func TestAFailedHandoffGivesTheKeysToTheOldServer(t *testing.T) {
	m, e, message := holdFixture(t)
	message(msg{Type: "input_hold"})
	typeKeys(t, m, "b")
	message(msg{Type: "input_resume", InputHeld: true, TargetPane: 7})
	typeKeys(t, m, "c")
	if got := sentOn(t, e.connection); got != "input_held b@7 c" {
		t.Fatalf("sent %q", got)
	}
}

// Every case where nobody knows, or the destination may differ, drops the keys.
func TestHeldKeysAreDroppedWithANotice(t *testing.T) {
	restart := func(held bool) func(*machineClient, *managedEndpoint, func(msg)) {
		return func(_ *machineClient, e *managedEndpoint, message func(msg)) {
			message(msg{Type: "restart", InputHeld: held})
			reconnected(e)
		}
	}
	for name, step := range map[string]func(*machineClient, *managedEndpoint, func(msg)){
		"the answer came too late": restart(false),
		"the handoff failed and the answer came too late": func(_ *machineClient, _ *managedEndpoint, message func(msg)) {
			message(msg{Type: "input_resume"})
		},
		"the connection ended without a restart": func(m *machineClient, e *managedEndpoint, _ func(msg)) {
			m.fail("local", errors.New("gone"))
			reconnected(e)
		},
		"an older server came back": func(m *machineClient, e *managedEndpoint, message func(msg)) {
			restart(true)(m, e, message)
			e.connection.writer.methods = []string{"input"}
		},
		"an approval is on the screen": func(m *machineClient, e *managedEndpoint, message func(msg)) {
			restart(true)(m, e, message)
			e.guardApproval = shownApproval(t)
		},
		"it took too long": func(m *machineClient, e *managedEndpoint, message func(msg)) {
			restart(true)(m, e, message)
			if at := m.nextDeadline(); at.After(time.Now().Add(inputHoldLimit)) {
				t.Fatalf("nothing wakes the client before %v", at)
			}
			m.advance(time.Now().Add(inputHoldLimit))
			reconnected(e)
		},
		"too much was typed": func(m *machineClient, e *managedEndpoint, message func(msg)) {
			typeKeys(t, m, "\x1b[200~"+strings.Repeat("x", inputHoldBytes)+"\x1b[201~z")
			restart(true)(m, e, message)
		},
	} {
		t.Run(name, func(t *testing.T) {
			m, e, message := holdFixture(t)
			message(msg{Type: "input_hold"})
			typeKeys(t, m, "secret")
			step(m, e, message)
			m.endHold(e)
			if got := sentOn(t, e.connection); strings.ContainsAny(got, "@z") || strings.Contains(got, "s e c") {
				t.Fatalf("sent %q", got)
			}
			if m.notice != endpoint.HeldInputLost {
				t.Fatalf("notice %q", m.notice)
			}
		})
	}
}

func shownApproval(t *testing.T) approvalState {
	t.Helper()
	var s approvalState
	s.pending = []api.Decision{{DecisionID: "d1", Origin: &api.DecisionOrigin{PaneID: "p1"}}}
	s.pane, s.open, s.painted = "p1", "d1", "d1"
	return s
}

// A shortcut may move the focus: the keys before it go out, those after do not.
func TestHeldKeysStopAtAShortcut(t *testing.T) {
	m, e, message := holdFixture(t)
	message(msg{Type: "input_hold"})
	typeKeys(t, m, "a")
	if err := m.sendKeyAction("local", []byte("\x1b[91;9u"), "zoom", 0); err != nil {
		t.Fatal(err)
	}
	typeKeys(t, m, "b")
	message(msg{Type: "input_resume", InputHeld: true, TargetPane: 7})
	if got := sentOn(t, e.connection); got != "input_held a@7" || m.notice != endpoint.HeldInputLost {
		t.Fatalf("sent %q, notice %q", got, m.notice)
	}
}

// A snapshot that is not on the screen yet does not say where a key goes.
func TestHeldKeysNameThePaneOnTheScreen(t *testing.T) {
	m, e, message := holdFixture(t)
	message(msg{Type: "input_hold"})
	typeKeys(t, m, "a")
	e.snapshot = &render.Input{State: model.New(".", 80, 24)}
	if shown := e.snapshot.State.FocusedManagedPane(); shown == 7 {
		t.Fatal("the new snapshot shows the same pane")
	}
	typeKeys(t, m, "b")
	message(msg{Type: "input_resume", InputHeld: true, TargetPane: 7})
	if got := sentOn(t, e.connection); got != "input_held a@7 b@7" {
		t.Fatalf("sent %q", got)
	}
}

func TestAHandoffHoldsOnlyItsOwnKeys(t *testing.T) {
	m, e, message := holdFixture(t)
	other := &managedEndpoint{snapshot: e.snapshot, shownPane: 3}
	m.endpoints["other"] = other
	reconnected(other)
	message(msg{Type: "input_hold"})
	if err := m.sendInput("other", []byte("x")); err != nil {
		t.Fatal(err)
	}
	// Mouse and focus reports are as good as gone later; they are not kept.
	for _, report := range []string{"\x1b[<0;2;2M", "\x1b[I"} {
		if err := m.sendInput("local", []byte(report)); err != nil {
			t.Fatal(err)
		}
	}
	if err := e.connection.enqueue(resizeMessage(m.size)); err != nil {
		t.Fatal(err)
	}
	if got := sentOn(t, other.connection); got != "x" {
		t.Fatalf("other machine got %q", got)
	}
	if got := sentOn(t, e.connection); got != "input_held \x1b[<0;2;2M \x1b[I resize" || len(e.hold.items) != 0 {
		t.Fatalf("sent %q, held %+v", got, e.hold.items)
	}
}

func TestKeysHeldThroughTwoHandoffs(t *testing.T) {
	m, e, message := holdFixture(t)
	message(msg{Type: "input_hold"})
	typeKeys(t, m, "a")
	message(msg{Type: "restart", InputHeld: true, TargetPane: 7})
	reconnected(e)
	message(msg{Type: "input_hold"}) // before the first screen of the next server
	typeKeys(t, m, "b")
	message(msg{Type: "restart", InputHeld: true, TargetPane: 7})
	last := reconnected(e)
	m.endHold(e)
	if got := sentOn(t, last); got != "a@7 b@7" || m.notice != "" {
		t.Fatalf("sent %q, notice %q", got, m.notice)
	}
}

// An older server only says "restart", and may have left keys unread. Later
// keys still go to their pane.
func TestRestartOfAnOlderServerKeepsLaterKeys(t *testing.T) {
	m, e, message := holdFixture(t)
	message(msg{Type: "restart"})
	if m.notice != endpoint.HeldInputLost {
		t.Fatalf("notice %q", m.notice)
	}
	typeKeys(t, m, "a")
	next := reconnected(e)
	m.endHold(e)
	if got := sentOn(t, next); got != "a@7" {
		t.Fatalf("sent %q", got)
	}
}

// The answer came too late, but the server says that it handled every key
// before the hold: nothing is missing, and the later keys go on.
func TestALateAnswerWithNothingUnreadKeepsTheKeys(t *testing.T) {
	m, e, message := holdFixture(t)
	typeKeys(t, m, "a")
	sent := e.connection.lastSentInput()
	message(msg{Type: "input_hold"})
	message(msg{Type: "restart", ProcessedInput: sent, TargetPane: 7})
	typeKeys(t, m, "b")
	next := reconnected(e)
	m.endHold(e)
	if got := sentOn(t, next); sent == 0 || got != "b@7" || m.notice != "" {
		t.Fatalf("sent %q, notice %q", got, m.notice)
	}
}

// With a key unread nothing after it is sent, and it is said even if nothing
// was held.
func TestALateAnswerIsSaidWithoutHeldKeys(t *testing.T) {
	m, e, message := holdFixture(t)
	typeKeys(t, m, "a")
	message(msg{Type: "input_hold"})
	message(msg{Type: "restart", TargetPane: 7})
	next := reconnected(e)
	m.endHold(e)
	if got := sentOn(t, next); got != "" || m.notice != endpoint.HeldInputLost {
		t.Fatalf("sent %q, notice %q", got, m.notice)
	}
}

// The key before the hold opened copy mode or moved the focus, and the screen
// did not show it yet: the server says where a letter goes by then.
func TestKeysTypedOnAnOutdatedScreenAreDropped(t *testing.T) {
	for _, pane := range []int{0, 9} {
		for _, kind := range []string{"restart", "input_resume"} {
			m, e, message := holdFixture(t)
			message(msg{Type: "input_hold"})
			typeKeys(t, m, "j")
			message(msg{Type: kind, InputHeld: true, TargetPane: pane})
			if kind == "restart" {
				reconnected(e)
			}
			m.endHold(e)
			if got := sentOn(t, e.connection); strings.Contains(got, "j") || m.notice != endpoint.HeldInputLost {
				t.Fatalf("%s, pane %d: sent %q, notice %q", kind, pane, got, m.notice)
			}
		}
	}
}

// A saved machine may name another server now, with a pane of the same number.
func TestHeldKeysDoNotFollowAProfileToAnotherServer(t *testing.T) {
	for name, restarted := range map[string]bool{"before the restart": false, "after the restart": true} {
		t.Run(name, func(t *testing.T) {
			m, e, message := holdFixture(t)
			if err := m.input(input.Event{Kind: input.KindUnknown, Raw: []byte("\x1b[200~")}); err != nil {
				t.Fatal(err)
			}
			message(msg{Type: "input_hold"})
			if err := m.sendInput("local", []byte("a")); err != nil {
				t.Fatal(err)
			}
			if restarted {
				message(msg{Type: "restart", InputHeld: true, TargetPane: 7})
			}
			m.retireEndpoint("local", "disconnected", "machine is disconnected")
			e.profile.Target = "another-server"
			if e.hold != nil || m.notice != endpoint.HeldInputLost {
				t.Fatalf("hold %+v, notice %q", e.hold, m.notice)
			}
			other := reconnected(e)
			m.endHold(e)
			e.shownPane = 7 // the other server shows its own pane 7
			m.notice = ""
			if err := m.input(input.Event{Kind: input.KindPaste, Text: "p"}); err != nil || m.notice != endpoint.HeldInputLost {
				t.Fatalf("a paste that began on the first server: %v, notice %q", err, m.notice)
			}
			if got := sentOn(t, other); got != "" {
				t.Fatalf("the other server got %q", got)
			}
		})
	}
}

// What copy mode, a menu or a dialog takes is not for the pane behind it, and
// the next server does not have that mode any more.
func TestKeysTypedIntoAModeAreNotHeldForThePane(t *testing.T) {
	state := model.New(".", 80, 24)
	pane := state.FocusedManagedPane()
	if got := plainPane(&render.Input{State: state}); got != pane || pane <= 0 {
		t.Fatalf("plain screen: %d, focused %d", got, pane)
	}
	for name, in := range map[string]*render.Input{
		"prefix":    {Prefix: true},
		"mode":      {ModeHint: "resize"},
		"copy":      {Copy: &render.CopyMark{}},
		"dialog":    {Dialog: &render.Dialog{}},
		"menu":      {Menu: &render.Menu{}},
		"help":      {Help: &render.HelpInput{}},
		"settings":  {Settings: &render.Settings{}},
		"navigator": {Navigator: &render.Navigator{}},
	} {
		in.State = state
		if got := plainPane(in); got != -1 {
			t.Errorf("%s: pane %d", name, got)
		}
	}
	m, e, message := holdFixture(t)
	message(msg{Type: "input_hold"})
	typeKeys(t, m, "a")
	e.shownPane = -1
	typeKeys(t, m, "j")
	e.shownPane = 7
	typeKeys(t, m, "b")
	message(msg{Type: "input_resume", InputHeld: true, TargetPane: 7})
	if got := sentOn(t, e.connection); got != "input_held a@7" || m.notice != endpoint.HeldInputLost {
		t.Fatalf("sent %q, notice %q", got, m.notice)
	}
}

// A paste is one thing: if the server is replaced in the middle of it, all of it
// goes to the pane it began for, once, and the server checks that.
func TestAPasteAcrossAReplacementGoesToItsPane(t *testing.T) {
	start := input.Event{Kind: input.KindUnknown, Raw: []byte("\x1b[200~")}
	end := input.Event{Kind: input.KindPaste, Text: "p"}
	steps := []func(*machineClient, *managedEndpoint, func(msg)){
		func(_ *machineClient, _ *managedEndpoint, message func(msg)) { message(msg{Type: "input_hold"}) },
		func(_ *machineClient, _ *managedEndpoint, message func(msg)) {
			message(msg{Type: "restart", InputHeld: true, TargetPane: 7})
		},
		func(m *machineClient, e *managedEndpoint, _ func(msg)) {
			reconnected(e)
			m.endHold(e)
		},
	}
	for from := 0; from <= len(steps); from++ {
		for to := from; to <= len(steps); to++ {
			m, e, message := holdFixture(t)
			sent, connection := "", e.connection
			for n := 0; n <= len(steps); n++ {
				if n == from {
					if err := m.input(start); err != nil {
						t.Fatal(err)
					}
				}
				if n == to {
					// Within one phase the paste is whole.
					if from != to {
						e.shownPane = 9 // the screen changed meanwhile
					}
					if err := m.input(end); err != nil || m.notice != "" {
						t.Fatalf("began in phase %d, ended in %d: %v, notice %q", from, to, err, m.notice)
					}
					e.shownPane = 7
				}
				if n < len(steps) {
					steps[n](m, e, message)
				}
			}
			sent = sentOn(t, connection) + " " + sentOn(t, e.connection)
			if strings.Count(sent, "\x1b[200~p\x1b[201~") != 1 || from != to && !strings.Contains(sent, "\x1b[200~p\x1b[201~@7") {
				t.Fatalf("began in phase %d, ended in %d: sent %q", from, to, sent)
			}
		}
	}
}

// A display that comes back late answers a server that is gone. It must still
// read that the server was replaced, or it neither upgrades nor keeps the keys.
func TestALateAnswerDoesNotHideTheReplacement(t *testing.T) {
	ours, theirs := net.Pipe()
	theirs.Close()
	w := &writer{conn: closedPipe{ours}, available: endpoint.Current().Generation, methods: endpoint.Current().Methods}
	err := w.send(msg{Type: endpoint.InputHeldMessage})
	if !isClosedRenderAck(err) {
		t.Fatalf("the connection fails with %v", err)
	}
	m, e, message := holdFixture(t)
	e.connection.writeErr = err
	message(msg{Type: "input_hold"})
	typeKeys(t, m, "a")
	message(msg{Type: "restart", TargetPane: 7})
	if !e.restarting || e.hold == nil || m.notice != "" {
		t.Fatalf("restarting %v, hold %+v, notice %q", e.restarting, e.hold, m.notice)
	}
	next := reconnected(e)
	m.endHold(e)
	if got := sentOn(t, next); got != "a@7" {
		t.Fatalf("sent %q", got)
	}
}

type closedPipe struct{ net.Conn }

func (closedPipe) Write([]byte) (int, error) { return 0, syscall.EPIPE }

// Text for a dialog has no pane; sent during a hold nobody would read it.
func TestDialogPasteDuringAHoldIsRefused(t *testing.T) {
	m, e, message := holdFixture(t)
	message(msg{Type: "input_hold"})
	if err := m.sendModalPaste("local", "p"); err == nil {
		t.Fatal("the paste is sent after the answer")
	}
	if got := sentOn(t, e.connection); got != "input_held" {
		t.Fatalf("sent %q", got)
	}
}

// A machine that never comes back does not keep the client from upgrading.
func TestAnExpiredHoldEnds(t *testing.T) {
	m, e, message := holdFixture(t)
	message(msg{Type: "restart", InputHeld: true, TargetPane: 7})
	m.notice = ""
	typeKeys(t, m, "a")
	e.restarting = false // as for a remote machine
	m.advance(e.hold.expires)
	if e.hold != nil || m.notice != endpoint.HeldInputLost {
		t.Fatalf("hold %+v, notice %q", e.hold, m.notice)
	}
	// The next server may come back in the same moment, before the clock is read.
	m, e, message = holdFixture(t)
	message(msg{Type: "input_hold"})
	typeKeys(t, m, "a")
	e.hold.expires = time.Now()
	message(msg{Type: "input_resume", InputHeld: true, TargetPane: 7})
	if got := sentOn(t, e.connection); got != "input_held" || m.notice != endpoint.HeldInputLost {
		t.Fatalf("sent %q, notice %q", got, m.notice)
	}
}

func TestClientUpgradeWaitsForHeldKeys(t *testing.T) {
	m, reader, _ := upgradeInputFixture(t)
	m.endpoints["local"].beginHold()
	incoming := make(chan input.Event)
	close(incoming)
	var wait upgradeWait
	if err := m.prepareUpgrade(t.Context(), reader, incoming); !errors.As(err, &wait) {
		t.Fatalf("the client upgrades and forgets the held keys: %v", err)
	}
}

// A server may announce its replacement while the client waits to upgrade.
func TestClientUpgradeWaitsForAHoldThatBeginsMeanwhile(t *testing.T) {
	m, reader, _ := upgradeInputFixture(t)
	e := m.endpoints["local"]
	go func() { // the writer
		for range e.connection.wake {
			e.connection.queueMu.Lock()
			e.connection.queue = nil
			e.connection.queueMu.Unlock()
		}
	}()
	defer close(e.connection.wake)
	typeKeys(t, m, "a")
	e.connection.queueMu.Lock()
	e.connection.queue = nil
	e.connection.queueMu.Unlock()
	m.events = make(chan endpointEvent)
	go func() {
		m.events <- endpointEvent{id: "local", message: msg{Type: "input_hold"}}
	}()
	incoming := make(chan input.Event)
	close(incoming)
	var wait upgradeWait
	if err := m.prepareUpgrade(t.Context(), reader, incoming); !errors.As(err, &wait) {
		t.Fatalf("the client leaves in the middle of a handoff: %v", err)
	}
}

// The machine on the screen changes in the middle of a paste, after an earlier
// whole paste into the one that is shown then.
func TestAPasteDoesNotFollowTheScreenToAnotherMachine(t *testing.T) {
	m, e, _ := holdFixture(t)
	typeKeys(t, m, "\x1b[200~whole\x1b[201~")
	remote := &managedEndpoint{attempt: e.attempt, snapshot: e.snapshot}
	reconnected(remote)
	m.endpoints["remote"] = remote
	m.active = "remote"
	if err := m.input(input.Event{Kind: input.KindUnknown, Raw: []byte("\x1b[200~")}); err != nil {
		t.Fatal(err)
	}
	m.active = "local"
	if err := m.input(input.Event{Kind: input.KindPaste, Text: "remote text"}); err != nil {
		t.Fatal(err)
	}
	typeKeys(t, m, "a")
	if got := sentOn(t, e.connection) + sentOn(t, remote.connection); got != "\x1b[200~whole\x1b[201~ a" || m.notice != endpoint.HeldInputLost {
		t.Fatalf("sent %q, notice %q", got, m.notice)
	}
}

// A handoff that begins and fails during a paste is a gap in it as well.
func TestAPasteAcrossAFailedHandoffGoesToItsPane(t *testing.T) {
	m, e, message := holdFixture(t)
	if err := m.input(input.Event{Kind: input.KindUnknown, Raw: []byte("\x1b[200~")}); err != nil {
		t.Fatal(err)
	}
	message(msg{Type: "input_hold"})
	message(msg{Type: "input_resume", InputHeld: true, TargetPane: 7})
	if err := m.input(input.Event{Kind: input.KindPaste, Text: "p"}); err != nil {
		t.Fatal(err)
	}
	if got := sentOn(t, e.connection); got != "input_held \x1b[200~p\x1b[201~@7" || m.notice != "" {
		t.Fatalf("sent %q, notice %q", got, m.notice)
	}
}

// A connection that ends without a word may come back to a server with other
// panes of the same numbers.
func TestAPasteAcrossALostConnectionIsDropped(t *testing.T) {
	const begin, hold, resume, restart, back, lost = "begin", "hold", "resume", "restart", "back", "lost"
	for _, test := range []struct {
		steps []string
		want  string
	}{
		{[]string{begin, lost, back}, ""},
		{[]string{begin, hold, lost, back}, ""},
		{[]string{begin, hold, resume, lost, back}, ""},
		{[]string{hold, begin, resume, lost, back}, ""},
		{[]string{begin, hold, restart, back, lost, back}, ""},
		{[]string{hold, begin, lost, lost, back}, ""},
		// Announced: it may take a few attempts to come back.
		{[]string{begin, hold, restart, back}, "\x1b[200~p\x1b[201~@7"},
		{[]string{begin, hold, restart, lost, lost, back}, "\x1b[200~p\x1b[201~@7"},
		{[]string{hold, begin, restart, lost, back}, "\x1b[200~p\x1b[201~@7"},
	} {
		m, e, message := holdFixture(t)
		for _, step := range test.steps {
			switch step {
			case begin:
				if err := m.input(input.Event{Kind: input.KindUnknown, Raw: []byte("\x1b[200~")}); err != nil {
					t.Fatal(err)
				}
			case hold:
				message(msg{Type: "input_hold"})
			case resume:
				message(msg{Type: "input_resume", InputHeld: true, TargetPane: 7})
			case restart:
				message(msg{Type: "restart", InputHeld: true, TargetPane: 7})
			case lost:
				m.fail("local", errors.New("EOF"))
			case back:
				reconnected(e)
				m.endHold(e)
			}
		}
		e.shownPane, m.notice = 7, ""
		if err := m.input(input.Event{Kind: input.KindPaste, Text: "p"}); err != nil {
			t.Fatal(err)
		}
		if got := sentOn(t, e.connection); got != test.want || (m.notice == endpoint.HeldInputLost) != (test.want == "") {
			t.Errorf("%v: sent %q, notice %q", test.steps, got, m.notice)
		}
	}
}

// What began in a dialog or a mode has no pane to go to on the next server.
func TestAPasteIntoAModeEndsWithItsServer(t *testing.T) {
	m, e, message := holdFixture(t)
	e.shownPane = -1
	if err := m.input(input.Event{Kind: input.KindUnknown, Raw: []byte("\x1b[200~")}); err != nil {
		t.Fatal(err)
	}
	message(msg{Type: "input_hold"})
	message(msg{Type: "restart", InputHeld: true, TargetPane: 7})
	next := reconnected(e)
	m.endHold(e)
	e.shownPane, m.notice = 7, ""
	if err := m.input(input.Event{Kind: input.KindPaste, Text: "p"}); err != nil {
		t.Fatal(err)
	}
	if got := sentOn(t, next); got != "" || m.notice != endpoint.HeldInputLost {
		t.Fatalf("sent %q, notice %q", got, m.notice)
	}
}

// Whole pastes made while another machine is being shown wait for it.
func TestAPasteWaitsForTheMachineBeingShown(t *testing.T) {
	m, _, _ := holdFixture(t)
	remote := &managedEndpoint{shownPane: 3}
	reconnected(remote)
	m.endpoints["remote"] = remote
	m.pending = &pendingMachine{id: "remote", deadline: time.Now().Add(time.Minute)}
	typeKeys(t, m, "\x1b[200~p\x1b[201~")
	keys := m.pending.keys
	m.pending, m.active = nil, "remote"
	for _, event := range keys {
		if err := m.input(event); err != nil {
			t.Fatal(err)
		}
	}
	if got := sentOn(t, remote.connection); got != "\x1b[200~p\x1b[201~" || m.notice != "" {
		t.Fatalf("sent %q, notice %q", got, m.notice)
	}
}

// The server stays away for longer than the limit: keys typed after it are
// lost, but not silently.
func TestKeysTypedAfterTheLimitAreMissedAloud(t *testing.T) {
	m, e, message := holdFixture(t)
	message(msg{Type: "restart", InputHeld: true, TargetPane: 7})
	m.advance(e.hold.expires)
	if m.notice == endpoint.HeldInputLost {
		t.Fatal("nothing was typed yet")
	}
	typeKeys(t, m, "a")
	next := reconnected(e)
	m.endHold(e)
	if got := sentOn(t, next); got != "" || m.notice != endpoint.HeldInputLost {
		t.Fatalf("sent %q, notice %q", got, m.notice)
	}
}

// The connection breaks at the moment the display may type again.
func TestHeldKeysThatCannotBeSentAreMissedAloud(t *testing.T) {
	m, e, message := holdFixture(t)
	message(msg{Type: "input_hold"})
	typeKeys(t, m, "a")
	e.connection.writeErr = errors.New("closed")
	message(msg{Type: "input_resume", InputHeld: true, TargetPane: 7})
	if m.notice != endpoint.HeldInputLost || e.hold != nil {
		t.Fatalf("notice %q, hold %+v", m.notice, e.hold)
	}
}

// The upgrade finds a paste that may not be sent among other keys: those are
// sent, and the next client says that something is missing.
func TestClientUpgradeSendsTheKeysAfterADroppedPaste(t *testing.T) {
	m, reader, sent := upgradeInputFixture(t)
	if err := m.input(input.Event{Kind: input.KindUnknown, Raw: []byte("\x1b[200~")}); err != nil {
		t.Fatal(err)
	}
	m.endpoints["local"].attempt++
	incoming := make(chan input.Event)
	close(incoming)
	reader.unsent = []input.Event{{Kind: input.KindPaste, Text: "p"}, typedKey("a"), typedKey("b")}
	ctx, cancel := context.WithTimeout(t.Context(), 500*time.Millisecond) // no writer here: the queue stays
	defer cancel()
	err := m.prepareUpgrade(ctx, reader, incoming)
	if got := sent(); !errors.Is(err, context.DeadlineExceeded) || got != "ab" || len(m.held) != 0 {
		t.Fatalf("%v: sent %q, left %+v", err, got, m.held)
	}
	if dropped := m.settings.upgrade.state.Dropped; !strings.Contains(dropped, inputUnconfirmed) {
		t.Fatalf("the next client is told %q", dropped)
	}
}

// Beyond the limit nothing is kept in memory.
func TestTooMuchHeldInputIsNotKept(t *testing.T) {
	m, e, message := holdFixture(t)
	message(msg{Type: "input_hold"})
	big := "\x1b[200~" + strings.Repeat("x", inputHoldBytes/2) + "\x1b[201~"
	for range 5 {
		typeKeys(t, m, big)
	}
	if len(e.hold.items) != 0 || !e.hold.lost {
		t.Fatalf("%d items kept", len(e.hold.items))
	}
	message(msg{Type: "input_resume", InputHeld: true, TargetPane: 7})
	if got := sentOn(t, e.connection); got != "input_held" || m.notice != endpoint.HeldInputLost {
		t.Fatalf("sent %q, notice %q", got, m.notice)
	}
}

// One server would have put the keys in another pane than the next one.
func TestTwoServersThatNameDifferentPanesGetNothing(t *testing.T) {
	m, e, message := holdFixture(t)
	message(msg{Type: "input_hold"})
	typeKeys(t, m, "a")
	message(msg{Type: "restart", InputHeld: true, TargetPane: 8})
	reconnected(e)
	message(msg{Type: "input_hold"})
	message(msg{Type: "restart", InputHeld: true, TargetPane: 7})
	next := reconnected(e)
	m.endHold(e)
	if got := sentOn(t, next); got != "" || m.notice != endpoint.HeldInputLost {
		t.Fatalf("sent %q, notice %q", got, m.notice)
	}
}
