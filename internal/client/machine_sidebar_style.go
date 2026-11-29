package client

import (
	"fmt"
	"strings"

	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/tui"
)

func (m *machineClient) initMachineForms() {
	m.forms = tui.NewMachineForms(m.ctx, m.catalogPath(), func(fn func()) {
		m.post(m.ctx, endpointEvent{formUpdate: fn})
	})
	m.forms.SetMachineRequester(m.machineFormRequest)
	m.forms.SetConfigEditor(func(edit config.Edit, done func(config.Config, error)) {
		m.enqueueConfigEdit(pendingConfigEdit{edit: edit, done: done})
	})
}

func (m *machineClient) machineFormRequest(action string) error {
	switch action {
	case "idle_panes":
		m.openIdlePanes()
	case endpoint.PruneWorkspaces:
		m.openPruneWorkspaces()
	case tui.SidebarStyleAction:
		if e := m.endpoints[m.active]; e != nil && e.snapshot != nil {
			m.sidebarStylePrompted = true
			m.forms.OpenSidebarStyle(m.savedMachineSidebarStyle(), e.snapshot.State)
		}
	default:
		if style, ok := strings.CutPrefix(action, tui.SidebarStylePreview); ok {
			if style == "" || style == config.MachineSidebarRules || style == config.MachineSidebarBands {
				m.sidebarStylePreview = style
				return nil
			}
		}
		return fmt.Errorf("unsupported action: %s", action)
	}
	return nil
}

func (m *machineClient) savedMachineSidebarStyle() string {
	if m.settings != nil && m.settings.config != nil {
		return m.settings.config.UI.MachineSidebarStyle
	}
	return ""
}

func (m *machineClient) applyMachineSidebarStyle(in *render.Input) {
	saved := m.savedMachineSidebarStyle()
	in.SidebarConfig.UI.MachineSidebarStyle = saved
	if m.sidebarStylePreview != "" {
		in.SidebarConfig.UI.MachineSidebarStyle = m.sidebarStylePreview
	}
	if m.forms == nil || m.sidebarStylePrompted || saved != "" || in.State.Mobile() || len(m.order) <= 1 {
		return
	}
	// StartOnboarding owns the first dialog when present.
	if in.Dialog != nil || in.Menu != nil || in.Help != nil || in.Settings != nil {
		return
	}
	m.sidebarStylePrompted = true
	m.forms.OpenSidebarStyle(saved, in.State)
}
