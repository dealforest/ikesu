package server

import (
	"encoding/json"
	"sync"
	"testing"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/teststate"
)

func TestBrowserLifecycleEventsValidationAndWorkspacePurge(t *testing.T) {
	teststate.Lock(t)
	dir, done := startTestServer(t)
	defer stopServer(t, dir, done)

	var status api.BrowserStatusResult
	apiOK(t, dir, api.MethodBrowserStatus, api.BrowserCommandParams{WorkspaceID: "s1"}, &status)
	if !status.Browser.Open || status.Browser.Side != "right" || status.Browser.Revision != 0 {
		t.Fatalf("unexpected default status: %+v", status)
	}

	conn, rd := subscribe(t, dir, []string{"browser.updated"})
	defer conn.Close()

	apiOK(t, dir, api.MethodBrowserOpen, api.BrowserCommandParams{
		URL:         "localhost:5173/preview",
		Side:        "left",
		WorkspaceID: "s1",
	}, &status)
	if !status.Browser.Open || status.Browser.Side != "left" || status.Browser.URL != "http://localhost:5173/preview" {
		t.Fatalf("unexpected open result: %+v", status)
	}
	if status.Browser.Revision != 1 {
		t.Fatalf("want revision 1, got %d", status.Browser.Revision)
	}

	line, err := rd.ReadBytes('\n')
	if err != nil {
		t.Fatalf("read event: %v", err)
	}
	var env api.EventEnvelope
	if err := json.Unmarshal(line, &env); err != nil {
		t.Fatalf("unmarshal envelope: %v", err)
	}
	if env.Event != "browser_updated" {
		t.Fatalf("want event browser_updated, got %q", env.Event)
	}
	var ev api.BrowserEvent
	if err := json.Unmarshal(env.Data, &ev); err != nil {
		t.Fatalf("unmarshal browser event: %v", err)
	}
	if ev.Action != "open" || ev.Browser.Side != "left" || ev.Browser.URL != "http://localhost:5173/preview" {
		t.Fatalf("unexpected browser event: %+v", ev)
	}

	// Host matching must not treat localhost.example.org as loopback http://
	apiOK(t, dir, api.MethodBrowserURL, api.BrowserCommandParams{URL: "localhost.example.org/docs", WorkspaceID: "s1"}, &status)
	if status.Browser.URL != "https://localhost.example.org/docs" {
		t.Fatalf("localhost.example.org normalized to %q, want https://localhost.example.org/docs", status.Browser.URL)
	}

	prevRev := status.Browser.Revision
	if resp := apiReq(t, dir, api.MethodBrowserURL, api.BrowserCommandParams{URL: "https://", WorkspaceID: "s1"}); resp.Err == nil {
		t.Fatalf("expected error for invalid https://")
	}
	apiOK(t, dir, api.MethodBrowserStatus, api.BrowserCommandParams{WorkspaceID: "s1"}, &status)
	if status.Browser.Revision != prevRev {
		t.Fatalf("invalid url changed revision from %d to %d", prevRev, status.Browser.Revision)
	}

	apiOK(t, dir, api.MethodBrowserSide, api.BrowserCommandParams{Side: "swap", WorkspaceID: "s1"}, &status)
	if status.Browser.Side != "right" || !status.Browser.Open {
		t.Fatalf("swap failed: %+v", status)
	}

	apiOK(t, dir, api.MethodBrowserClose, api.BrowserCommandParams{WorkspaceID: "s1"}, &status)
	if status.Browser.Open {
		t.Fatalf("close failed: %+v", status)
	}
	if resp := apiReq(t, dir, api.MethodBrowserOpen, api.BrowserCommandParams{Side: "invalid", WorkspaceID: "s1"}); resp.Err == nil {
		t.Fatalf("expected error for invalid side on open")
	}
	apiOK(t, dir, api.MethodBrowserStatus, api.BrowserCommandParams{WorkspaceID: "s1"}, &status)
	if status.Browser.Open {
		t.Fatalf("invalid open side mutated Open to true: %+v", status)
	}
	if resp := apiReq(t, dir, api.MethodBrowserOpen, api.BrowserCommandParams{URL: "https://", WorkspaceID: "s1"}); resp.Err == nil {
		t.Fatalf("expected error for invalid url on open")
	}
	apiOK(t, dir, api.MethodBrowserStatus, api.BrowserCommandParams{WorkspaceID: "s1"}, &status)
	if status.Browser.Open {
		t.Fatalf("invalid open url mutated Open to true: %+v", status)
	}

	prevRev = status.Browser.Revision
	if resp := apiReq(t, dir, api.MethodBrowserURL, api.BrowserCommandParams{URL: "https://:443", WorkspaceID: "s1"}); resp.Err == nil {
		t.Fatalf("expected error for hostless https://:443")
	}
	var afterPortOnly api.BrowserStatusResult
	apiOK(t, dir, api.MethodBrowserStatus, api.BrowserCommandParams{WorkspaceID: "s1"}, &afterPortOnly)
	if afterPortOnly.Browser.Revision != prevRev {
		t.Fatalf("hostless url changed revision from %d to %d", prevRev, afterPortOnly.Browser.Revision)
	}

	// Workspace-specific URL is removed when workspace closes.
	var wsRes api.WorkspaceCreatedResult
	apiOK(t, dir, api.MethodWorkspaceCreate, map[string]any{"label": "tmp-ws"}, &wsRes)
	wsID := wsRes.Workspace.WorkspaceID
	var wsStatus api.BrowserStatusResult
	apiOK(t, dir, api.MethodBrowserURL, api.BrowserCommandParams{URL: "localhost:4000", WorkspaceID: wsID}, &wsStatus)
	if wsStatus.Browser.WorkspaceURLs[wsID] != "http://localhost:4000" {
		t.Fatalf("expected workspace URL recorded, got %+v", wsStatus.Browser.WorkspaceURLs)
	}
	apiOK(t, dir, api.MethodWorkspaceClose, api.WorkspaceTarget{WorkspaceID: wsID}, nil)
	var afterClose api.BrowserStatusResult
	apiOK(t, dir, api.MethodBrowserStatus, api.BrowserCommandParams{WorkspaceID: "s1"}, &afterClose)
	if _, exists := afterClose.Browser.WorkspaceURLs[wsID]; exists {
		t.Fatalf("expected closed workspace %s URL purged, still present: %+v", wsID, afterClose.Browser.WorkspaceURLs)
	}
	if afterClose.Browser.URL == "http://localhost:4000" {
		t.Fatalf("closed workspace URL leaked into browser status URL: %q", afterClose.Browser.URL)
	}

	// Concurrent workspace updates and browser operations must not race under -race.
	var wg sync.WaitGroup
	for i := 0; i < 6; i++ {
		wg.Add(2)
		go func(idx int) {
			defer wg.Done()
			if idx%2 == 0 {
				apiReq(t, dir, api.MethodBrowserSide, api.BrowserCommandParams{Side: "swap", WorkspaceID: "s1"})
			} else {
				apiReq(t, dir, api.MethodBrowserReload, api.BrowserCommandParams{WorkspaceID: "s1"})
			}
		}(i)
		go func() {
			defer wg.Done()
			apiReq(t, dir, api.MethodWorkspaceList, map[string]any{})
		}()
	}
	wg.Wait()
}

