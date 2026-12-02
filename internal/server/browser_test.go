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
	apiOK(t, dir, api.MethodBrowserStatus, api.BrowserCommandParams{}, &status)
	if !status.Browser.Open || status.Browser.Side != "right" || status.Browser.Revision != 0 {
		t.Fatalf("unexpected default status: %+v", status)
	}

	conn, rd := subscribe(t, dir, []string{"browser.updated"})
	defer conn.Close()

	apiOK(t, dir, api.MethodBrowserOpen, api.BrowserCommandParams{
		URL:  "localhost:5173/preview",
		Side: "left",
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
	apiOK(t, dir, api.MethodBrowserURL, api.BrowserCommandParams{URL: "localhost.example.org/docs"}, &status)
	if status.Browser.URL != "https://localhost.example.org/docs" {
		t.Fatalf("localhost.example.org normalized to %q, want https://localhost.example.org/docs", status.Browser.URL)
	}

	prevRev := status.Browser.Revision
	if resp := apiReq(t, dir, api.MethodBrowserURL, api.BrowserCommandParams{URL: "https://"}); resp.Err == nil {
		t.Fatalf("expected error for invalid https://")
	}
	apiOK(t, dir, api.MethodBrowserStatus, api.BrowserCommandParams{}, &status)
	if status.Browser.Revision != prevRev {
		t.Fatalf("invalid url changed revision from %d to %d", prevRev, status.Browser.Revision)
	}

	apiOK(t, dir, api.MethodBrowserSide, api.BrowserCommandParams{Side: "swap"}, &status)
	if status.Browser.Side != "right" || !status.Browser.Open {
		t.Fatalf("swap failed: %+v", status)
	}

	apiOK(t, dir, api.MethodBrowserClose, api.BrowserCommandParams{}, &status)
	if status.Browser.Open {
		t.Fatalf("close failed: %+v", status)
	}
	if resp := apiReq(t, dir, api.MethodBrowserOpen, api.BrowserCommandParams{Side: "invalid"}); resp.Err == nil {
		t.Fatalf("expected error for invalid side on open")
	}
	apiOK(t, dir, api.MethodBrowserStatus, api.BrowserCommandParams{}, &status)
	if status.Browser.Open {
		t.Fatalf("invalid open side mutated Open to true: %+v", status)
	}
	if resp := apiReq(t, dir, api.MethodBrowserOpen, api.BrowserCommandParams{URL: "https://"}); resp.Err == nil {
		t.Fatalf("expected error for invalid url on open")
	}
	apiOK(t, dir, api.MethodBrowserStatus, api.BrowserCommandParams{}, &status)
	if status.Browser.Open {
		t.Fatalf("invalid open url mutated Open to true: %+v", status)
	}

	prevRev = status.Browser.Revision
	if resp := apiReq(t, dir, api.MethodBrowserURL, api.BrowserCommandParams{URL: "https://:443"}); resp.Err == nil {
		t.Fatalf("expected error for hostless https://:443")
	}
	var afterPortOnly api.BrowserStatusResult
	apiOK(t, dir, api.MethodBrowserStatus, api.BrowserCommandParams{}, &afterPortOnly)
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
	apiOK(t, dir, api.MethodBrowserStatus, api.BrowserCommandParams{}, &afterClose)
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
				apiReq(t, dir, api.MethodBrowserSide, api.BrowserCommandParams{Side: "swap"})
			} else {
				apiReq(t, dir, api.MethodBrowserReload, api.BrowserCommandParams{})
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
	restored.restoreHandoff(snap)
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
