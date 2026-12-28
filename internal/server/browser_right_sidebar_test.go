package server

import (
	"testing"

	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/teststate"
)

// Each browser command records whether the browser is open for the space it
// names, which the screens beside Ikesu.app's browser read to hide the right
// sidebar. Other spaces keep their own state.
func TestBrowserCommandsRecordOpenSpacesForScreens(t *testing.T) {
	teststate.Lock(t)
	s := newTestServer(t, "browser-right-sidebar")
	run := func(method string, p api.BrowserCommandParams) {
		t.Helper()
		if resp := s.browserRequestOnLoop(&api.Request{ID: "r", Method: method, Params: api.MarshalParams(p)}); resp.Err != nil {
			t.Fatalf("%s: %+v", method, resp.Err)
		}
	}
	id := s.app.State().Workspaces[0].ID
	run(api.MethodBrowserStatus, api.BrowserCommandParams{WorkspaceID: "s1"})
	if len(s.app.State().BrowserOpen) != 0 {
		t.Fatalf("status opened the browser: %v", s.app.State().BrowserOpen)
	}
	run(api.MethodBrowserOpen, api.BrowserCommandParams{URL: "localhost:3000", WorkspaceID: "s1"})
	if !s.app.State().BrowserOpen[id] {
		t.Fatalf("open was not recorded: %v", s.app.State().BrowserOpen)
	}
	run(api.MethodBrowserClose, api.BrowserCommandParams{WorkspaceID: "s1"})
	if s.app.State().BrowserOpen[id] {
		t.Fatalf("close was not recorded: %v", s.app.State().BrowserOpen)
	}
	for _, open := range []bool{true, false} {
		run(api.MethodBrowserSync, api.BrowserCommandParams{WorkspaceID: "s1", Open: &open})
		if s.app.State().BrowserOpen[id] != open || s.browser.state.WorkspaceOpen["s1"] != open {
			t.Fatalf("sync %v: sidebar %v, status %v", open, s.app.State().BrowserOpen, s.browser.state.WorkspaceOpen)
		}
	}
	run(api.MethodBrowserURL, api.BrowserCommandParams{URL: "localhost:3000", WorkspaceID: "s1"})
	if !s.app.State().BrowserOpen[id] {
		t.Fatalf("url did not open the browser: %v", s.app.State().BrowserOpen)
	}
}
