package server

import (
	"context"
	"time"

	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/api"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/sidebarplugin"
)

func (s *Server) sidebarListOffLoop(ctx context.Context, req *api.Request) api.Response {
	var p api.EmptyParams
	if err := req.DecodeParams(&p); err != nil {
		return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
	}
	var (
		enabled bool
		read    func(context.Context) ([]sidebarplugin.Item, error)
		ok      bool
	)
	s.app.DoContext(ctx, func() {
		enabled, read = s.app.SidebarPluginReader()
		ok = true
	})
	if !ok {
		return api.Failure(req.ID, "server_stopping", "server is stopping")
	}
	var items []sidebarplugin.Item
	if enabled && read != nil {
		scanCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
		var err error
		items, err = read(scanCtx)
		cancel()
		if err != nil {
			return api.Failure(req.ID, "sidebar_plugins_loading", "sidebar plugins initial scan did not finish: "+err.Error())
		}
	}
	plugins := make([]api.SidebarPluginItem, 0, len(items))
	for _, it := range items {
		lines := make([]string, 0, len(it.Lines))
		for _, line := range it.Lines {
			lines = append(lines, ansi.Strip(line))
		}
		var updatedAt *string
		if !it.UpdatedAt.IsZero() {
			ts := it.UpdatedAt.UTC().Format(time.RFC3339)
			updatedAt = &ts
		}
		pos := string(it.Position)
		if pos == "" {
			pos = "left"
		}
		plugins = append(plugins, api.SidebarPluginItem{
			File:            it.File,
			Title:           it.Name,
			Position:        pos,
			IntervalSeconds: int64(it.Interval / time.Second),
			Ran:             it.Ran,
			UpdatedAt:       updatedAt,
			Error:           ansi.Strip(it.Err),
			Lines:           lines,
		})
	}
	return api.Success(req.ID, api.SidebarListResult{
		Type:    "sidebar_list",
		Enabled: enabled,
		Plugins: plugins,
	})
}

func (s *Server) sidebarRequest(req *api.Request) api.Response {
	switch req.Method {
	case "workspace.set_section":
		var p struct {
			WorkspaceID string        `json:"workspace_id"`
			Section     model.Section `json:"section"`
		}
		if err := req.DecodeParams(&p); err != nil {
			return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
		}
		if !p.Section.Valid() {
			return api.Failure(req.ID, api.ErrInvalidRequest, "invalid workspace section")
		}
		i := s.findWorkspace(p.WorkspaceID)
		if i < 0 {
			return s.wsNotFound(req.ID, p.WorkspaceID)
		}
		_ = s.app.ExecCmd(model.CmdSetSection{Index: i, Section: p.Section})
		return api.Success(req.ID, api.OkResult{Type: "ok"})
	case "workspace.duplicate":
		var p struct {
			WorkspaceID string `json:"workspace_id"`
			Focus       bool   `json:"focus"`
		}
		if err := req.DecodeParams(&p); err != nil {
			return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
		}
		i := s.findWorkspace(p.WorkspaceID)
		if i < 0 {
			return s.wsNotFound(req.ID, p.WorkspaceID)
		}
		idx, err := s.app.DuplicateWorkspace(i, p.Focus)
		if err != nil {
			return api.Failure(req.ID, api.ErrInvalidRequest, err.Error())
		}
		ws := s.app.State().Workspaces[idx]
		info, _ := s.paneInfo(ws.Tabs[ws.ActiveTab].Layout.Focused())
		return api.Success(req.ID, api.WorkspaceCreatedResult{Type: "workspace_created", Workspace: s.wsInfo(idx), Tab: s.tabInfo(idx, ws.ActiveTab), RootPane: info})
	}
	return api.Failure(req.ID, api.ErrInvalidRequest, "unsupported sidebar operation")
}
