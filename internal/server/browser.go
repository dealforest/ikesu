package server

import (
	"maps"
	"strings"
	"time"

	"github.com/kazuph/ikesu/internal/api"
)

// browserHub is owned exclusively by the server's app loop (plus pre-start handoff).
type browserHub struct {
	init  bool
	state api.BrowserState
}

func (h *browserHub) ensureInit() {
	if h.init {
		return
	}
	h.init = true
	h.state = api.BrowserState{
		Open:          true,
		Side:          "right",
		WorkspaceURLs: map[string]string{},
		WorkspaceOpen: map[string]bool{},
	}
}

// openFor reports whether the browser is open for one space.
func (h *browserHub) openFor(wsID string) bool {
	if wsID == "" {
		return h.state.Open
	}
	open, known := h.state.WorkspaceOpen[wsID]
	return open || !known
}

func (h *browserHub) setOpen(wsID string, open bool) {
	h.state.Open = open
	if wsID != "" {
		h.state.WorkspaceOpen[wsID] = open
	}
}

func cloneBrowserState(st api.BrowserState, wsID string) api.BrowserState {
	out := st
	out.WorkspaceID = wsID
	out.WorkspaceOpen = maps.Clone(st.WorkspaceOpen)
	if open, known := st.WorkspaceOpen[wsID]; wsID != "" {
		out.Open = open || !known
	}
	if st.WorkspaceURLs != nil {
		out.WorkspaceURLs = maps.Clone(st.WorkspaceURLs)
		if wsID != "" {
			if wsURL, ok := st.WorkspaceURLs[wsID]; ok && wsURL != "" {
				out.URL = wsURL
			}
		}
	}
	return out
}

// setBrowserWorkspaceOpen tells the screens beside the desktop browser which
// spaces it is open for, so their right sidebar can give way to the panes.
func (s *Server) setBrowserWorkspaceOpen(wsID string, open bool) {
	id, ok := parseWorkspaceID(wsID)
	if !ok {
		return
	}
	next := maps.Clone(s.app.State().BrowserOpen)
	if next == nil {
		next = map[int]bool{}
	}
	if open {
		next[id] = true
	} else {
		delete(next, id)
	}
	s.app.SetBrowserOpen(next)
}

func (h *browserHub) deleteWorkspaceURL(wsID string) {
	if !h.init || wsID == "" {
		return
	}
	delete(h.state.WorkspaceOpen, wsID)
	if h.state.WorkspaceURLs == nil {
		return
	}
	removedURL := h.state.WorkspaceURLs[wsID]
	delete(h.state.WorkspaceURLs, wsID)
	if h.state.WorkspaceID == wsID {
		h.state.WorkspaceID = ""
		if removedURL != "" && h.state.URL == removedURL {
			h.state.URL = ""
		}
	} else if removedURL != "" && h.state.URL == removedURL {
		h.state.URL = ""
	}
}

func (h *browserHub) handoffSnapshot() *api.BrowserState {
	if !h.init {
		return nil
	}
	cp := h.state
	if h.state.WorkspaceURLs != nil {
		cp.WorkspaceURLs = maps.Clone(h.state.WorkspaceURLs)
	}
	cp.WorkspaceOpen = maps.Clone(h.state.WorkspaceOpen)
	return &cp
}

// restoreHandoff takes over the previous server's state. One from before
// 0.4.381 kept a single open value for all spaces; for a space that was given
// a page, openSpaces (recorded for the terminal screens) is the best guess.
func (h *browserHub) restoreHandoff(st *api.BrowserState, openSpaces map[int]bool) {
	if st == nil {
		return
	}
	h.init = true
	h.state = *st
	if st.WorkspaceURLs != nil {
		h.state.WorkspaceURLs = maps.Clone(st.WorkspaceURLs)
	} else {
		h.state.WorkspaceURLs = map[string]string{}
	}
	h.state.WorkspaceOpen = maps.Clone(st.WorkspaceOpen)
	if h.state.WorkspaceOpen == nil {
		h.state.WorkspaceOpen = map[string]bool{}
		for wsID := range h.state.WorkspaceURLs {
			if id, ok := parseWorkspaceID(wsID); ok {
				h.state.WorkspaceOpen[wsID] = openSpaces[id]
			}
		}
		for id, open := range openSpaces {
			h.state.WorkspaceOpen[fmtWorkspaceID(id)] = open
		}
	}
}

func (s *Server) resolveBrowserWorkspaceIDOnLoop(req *api.Request, requested string, allowGlobal bool) (string, *api.Error) {
	reqWS := strings.TrimSpace(requested)
	st := s.app.State()
	if st == nil {
		return "", nil
	}
	if reqWS != "" {
		idx := s.findWorkspace(reqWS)
		if idx < 0 {
			return "", &api.Error{Code: api.ErrWorkspaceNotFound, Message: "workspace not found: " + reqWS}
		}
		return fmtWorkspaceID(st.Workspaces[idx].ID), nil
	}
	if allowGlobal {
		if _, wsIdx, _, scopeErr := s.callerScope(req); scopeErr == nil && wsIdx >= 0 && wsIdx < len(st.Workspaces) {
			return fmtWorkspaceID(st.Workspaces[wsIdx].ID), nil
		}
		return s.browser.state.WorkspaceID, nil
	}
	_, wsIdx, _, scopeErr := s.callerScope(req)
	if scopeErr != nil {
		return "", scopeErr
	}
	if wsIdx >= 0 && wsIdx < len(st.Workspaces) {
		return fmtWorkspaceID(st.Workspaces[wsIdx].ID), nil
	}
	return "", &api.Error{Code: api.ErrTargetRequired, Message: targetRequiredMessage}
}

