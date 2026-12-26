package client

import (
	"encoding/base64"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/tui"
)

// desktopApp is read once: Ikesu.app sets the variable on the client it runs.
var desktopApp = config.DesktopApp()

// localKeys is this client's own key config (the local machine's), with the
// ⌘ defaults Ikesu.app adds. These keys act on whichever machine the client
// shows, so a remote machine's own config does not decide them. It is
// worked out once per local snapshot, not per key.
func (m *machineClient) localKeys() (config.Config, bool) {
	local := m.endpoints["local"]
	if local == nil || local.snapshot == nil {
		return config.Config{}, false
	}
	if m.localKeysFrom != local.snapshot || m.localKeysDesktop != desktopApp {
		m.localKeysFrom, m.localKeysDesktop = local.snapshot, desktopApp
		m.localKeysConfig = local.snapshot.SidebarConfig
		if desktopApp {
			m.localKeysConfig = m.localKeysConfig.WithDesktopKeys()
		}
		m.localKeysOwners = keyOwners(m.localKeysConfig)
	}
	return m.localKeysConfig, true
}

// viewKeyActions are the actions the client resolves with localKeys and
// names on the key it sends to the shown machine (tui.ViewActionAllowed).
var viewKeyActions = map[string]bool{
	"switch_workspace": true, "next_workspace": true, "previous_workspace": true,
	"focus_history_back": true, "focus_history_forward": true,
	"zoom_focus_cycle": true, "toggle_sidebar_visible": true, "toggle_right_sidebar_visible": true,
}

// keyOwner is one key of the local config: an action's, or a custom
// command's (action "").
type keyOwner struct {
	action string
	chord  config.Chord
}

func keyOwners(c config.Config) []keyOwner {
	actions, commands := c.EffectiveKeys()
	var owners []keyOwner
	add := func(action, spec string) {
		if chord, err := config.ParseChord(spec); err == nil && !chord.Prefix {
			owners = append(owners, keyOwner{action, chord})
		}
	}
	for _, cmd := range commands {
		for _, spec := range splitKeys(cmd.Key) {
			add("", spec)
		}
	}
	for _, a := range actions {
		for _, spec := range a.Keys {
			add(a.Action, spec)
		}
	}
	return owners
}

func splitKeys(keys string) []string {
	var out []string
	start := 0
	for i := 0; i <= len(keys); i++ {
		if i == len(keys) || keys[i] == ' ' {
			if i > start {
				out = append(out, keys[start:i])
			}
			start = i + 1
		}
	}
	return out
}

const keyMods = uv.ModShift | uv.ModAlt | uv.ModCtrl | uv.ModMeta | uv.ModHyper | uv.ModSuper

// viewKeyAction finds the action this client's own config gives the key.
// A key with an owner whose modifiers match exactly belongs to that owner
// (⌘⇧[ is not ⌘[, though punctuation also matches with Shift left on); a
// looser match counts only when no key matches exactly. Keys after the
// prefix belong to the shown machine.
func (m *machineClient) viewKeyAction(event input.Event) (string, int, bool) {
	if event.Kind != input.KindKey {
		return "", 0, false
	}
	active := m.endpoints[m.active]
	if active == nil || active.connection == nil || active.connection.writer == nil || active.snapshot == nil || active.snapshot.Prefix {
		return "", 0, false
	}
	if !endpoint.Allows(active.connection.writer.available, 1, active.connection.writer.methods, endpoint.ViewActionMessage) {
		return "", 0, false
	}
	if _, ok := m.localKeys(); !ok {
		return "", 0, false
	}
	owner, ok := ownerOf(m.localKeysOwners, event.Key)
	if !ok || !viewKeyActions[owner.action] {
		return "", 0, false
	}
	if workspaceCycleCommand(active.snapshot.SidebarConfig, event.Key) {
		// The shown machine's own command on this key keeps it.
		return "", 0, false
	}
	if (owner.action == "next_workspace" || owner.action == "previous_workspace") && !(len(m.order) < 2 && m.oyagoi == nil) {
		// With several machines or HQ the client moves along its own
		// sidebar (workspaceCycleInput); a key it declined is the key.
		return "", 0, false
	}
	index := 0
	if owner.action == "switch_workspace" {
		code := event.Key.Code
		if owner.chord.Indexed {
			code = owner.chord.IndexCode(event.Key)
		}
		if code < '1' || code > '9' {
			return "", 0, false
		}
		index = int(code - '1')
	}
	if !tui.ViewActionAllowed(owner.action, index) {
		return "", 0, false
	}
	return owner.action, index, true
}

func ownerOf(owners []keyOwner, key uv.Key) (keyOwner, bool) {
	for _, exact := range []bool{true, false} {
		for _, owner := range owners {
			if !owner.chord.Match(key, false) {
				continue
			}
			if exact && !owner.chord.Indexed && owner.chord.Key.Mod != key.Mod&keyMods {
				continue
			}
			return owner, true
		}
	}
	return keyOwner{}, false
}

// sendKeyAction sends the key as it is, naming the action this client's
// config gives it. It is numbered and ordered like every other key; the
// shown machine runs the action where its own binding would run.
func (m *machineClient) sendKeyAction(id string, data []byte, name string, index int) error {
	e := m.endpoints[id]
	if e == nil {
		return nil
	}
	if e.paste != nil {
		e.paste.held = append(e.paste.held, clipboardItem{data: append([]byte(nil), data...), action: name, actionIndex: index})
		return nil
	}
	if e.holdInput(clipboardItem{data: data, action: name, actionIndex: index}) || e.connection == nil {
		return nil
	}
	if e.connection.writer == nil || !endpoint.Allows(e.connection.writer.available, 1, e.connection.writer.methods, endpoint.ViewActionMessage) {
		return m.sendInput(id, data)
	}
	return e.connection.enqueue(msg{Type: "input", Data: base64.StdEncoding.EncodeToString(data), ViewAction: name, ActionIndex: index})
}