func TestBrowserHandoffStatePreserved(t *testing.T) {
	var hub browserHub
	if hub.handoffSnapshot() != nil {
		t.Fatal("uninitialized hub should return nil handoff snapshot")
	}
	hub.ensureInit()
	hub.state.Open = false
	hub.state.Side = "left"
	hub.state.URL = "http://localhost:5173/v2"
	hub.state.Revision = 20
	hub.state.ReloadSeq = 3
	hub.state.WorkspaceID = "s2"
	hub.state.WorkspaceURLs["s2"] = "http://localhost:5173/v2"

	snap := hub.handoffSnapshot()
	if snap == nil {
		t.Fatal("expected non-nil handoff snapshot")
	}
	// Mutate original to ensure snapshot is isolated.
	hub.state.WorkspaceURLs["s2"] = "mutated"

	var restored browserHub
	restored.restoreHandoff(snap, nil)
	if !restored.init || restored.state.Open || restored.state.Side != "left" ||
		restored.state.Revision != 20 || restored.state.ReloadSeq != 3 ||
		restored.state.WorkspaceURLs["s2"] != "http://localhost:5173/v2" {
		t.Fatalf("unexpected restored browser state: %+v", restored.state)
	}
	restored.deleteWorkspaceURL("s2")
	if _, ok := restored.state.WorkspaceURLs["s2"]; ok {
		t.Fatalf("deleteWorkspaceURL did not remove s2 after restore")
	}
}