func applyBrowserSide(current, side string) (string, *api.Error) {
	s := strings.ToLower(strings.TrimSpace(side))
	switch s {
	case "left", "right":
		return s, nil
	case "swap":
		if current == "left" {
			return "right", nil
		}
		return "left", nil
	default:
		return "", &api.Error{Code: api.ErrInvalidRequest, Message: "invalid browser side (expected left, right, or swap): " + side}
	}
}

func (s *Server) browserRequestOnLoop(req *api.Request) api.Response {
	var p api.BrowserCommandParams
	if len(req.Params) > 0 {
		if err := req.DecodeParams(&p); err != nil {
			return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
		}
	}

	// Read-only browser.status outside a pane falls back to the last known
	// snapshot (never st.Active) so existing/older `browser watch` clients keep
	// receiving updates across server upgrades. Inside a pane, callerScope wins.
	allowGlobal := req.Method == api.MethodBrowserStatus
	wsID, wsErr := s.resolveBrowserWorkspaceIDOnLoop(req, p.WorkspaceID, allowGlobal)
	if wsErr != nil {
		return api.Failure(req.ID, wsErr.Code, wsErr.Message)
	}

	s.browser.ensureInit()

	var action string
	switch req.Method {
	case api.MethodBrowserStatus:
		snap := cloneBrowserState(s.browser.state, wsID)
		return api.Success(req.ID, api.BrowserStatusResult{
			Type:    "browser_status",
			Browser: snap,
		})

	case api.MethodBrowserOpen:
		nextSide := s.browser.state.Side
		if strings.TrimSpace(p.Side) != "" {
			var err *api.Error
			nextSide, err = applyBrowserSide(s.browser.state.Side, p.Side)
			if err != nil {
				return api.Failure(req.ID, err.Code, err.Message)
			}
		}
		normalized, normErr := api.NormalizeBrowserURL(p.URL)
		if normErr != nil {
			return api.Failure(req.ID, api.ErrInvalidRequest, normErr.Error())
		}
		action = "open"
		s.browser.setOpen(wsID, true)
		s.browser.state.Side = nextSide
		if normalized != "" {
			s.browser.state.URL = normalized
			if wsID != "" {
				s.browser.state.WorkspaceURLs[wsID] = normalized
			}
		}

	case api.MethodBrowserClose:
		action = "close"
		s.browser.setOpen(wsID, false)

	// A layout report updates the right sidebar and status. Watchers use
	// it to track the server state, never as a command to their own window.
	case api.MethodBrowserSync:
		if p.Open == nil || p.URL != "" || p.Side != "" || strings.TrimSpace(p.WorkspaceID) == "" {
			return api.Failure(req.ID, api.ErrInvalidRequest, "browser.sync requires workspace_id and open only")
		}
		action = "sync"
		s.browser.setOpen(wsID, *p.Open)

	case api.MethodBrowserSide:
		if strings.TrimSpace(p.Side) == "" {
			return api.Failure(req.ID, api.ErrInvalidRequest, "side is required (left, right, or swap)")
		}
		nextSide, err := applyBrowserSide(s.browser.state.Side, p.Side)
		if err != nil {
			return api.Failure(req.ID, err.Code, err.Message)
		}
		action = "side"
		s.browser.state.Side = nextSide

	case api.MethodBrowserURL:
		normalized, normErr := api.NormalizeBrowserURL(p.URL)
		if normErr != nil {
			return api.Failure(req.ID, api.ErrInvalidRequest, normErr.Error())
		}
		if normalized == "" {
			return api.Failure(req.ID, api.ErrInvalidRequest, "url is required")
		}
		action = "url"
		s.browser.setOpen(wsID, true)
		s.browser.state.URL = normalized
		if wsID != "" {
			s.browser.state.WorkspaceURLs[wsID] = normalized
		}

	case api.MethodBrowserReload:
		action = "reload"
		s.browser.state.ReloadSeq++

	default:
		return api.Failure(req.ID, api.ErrUnknownMethod, "unknown method "+req.Method)
	}

	if wsID != "" {
		s.browser.state.WorkspaceID = wsID
		// Ikesu.app applies each command's open state to the space it names.
		// side and reload repeat that space's own state.
		s.browser.setOpen(wsID, s.browser.openFor(wsID))
		s.setBrowserWorkspaceOpen(wsID, s.browser.state.Open)
	}
	s.browser.state.Revision++
	s.browser.state.UpdatedAt = time.Now().UTC().Format(time.RFC3339Nano)
	snap := cloneBrowserState(s.browser.state, wsID)

	s.emitEvent("browser_updated", api.BrowserEvent{
		Type:    "browser_updated",
		Action:  action,
		Browser: snap,
	})

	return api.Success(req.ID, api.BrowserStatusResult{
		Type:    "browser_status",
		Browser: snap,
	})
}
