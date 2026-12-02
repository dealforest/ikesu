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
	}
}

func cloneBrowserState(st api.BrowserState, wsID string) api.BrowserState {
	out := st
	out.WorkspaceID = wsID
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

func (h *browserHub) deleteWorkspaceURL(wsID string) {
	if !h.init || wsID == "" || h.state.WorkspaceURLs == nil {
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
	return &cp
}

func (h *browserHub) restoreHandoff(st *api.BrowserState) {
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
}

func (s *Server) resolveBrowserWorkspaceIDOnLoop(requested string) (string, *api.Error) {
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
	if st.Active >= 0 && st.Active < len(st.Workspaces) {
		return fmtWorkspaceID(st.Workspaces[st.Active].ID), nil
	}
	return "", nil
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

	wsID, wsErr := s.resolveBrowserWorkspaceIDOnLoop(p.WorkspaceID)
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
		s.browser.state.Open = true
		s.browser.state.Side = nextSide
		if normalized != "" {
			s.browser.state.URL = normalized
			if wsID != "" {
				s.browser.state.WorkspaceURLs[wsID] = normalized
			}
		}

	case api.MethodBrowserClose:
		action = "close"
		s.browser.state.Open = false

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
		s.browser.state.Open = true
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
