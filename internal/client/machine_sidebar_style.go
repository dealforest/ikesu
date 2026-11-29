package client

import (
	"fmt"
	"strings"

	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/endpoint"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
	"github.com/kazuph/ikesu/internal/tui"
)

func (m *machineClient) initMachineForms() {
	m.forms = tui.NewMachineForms(m.ctx, m.catalogPath(), func(fn func()) {
		m.post(m.ctx, endpointEvent{formUpdate: fn})
	})
	m.forms.SetNativeMenus(m.nativeSidebarMenus())
	m.forms.SetUpgradeHook(m.startUpgradeJob)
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
		if m.nativeSidebarMenus() {
			return nil
		}
		if e := m.endpoints[m.active]; e != nil && e.snapshot != nil && m.forms != nil {
			m.sidebarStyleStartupChecked = true
			m.openMachineSidebarStyle(e.snapshot.State)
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

func (m *machineClient) openMachineSidebarStyle(state *model.AppState) {
	m.sidebarStylePreview = config.MachineSidebarRules
	if m.savedMachineSidebarStyle() == config.MachineSidebarBands {
		m.sidebarStylePreview = config.MachineSidebarBands
	}
	m.forms.OpenSidebarStyle(func() string { return m.sidebarStylePreview }, state)
}

func (m *machineClient) nativeSidebarMenus() bool {
	return m.settings != nil && m.settings.config != nil && m.settings.config.UI.NativeMenus
}

func (m *machineClient) applyMachineSidebarStyle(in *render.Input) {
	saved := m.savedMachineSidebarStyle()
	in.SidebarConfig.UI.MachineSidebarStyle = saved
	native := m.nativeSidebarMenus()
	if m.forms != nil {
		m.forms.SetNativeMenus(native)
	}
	if native {
		m.sidebarStyleStartupChecked = true
		m.sidebarStylePreview = ""
		return
	}
	// StartOnboarding owns the first dialog when present.
	ready := in.Dialog == nil && in.Menu == nil && in.Help == nil && in.Settings == nil
	if m.forms != nil && !m.sidebarStyleStartupChecked && (saved != "" || ready) {
		m.sidebarStyleStartupChecked = true
		if saved == "" && !in.State.Mobile() && len(m.order) > 1 {
			m.openMachineSidebarStyle(in.State)
		}
	}
	if m.sidebarStylePreview != "" {
		in.SidebarConfig.UI.MachineSidebarStyle = m.sidebarStylePreview
	}
}
