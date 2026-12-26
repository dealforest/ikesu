package client

import (
	"testing"
	"time"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/input"
)

// The open answer view took every click and every key, so the person could not
// go to another space until they answered or pressed Esc (owner, 2026-12-25).
func TestAnswerViewLetsYouLeaveAndKeepsTheDraft(t *testing.T) {
	h := newRightMachineHarness(t)
	m, e := h.m, h.m.endpoints["local"]
	cfg, err := config.Decode([]byte("onboarding=false\n[keys]\nnext_workspace='cmd+j'\nprevious_workspace='cmd+k'\n"))
	if err != nil {
		t.Fatal(err)
	}
	if err := e.connection.enqueue(msg{Type: "view_config", Config: &cfg}); err != nil {
		t.Fatal(err)
	}
	h.until("configured keys", func() bool { return len(e.snapshot.SidebarConfig.ActionBindings("next_workspace")) == 1 })
	first := e.snapshot.State.ActiveWorkspace().ID
	h.api("local", api.MethodWorkspaceCreate, api.WorkspaceCreateParams{})
	h.until("second space", func() bool { return len(e.snapshot.State.Workspaces) == 2 })
	second := e.snapshot.State.Workspaces[1].ID
	at := func(space int) func() bool {
		return func() bool { return m.pending == nil && e.snapshot.State.ActiveWorkspace().ID == space }
	}
	send := func(events ...input.Event) {
		t.Helper()
		for _, event := range events {
			if err := m.input(event); err != nil {
				t.Fatal(err)
			}
		}
	}
	key := func(code rune, mod uv.KeyMod, text string) input.Event {
		return input.Event{Kind: input.KindKey, Key: uv.Key{Code: code, Mod: mod, Text: text}}
	}
	click := func(space int) {
		t.Helper()
		for _, hit := range m.sidebar.Hits {
			if hit.Machine == "local" && hit.Workspace == space && !hit.Header {
				for _, kind := range []input.Kind{input.KindMouseClick, input.KindMouseRelease} {
					send(input.Event{Kind: kind, Mouse: uv.Mouse{X: hit.Rect.X + 2, Y: hit.Rect.Y, Button: uv.MouseLeft}})
				}
				return
			}
		}
		t.Fatalf("space %d is not in the sidebar", space)
	}
	if e.snapshot.State.ActiveWorkspace().ID != first {
		click(first)
	}
	h.until("first space", at(first))
	h.api("local", api.MethodDecisionCreate, api.DecisionCreateParams{Kind: "command_guard", Title: "guard approval", AllowText: true, Origin: &api.DecisionOrigin{PaneID: "p1", Command: "true"},
		Options: []api.DecisionOption{{ID: "approve", Label: "approve", Role: "approve"}, {ID: "reject", Label: "reject", Role: "reject"}}})
	opened := func() bool { return e.guardApproval.takesKeys() && m.regions.ApprovalRect.W > 0 }
	h.until("answer view", opened)
	decision := e.guardApproval.open
	send(key('2', 0, "2"), key('a', 0, "a"), key('b', 0, "b"))
	kept := func(how string) {
		t.Helper()
		h.until("answer view after "+how, opened)
		if s := &e.guardApproval; s.open != decision || s.selected != "reject" || s.reason != "ab" || s.waiting {
			t.Fatalf("after %s: open=%q selected=%q reason=%q waiting=%v", how, s.open, s.selected, s.reason, s.waiting)
		}
		if len(e.guardApproval.pending) != 1 {
			t.Fatalf("%s answered the decision", how)
		}
	}
	kept("typing")

	// A click on the window itself stays with it.
	r := m.regions.ApprovalRect
	send(input.Event{Kind: input.KindMouseClick, Mouse: uv.Mouse{X: r.X + 1, Y: r.Y + 1, Button: uv.MouseLeft}},
		input.Event{Kind: input.KindMouseRelease, Mouse: uv.Mouse{X: r.X + 1, Y: r.Y + 1, Button: uv.MouseLeft}})
	kept("a click inside")

	click(second)
	h.until("second space by a click", at(second))
	if e.guardApproval.open != "" {
		t.Fatal("the answer view followed to another space")
	}
	click(first)
	h.until("first space by a click", at(first))
	kept("clicking away and back")

	send(key('j', uv.ModSuper, ""))
	h.until("second space by a shortcut", at(second))
	send(key('k', uv.ModSuper, ""))
	h.until("first space by a shortcut", at(first))
	kept("a shortcut away and back")

	// The prefix works too: prefix+w opens the picker over the view, and
	// closing it brings the view back as it was.
	send(input.Event{Kind: input.KindKey, Key: uv.Key{Code: 'b', Mod: uv.ModCtrl}, Raw: []byte{2}}, input.Event{Kind: input.KindKey, Key: uv.Key{Code: 'w', Text: "w"}, Raw: []byte("w")})
	h.until("space picker", func() bool { return e.snapshot.Navigator != nil || e.snapshot.ModeHint != "" })
	send(input.Event{Kind: input.KindKey, Key: uv.Key{Code: uv.KeyEscape}, Raw: []byte{27}})
	h.until("picker closed", func() bool { return e.snapshot.Navigator == nil && e.snapshot.ModeHint == "" })
	kept("the picker")

	// The space search takes its own keys: "2" and Enter pick a space there.
	send(input.Event{Kind: input.KindKey, Key: uv.Key{Code: 'b', Mod: uv.ModCtrl}, Raw: []byte{2}})
	h.until("prefix", func() bool { return e.snapshot.Prefix })
	send(input.Event{Kind: input.KindKey, Key: uv.Key{Code: '/', Text: "/"}, Raw: []byte("/")})
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}
	h.until("space search", func() bool { return m.search != nil && e.guardApproval.open == "" })
	send(key('1', 0, "1"), key(uv.KeyEscape, 0, ""))
	if m.search != nil {
		t.Fatal("Esc did not reach the search")
	}
	if err := m.paint(); err != nil {
		t.Fatal(err)
	}
	// An Enter typed for what was there before must not answer.
	send(key(uv.KeyEnter, 0, ""))
	kept("an early Enter")
	e.guardApproval.pause = time.Time{}

	// Only the one key after the prefix leaves the view, even while the
	// snapshot still shows the prefix.
	e.snapshot.Prefix = true
	if m.leavesApproval(e, key('1', 0, "1")) {
		t.Fatal("a key after a used prefix would reach the pane")
	}
	e.snapshot.Prefix = false

	// The same after a second prefix key, which the server passes to the pane.
	ctrlB := input.Event{Kind: input.KindKey, Key: uv.Key{Code: 'b', Mod: uv.ModCtrl}, Raw: []byte{2}}
	send(ctrlB, ctrlB)
	if m.leavesApproval(e, key('1', 0, "1")) {
		t.Fatal("a key after a doubled prefix would reach the pane")
	}
	// And when the server did not start to wait (the prefix left a mode).
	send(ctrlB)
	h.until("the prefix handled", func() bool { return e.processedInput >= e.prefixInput && e.snapshot.Prefix })
	if !m.leavesApproval(e, key('1', 0, "1")) {
		t.Fatal("the key after a pending prefix must leave the view")
	}
	e.snapshot.Prefix = false
	if m.leavesApproval(e, key('1', 0, "1")) {
		t.Fatal("a key would reach the pane although the server waits for none")
	}
	send(ctrlB)
	h.until("the prefix ended", func() bool { return e.processedInput >= e.connection.lastSentInput() && !e.snapshot.Prefix })
	kept("prefix keys")

	// Asked for by its key, the view takes the next key at once.
	send(ctrlB, key('a', 0, "a"), key('c', 0, "c"))
	if s := &e.guardApproval; s.open != decision || s.selected != "reject" || s.reason != "abc" {
		t.Fatalf("a key right after opening: open=%q selected=%q reason=%q", s.open, s.selected, s.reason)
	}

	send(key(uv.KeyEnter, 0, ""))
	h.until("answered", func() bool { return len(e.guardApproval.pending) == 0 })
}
