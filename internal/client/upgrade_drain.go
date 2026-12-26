package client

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/input"
)

type upgradeWait string

func (w upgradeWait) Error() string { return string(w) }

const upgradeInputWait, upgradeInputLimit = upgradeWait("input is still arriving before client upgrade"), 5 * time.Second

// awaitUpgradeInput reports whether to wait for the rest of the input. A paste
// or an escape sequence ends by itself; half a character is given up.
func (m *machineClient) awaitUpgradeInput(reader *machineInputState) bool {
	if !m.upgradeInputNoted {
		m.upgradeInputNoted = true
		logUpgradeFailure(m.session, m.clientVersion, m.settings.upgrade.identity, upgradeInputWait)
	}
	at := reader.stuckAt.Load()
	return at == 0 || time.Since(time.Unix(0, at)) < upgradeInputLimit
}

// prepareUpgrade runs after the terminal reader has stopped, while writers
// and the selected endpoints are still alive.
func (m *machineClient) prepareUpgrade(ctx context.Context, reader *machineInputState, incoming <-chan input.Event) error {
	pending := append([]input.Event(nil), m.held...)
	m.held = nil
	for event := range incoming {
		pending = append(pending, event)
	}
	pending = append(pending, reader.unsent...)
	reader.unsent = nil
	reader.pending.Store(reader.framer.Pending()) // it stopped before it could say so
	reader.noteStuck(false)
	if m.pending != nil || len(m.settings.retryQueued) != 0 || len(m.endpoints["local"].restartInput) != 0 || len(m.endpoints["local"].restartHeld) != 0 || (len(pending) != 0 && (m.regions == nil || m.endpoints[m.active].connection == nil)) {
		m.held = pending
		return upgradeWait("cannot send pending input before client upgrade")
	}
	for i, event := range pending {
		if err := ctx.Err(); err != nil {
			m.held = append(m.held, pending[i:]...)
			return err
		}
		if err := m.input(event); err != nil {
			m.held = append(m.held, pending[i:]...)
			return fmt.Errorf("send input before client upgrade: %w", err)
		}
		if m.pending != nil {
			m.held = append(m.held, pending[i+1:]...)
			return upgradeWait("input destination is changing during client upgrade")
		}
	}
	if reader.framer.Pending() { // the keys before it were just sent
		if m.awaitUpgradeInput(reader) {
			return upgradeInputWait
		}
		m.settings.upgrade.state.sayOnce(inputCutOff)
	}
	m.upgradeInputNoted = false
	local := m.endpoints["local"]
	if local.restarting || len(local.restartInput) != 0 || len(local.restartHeld) != 0 {
		return upgradeWait("local input is waiting for reconnection before client upgrade")
	}
	for id, endpoint := range m.endpoints {
		if endpoint.paste != nil {
			return upgradeWait("clipboard input is pending before client upgrade")
		}
		if endpoint.connection != nil {
			if err := endpoint.connection.waitEmpty(ctx); err != nil {
				return fmt.Errorf("drain %s input before client upgrade: %w", id, err)
			}
		}
	}
	if err := m.awaitInputRead(ctx); err != nil {
		return err
	}
	if local.restarting {
		return upgradeWait("local input is waiting for reconnection before client upgrade")
	}
	return nil
}

const (
	inputReadWait    = 2 * time.Second
	inputCutOff      = ": 入力途中の文字を捨てました。打ち直してください"
	inputUnconfirmed = ": 直前の入力が届いたか確認できません。画面を確かめてください"
)

// pumpEnd is the end of the session while an upgrade waits.
type pumpEnd pumpResult

func (pumpEnd) Error() string { return "session ended before client upgrade" }

// awaitInputRead waits until the servers handled the input sent to them: it is
// lost with this connection if they have not read it, or hold it for a frame.
// Nothing new is typed meanwhile; everything else goes on.
func (m *machineClient) awaitInputRead(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, inputReadWait)
	defer cancel()
	unread, unknown := map[string]*endpointConnection{}, false
	for id, e := range m.endpoints {
		if c := e.connection; c != nil && e.processedInput < c.lastSentInput() {
			unread[id] = c
		} else if c != nil && c.sentUnnumbered.Load() {
			unknown = true
		}
	}
	for len(unread) != 0 {
		select {
		case event := <-m.events:
			if result, done := m.event(event); done && result != pumpUpgrade {
				return pumpEnd(result)
			}
			for id, c := range unread {
				e := m.endpoints[id]
				if e == nil || e.connection != c {
					unknown = true
				} else if e.processedInput < c.lastSentInput() {
					continue
				}
				delete(unread, id)
			}
		case <-ctx.Done():
			unknown = true
			clear(unread)
		}
	}
	if unknown {
		m.settings.upgrade.state.sayOnce(inputUnconfirmed)
	}
	return nil
}

// sayOnce adds a notice that an upgrade put off before may have handed down.
func (s *upgradeState) sayOnce(notice string) {
	if !strings.Contains(s.Dropped, notice) {
		s.Dropped += notice
	}
}

// upgradeFailed drops the candidate. What it had to say about the input is
// said now, and again by the next one until it was on the screen long enough.
func (m *machineClient) upgradeFailed(err error) {
	candidate := m.settings.upgrade
	logUpgradeFailure(m.session, m.clientVersion, candidate.identity, err)
	var wait upgradeWait
	if errors.As(err, &wait) {
		m.deferUpgrade()
	} else {
		m.failedUpgrades[candidate.identity] = true
	}
	m.settings.upgrade = nil
	m.lostInput = candidate.state.Dropped
	m.notify("upgrade: " + err.Error() + m.lostInput)
}