// Closing, moving or reloading the browser of one space leaves the others as
// they were, in the status and in the event Ikesu.app applies.
func TestBrowserOpenBelongsToEachSpace(t *testing.T) {
	teststate.Lock(t)
	dir, done := startTestServer(t)
	defer stopServer(t, dir, done)
	var created api.WorkspaceCreatedResult
	apiOK(t, dir, api.MethodWorkspaceCreate, map[string]any{"label": "other"}, &created)
	first, second := "s1", created.Workspace.WorkspaceID
	run := func(method, ws string, p api.BrowserCommandParams) api.BrowserState {
		t.Helper()
		p.WorkspaceID = ws
		var got api.BrowserStatusResult
		apiOK(t, dir, method, p, &got)
		return got.Browser
	}
	want := func(when string, firstOpen, secondOpen bool) {
		t.Helper()
		a, b := run(api.MethodBrowserStatus, first, api.BrowserCommandParams{}), run(api.MethodBrowserStatus, second, api.BrowserCommandParams{})
		if a.Open != firstOpen || b.Open != secondOpen {
			t.Fatalf("%s: open = %v, %v; want %v, %v", when, a.Open, b.Open, firstOpen, secondOpen)
		}
	}
	run(api.MethodBrowserOpen, first, api.BrowserCommandParams{URL: "localhost:3000"})
	run(api.MethodBrowserOpen, second, api.BrowserCommandParams{URL: "localhost:4000"})
	run(api.MethodBrowserClose, first, api.BrowserCommandParams{})
	want("first closed", false, true)

	conn, rd := subscribe(t, dir, []string{"browser.updated"})
	defer conn.Close()
	for _, step := range []struct {
		method, ws string
		params     api.BrowserCommandParams
		open       bool
	}{
		{api.MethodBrowserSide, second, api.BrowserCommandParams{Side: "swap"}, true},
		{api.MethodBrowserReload, second, api.BrowserCommandParams{}, true},
		{api.MethodBrowserSide, first, api.BrowserCommandParams{Side: "swap"}, false},
		{api.MethodBrowserReload, first, api.BrowserCommandParams{}, false},
	} {
		sent := run(step.method, step.ws, step.params)
		var ev api.BrowserEvent
		for ev.Browser.Revision < sent.Revision { // earlier events come first
			line, err := rd.ReadBytes('\n')
			if err != nil {
				t.Fatal(err)
			}
			var env api.EventEnvelope
			ev = api.BrowserEvent{}
			if err := json.Unmarshal(line, &env); err != nil {
				t.Fatal(err)
			}
			if err := json.Unmarshal(env.Data, &ev); err != nil {
				t.Fatal(err)
			}
		}
		if ev.Browser.WorkspaceID != step.ws || ev.Browser.Open != step.open {
			t.Fatalf("%s for %s sent open=%v for %s, want %v", step.method, step.ws, ev.Browser.Open, ev.Browser.WorkspaceID, step.open)
		}
		want(step.method+" "+step.ws, false, true)
	}
	// A second window must be able to distinguish a layout report from
	// an explicit open or close even when the resulting state is identical.
	for _, open := range []bool{true, false} {
		sent := run(api.MethodBrowserSync, first, api.BrowserCommandParams{Open: &open})
		line, err := rd.ReadBytes('\n')
		if err != nil {
			t.Fatal(err)
		}
		var env api.EventEnvelope
		var ev api.BrowserEvent
		if err := json.Unmarshal(line, &env); err != nil {
			t.Fatal(err)
		}
		if err := json.Unmarshal(env.Data, &ev); err != nil {
			t.Fatal(err)
		}
		if ev.Action != "sync" || ev.Browser.Revision != sent.Revision || ev.Browser.WorkspaceID != first ||
			ev.Browser.Open != open || ev.Browser.URL != "http://localhost:3000" || ev.Browser.Side != "right" {
			t.Fatalf("layout report changed navigation or sent a command: %+v", ev)
		}
		want("sync", open, true)
	}
	if resp := apiReq(t, dir, api.MethodBrowserSync, api.BrowserCommandParams{WorkspaceID: first}); resp.Err == nil {
		t.Fatal("sync without open must not close a browser")
	}
	run(api.MethodBrowserURL, first, api.BrowserCommandParams{URL: "localhost:3001"})
	run(api.MethodBrowserClose, second, api.BrowserCommandParams{})
	want("second closed", true, false)
}

func TestBrowserHandoffKeepsEachSpaceOpenState(t *testing.T) {
	var hub, next, old browserHub
	hub.ensureInit()
	hub.state.WorkspaceURLs = map[string]string{"s1": "http://localhost:3000", "s2": "http://localhost:4000"}
	hub.setOpen("s2", true)
	hub.setOpen("s1", false)
	snap := hub.handoffSnapshot()
	hub.setOpen("s1", true) // the snapshot is a copy
	next.restoreHandoff(snap, nil)
	if next.openFor("s1") || !next.openFor("s2") {
		t.Fatalf("after handoff: s1=%v s2=%v, want false, true", next.openFor("s1"), next.openFor("s2"))
	}
	// A server before 0.4.381 sends one value, false after s1 was closed.
	old.restoreHandoff(&api.BrowserState{WorkspaceURLs: snap.WorkspaceURLs}, map[int]bool{2: true})
	if old.openFor("s1") || !old.openFor("s2") {
		t.Fatalf("from an old server: s1=%v s2=%v, want false, true", old.openFor("s1"), old.openFor("s2"))
	}
	old.deleteWorkspaceURL("s1")
	if _, known := old.state.WorkspaceOpen["s1"]; known {
		t.Fatal("a closed space kept its open state")
	}
}
