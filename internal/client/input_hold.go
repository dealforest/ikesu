package client

import (
	"bytes"
	"cmp"
	"encoding/base64"
	"time"

	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/render"
)

// Longer than any replacement: 17.3 s measured with 40 panes and six handoffs
// in a row, 120 s if every wait of the server and the reconnect runs out.
const inputHoldLimit, inputHoldBytes = 3 * time.Minute, 64 << 10

// inputHold keeps what is typed while a server is replaced, in memory only. It
// is sent once, after the replacement, or dropped with a notice.
type inputHold struct {
	expires   time.Time
	restarted bool // "restart" came: the next connection gets the keys
	pane      int  // where the server, all keys before the hold handled, puts a letter: -1 nowhere, 0 it is too old to say
	lost      bool // some of it may not be sent, so none of it is
	size      int
	items     []clipboardItem
}

func (e *managedEndpoint) beginHold() {
	e.holds, e.hold = e.holds+1, &inputHold{expires: time.Now().Add(inputHoldLimit)}
}

// answered takes a server's word. Two servers that name different panes: nobody knows.
func (e *managedEndpoint) answered(message msg) {
	if h := e.hold; h != nil {
		pane, unread := cmp.Or(message.TargetPane, -1), message.ProcessedInput < e.connection.lastSentInput()
		h.lost, h.pane = h.lost || !message.InputHeld && unread || h.pane != 0 && h.pane != pane, pane
	}
}

// missInput says that something typed did not arrive, by the next client too.
func (m *machineClient) missInput() error {
	m.notify(endpoint.HeldInputLost)
	if upgrade := m.settings.upgrade; upgrade != nil {
		upgrade.state.sayOnce(inputUnconfirmed)
	}
	_ = m.paint()
	return nil // what is typed after it goes on
}

// plainPane is the pane a letter typed on this screen goes to, -1 if a mode or a menu takes it.
func plainPane(in *render.Input) int {
	if in.Prefix || in.ModeHint != "" || in.Copy != nil || in.Dialog != nil || in.Menu != nil || in.Help != nil || in.Settings != nil || in.Navigator != nil || in.State.Mobile() && in.MobileSwitcher {
		return -1
	}
	return in.State.FocusedManagedPane()
}

// holdInput takes a key or a paste. Mouse and focus go their usual way.
func (e *managedEndpoint) holdInput(item clipboardItem) bool {
	mouse := bytes.HasPrefix(item.data, []byte("\x1b[<")) || bytes.HasPrefix(item.data, []byte("\x1b[M"))
	if e.hold == nil || mouse || string(item.data) == "\x1b[I" || string(item.data) == "\x1b[O" {
		return false
	}
	item.data, item.pane = bytes.Clone(item.data), cmp.Or(item.pane, e.shownPane)
	e.hold.size += len(item.data)
	e.hold.items = append(e.hold.items, item)
	if e.hold.lost = e.hold.lost || e.hold.size > inputHoldBytes; e.hold.lost {
		e.hold.items = nil
	}
	return true
}

// holdDisconnected runs when a connection ends. Without "restart" nobody knows
// what the server handled, and keys already sent on are not sent again. With
// all, the next connection is not for the keys either. An open paste is no better.
func (m *machineClient) holdDisconnected(e *managedEndpoint, all bool) {
	lost := e.heldSent > e.processedInput
	if e.heldSent = 0; all || e.hold == nil || !e.hold.restarted {
		if m.pasteAt[0] == e {
			m.pastePane = -1
		}
		lost = lost || e.hold != nil && (e.hold.lost || len(e.hold.items) != 0)
		e.hold = nil
	}
	if lost {
		m.notify(endpoint.HeldInputLost)
	}
}

// endHold queues what was typed meanwhile, before any later key is read.
func (m *machineClient) endHold(e *managedEndpoint) {
	h := e.hold
	if e.hold = nil; h == nil || len(h.items) == 0 && !h.lost {
		return
	}
	ok := !h.lost && !e.guardApproval.takesKeys() && time.Now().Before(h.expires)
	for i := 0; ok && i < len(h.items); i++ { // another pane: typed on a screen that was out of date
		ok = (h.pane == 0 || h.pane == h.items[i].pane) && e.sendHeld(h.items[i])
	}
	if !ok {
		_ = m.missInput()
	}
}

// sendHeld sends input to its pane or nowhere. A shortcut may move the focus.
func (e *managedEndpoint) sendHeld(item clipboardItem) bool {
	if c := e.connection; c == nil || item.action != "" || item.pane <= 0 || !endpoint.Allows(c.writer.available, 1, c.writer.methods, endpoint.InputHeldMessage) {
		return false
	}
	err := e.connection.enqueue(msg{Type: "input", Data: base64.StdEncoding.EncodeToString(item.data), TargetPane: item.pane})
	e.heldSent = e.connection.lastSentInput()
	return err == nil
}
