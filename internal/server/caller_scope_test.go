package server

import (
	"bufio"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/plugin"
	"github.com/kazuph/ikesu/internal/teststate"
)

func apiReqWithCaller(t *testing.T, dir, callerPaneID, method string, params any) api.Response {
	t.Helper()
	conn, err := net.DialTimeout("unix", api.APISocketPath(dir), 2*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
	if err := api.WriteRequest(conn, api.Request{
		ID:           "t",
		Method:       method,
		Params:       api.MarshalParams(params),
		CallerPaneID: callerPaneID,
	}); err != nil {
		t.Fatal(err)
	}
	resp, err := api.ReadResponse(bufio.NewReader(conn))
	if err != nil {
		t.Fatal(err)
	}
	return *resp
}

func apiOKWithCaller(t *testing.T, dir, callerPaneID, method string, params any, dst any) {
	t.Helper()
	resp := apiReqWithCaller(t, dir, callerPaneID, method, params)
	if resp.Err != nil {
		t.Fatalf("%s (caller=%q): %s: %s", method, callerPaneID, resp.Err.Code, resp.Err.Message)
	}
	if dst != nil {
		if err := json.Unmarshal(resp.Result, dst); err != nil {
			t.Fatalf("%s unmarshal: %v", method, err)
		}
	}
}

func TestCallerScopeOutsidePaneReturnsTargetRequired(t *testing.T) {
	teststate.Lock(t)
	dir, done := startTestServer(t)
	defer stopServer(t, dir, done)

	cases := []struct {
		method string
		params any
	}{
		{api.MethodBrowserOpen, api.BrowserCommandParams{URL: "https://example.com"}},
		{api.MethodBrowserClose, api.BrowserCommandParams{}},
		{api.MethodBrowserSide, api.BrowserCommandParams{Side: "left"}},
		{api.MethodBrowserURL, api.BrowserCommandParams{URL: "https://example.com"}},
		{api.MethodBrowserReload, api.BrowserCommandParams{}},
		{api.MethodPaneSplit, api.PaneSplitParams{Direction: "right"}},
		{api.MethodPaneLayout, api.PaneLayoutParams{}},
		{api.MethodLayoutExport, api.LayoutExportParams{}},
		{api.MethodLayoutApply, api.LayoutApplyParams{Root: &api.LayoutNode{Type: "pane"}}},
		{api.MethodTabCreate, api.TabCreateParams{}},
		{api.MethodAgentStart, api.AgentStartParams{Argv: []string{"/bin/sh", "-c", "sleep 1"}}},
	}
	for _, tc := range cases {
		resp := apiReq(t, dir, tc.method, tc.params)
		if resp.Err == nil || resp.Err.Code != api.ErrTargetRequired {
			t.Fatalf("%s without target from outside pane: got %+v, want %s", tc.method, resp.Err, api.ErrTargetRequired)
		}
	}

	// Explicit workspace still succeeds from outside a pane.
	var bs api.BrowserStatusResult
	apiOK(t, dir, api.MethodBrowserOpen, api.BrowserCommandParams{URL: "https://explicit.example", WorkspaceID: "s1"}, &bs)
	if bs.Browser.WorkspaceID != "s1" || bs.Browser.URL != "https://explicit.example" {
		t.Fatalf("unexpected explicit browser open result: %+v", bs.Browser)
	}

	// Read-only browser.status succeeds outside a pane (for both new and legacy
	// `browser watch` clients) without falling back to st.Active.
	var snap api.BrowserStatusResult
	apiOK(t, dir, api.MethodBrowserStatus, api.BrowserCommandParams{}, &snap)
	if snap.Browser.WorkspaceURLs["s1"] != "https://explicit.example" {
		t.Fatalf("unexpected browser status snapshot: %+v", snap.Browser)
	}
}

func TestCallerScopeCallerPaneIDTargetsCallerSpaceNotActive(t *testing.T) {
	teststate.Lock(t)
	dir, done := startTestServer(t)
	defer stopServer(t, dir, done)

	// Create s2 and focus it so s2 is the active space while p1 lives in s1.
	var ws2 api.WorkspaceCreatedResult
	apiOK(t, dir, api.MethodWorkspaceCreate, api.WorkspaceCreateParams{Focus: true}, &ws2)
	if ws2.Workspace.WorkspaceID != "s2" {
		t.Fatalf("expected s2, got %s", ws2.Workspace.WorkspaceID)
	}

	// browser.open with caller_pane_id=p1 targets s1 even though s2 is active.
	var bs api.BrowserStatusResult
	apiOKWithCaller(t, dir, "p1", api.MethodBrowserOpen, api.BrowserCommandParams{URL: "https://from-p1.example"}, &bs)
	if bs.Browser.WorkspaceID != "s1" || bs.Browser.WorkspaceURLs["s1"] != "https://from-p1.example" {
		t.Fatalf("expected browser bound to s1, got %+v", bs.Browser)
	}
	if bs.Browser.WorkspaceURLs["s2"] != "" {
		t.Fatalf("s2 browser URL should remain empty, got %q", bs.Browser.WorkspaceURLs["s2"])
	}

	// pane.split with caller_pane_id=p1 splits in s1, not active s2.
	var split api.PaneInfoResult
	apiOKWithCaller(t, dir, "p1", api.MethodPaneSplit, api.PaneSplitParams{Direction: "right"}, &split)
	if split.Pane.WorkspaceID != "s1" {
		t.Fatalf("expected split in s1, got %s", split.Pane.WorkspaceID)
	}

	// layout.export with caller_pane_id=p1 exports s1, not active s2.
	var exported api.LayoutExportResult
	apiOKWithCaller(t, dir, "p1", api.MethodLayoutExport, api.LayoutExportParams{}, &exported)
	if exported.Layout.WorkspaceID != "s1" {
		t.Fatalf("expected layout.export for s1, got %s", exported.Layout.WorkspaceID)
	}

	// tab.create with caller_pane_id=p1 creates a tab in s1, not active s2.
	var created api.TabCreatedResult
	apiOKWithCaller(t, dir, "p1", api.MethodTabCreate, api.TabCreateParams{}, &created)
	if created.Tab.WorkspaceID != "s1" {
		t.Fatalf("expected tab.create in s1, got %s", created.Tab.WorkspaceID)
	}

	// Active workspace must still be s2.
	var list api.WorkspaceListResult
	apiOK(t, dir, api.MethodWorkspaceList, api.EmptyParams{}, &list)
	for _, ws := range list.Workspaces {
		if ws.WorkspaceID == "s2" && !ws.Focused {
			t.Fatalf("expected s2 to remain focused: %+v", list.Workspaces)
		}
	}
}

func TestCallerScopePluginPaneAndActionUseCallerSpace(t *testing.T) {
	teststate.Lock(t)
	dir, _ := startPluginServer(t)

	// Create and focus s2 so s2 is active while p1 is in s1.
	apiOK(t, dir, api.MethodWorkspaceCreate, api.WorkspaceCreateParams{Focus: true}, nil)

	root := t.TempDir()
	manifest := `id="caller.scope.test"
name="Caller Scope Test"
version="0.1.0"
api_version=1
min_ikesu_version="0.1.0"
[[actions]]
id="ctx"
title="Context"
command=["/bin/sh","-c","printf '%s' \"$IKESU_PLUGIN_CONTEXT_JSON\""]
[[panes]]
id="board"
title="Board"
placement="split"
command=["/bin/sh","-c","sleep 5"]
`
	if err := os.WriteFile(filepath.Join(root, "ikesu-plugin.toml"), []byte(manifest), 0600); err != nil {
		t.Fatal(err)
	}
	apiOK(t, dir, "plugin.link", map[string]any{"path": root}, nil)

	// plugin.pane.open without target outside a pane returns target_required.
	rejected := apiReq(t, dir, "plugin.pane.open", map[string]any{"plugin_id": "caller.scope.test", "entrypoint": "board", "placement": "split", "focus": false})
	if rejected.Err == nil || rejected.Err.Code != api.ErrTargetRequired {
		t.Fatalf("expected target_required, got %+v", rejected.Err)
	}

	// plugin.pane.open with caller_pane_id=p1 opens in s1, not active s2.
	var opened struct {
		PluginPane struct {
			Pane api.PaneInfo `json:"pane"`
		} `json:"plugin_pane"`
	}
	apiOKWithCaller(t, dir, "p1", "plugin.pane.open", map[string]any{"plugin_id": "caller.scope.test", "entrypoint": "board", "placement": "split", "focus": false}, &opened)
	if opened.PluginPane.Pane.WorkspaceID != "s1" {
		t.Fatalf("expected plugin pane in s1, got %s", opened.PluginPane.Pane.WorkspaceID)
	}

	// plugin.action.invoke with caller_pane_id=p1 receives s1 context, not active s2.
	var invoked struct {
		Context plugin.Context `json:"context"`
	}
	apiOKWithCaller(t, dir, "p1", "plugin.action.invoke", map[string]any{"action_id": "caller.scope.test.ctx"}, &invoked)
	if invoked.Context["workspace_id"] != "s1" || invoked.Context["focused_pane_id"] != "p1" {
		t.Fatalf("expected s1/p1 context, got %+v", invoked.Context)
	}
}

func TestCallerScopeProcessAncestryBeatsCallerPaneID(t *testing.T) {
	teststate.Lock(t)
	s := newTestServer(t, "caller-scope-ancestry")
	if err := s.app.StartInitialPane(); err != nil {
		t.Fatal(err)
	}
	defer s.sup.KillAll()

	// Create s2 and focus it.
	resp := s.wsCreate("w2", api.WorkspaceCreateParams{Focus: true})
	if resp.Err != nil {
		t.Fatal(resp.Err)
	}
	st := s.app.State()
	p1 := st.Workspaces[0].Tabs[0].Layout.Focused()
	p2 := st.Workspaces[1].Tabs[0].Layout.Focused()
	shellPID := s.sup.Get(p1).ShellPID()
	if shellPID <= 0 {
		t.Fatalf("p1 shell PID not available: %d", shellPID)
	}

	// PeerPID belongs to p1 while CallerPaneID claims p2: ancestry must win.
	req := &api.Request{
		ID:           "req1",
		PeerPID:      shellPID,
		CallerPaneID: fmtPaneID(p2),
	}
	gotPane, gotWS, _, scopeErr := s.callerScope(req)
	if scopeErr != nil {
		t.Fatalf("unexpected callerScope error: %v", scopeErr)
	}
	if gotPane != p1 || gotWS != 0 {
		t.Fatalf("expected p1 in ws 0 from PeerPID ancestry, got pane=%d ws=%d", gotPane, gotWS)
	}

	// Browser open with PeerPID=p1 shell and CallerPaneID=p2 binds to s1.
	req.Method = api.MethodBrowserOpen
	req.Params = api.MarshalParams(api.BrowserCommandParams{URL: "https://ancestry.example"})
	bResp := s.browserRequestOnLoop(req)
	if bResp.Err != nil {
		t.Fatalf("browser open failed: %+v", bResp.Err)
	}
	if !strings.Contains(string(bResp.Result), `"workspace_id":"s1"`) {
		t.Fatalf("expected workspace_id s1 in result, got %s", string(bResp.Result))
	}
}

func TestCallerScopeSameSpaceTwoTabsTargetsCallerTab(t *testing.T) {
	teststate.Lock(t)
	dir, done := startTestServer(t)
	defer stopServer(t, dir, done)

	// Create tab 2 in s1 and focus it while p1 remains in tab 1 (s1:t1).
	ws1 := "s1"
	var tab2 api.TabCreatedResult
	apiOK(t, dir, api.MethodTabCreate, api.TabCreateParams{WorkspaceID: &ws1, Focus: true}, &tab2)
	if tab2.Tab.TabID == "s1:t1" {
		t.Fatalf("expected second tab in s1, got %s", tab2.Tab.TabID)
	}

	// pane.split from p1 must split in s1:t1, not the active tab 2.
	var split api.PaneInfoResult
	apiOKWithCaller(t, dir, "p1", api.MethodPaneSplit, api.PaneSplitParams{Direction: "right"}, &split)
	if split.Pane.TabID != "s1:t1" {
		t.Fatalf("expected split in caller tab s1:t1, got %s", split.Pane.TabID)
	}

	// layout.export from p1 must export s1:t1, not active tab 2.
	var exported api.LayoutExportResult
	apiOKWithCaller(t, dir, "p1", api.MethodLayoutExport, api.LayoutExportParams{}, &exported)
	if exported.Layout.TabID != "s1:t1" {
		t.Fatalf("expected layout.export for caller tab s1:t1, got %s", exported.Layout.TabID)
	}

	// layout.set_split_ratio from p1 must mutate s1:t1, not active tab 2.
	var ratioRes api.LayoutSplitRatioSetResult
	apiOKWithCaller(t, dir, "p1", api.MethodLayoutSetSplitRatio, api.LayoutSetSplitRatioParams{Path: []bool{}, Ratio: 0.65}, &ratioRes)
	if ratioRes.Layout.TabID != "s1:t1" || ratioRes.Layout.Root.Ratio != 0.65 {
		t.Fatalf("expected split ratio updated on s1:t1, got %+v", ratioRes.Layout)
	}

	// agent.start --split from p1 must split in s1:t1, not active tab 2.
	right := "right"
	var started api.AgentStartedResult
	apiOKWithCaller(t, dir, "p1", api.MethodAgentStart, api.AgentStartParams{
		Name:  "tab1-agent",
		Split: &right,
		Argv:  []string{"/bin/sh", "-c", "sleep 5"},
	}, &started)
	if started.Agent.TabID != "s1:t1" {
		t.Fatalf("expected agent.start --split in caller tab s1:t1, got %s", started.Agent.TabID)
	}
}
