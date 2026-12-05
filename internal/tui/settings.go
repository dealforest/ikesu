package tui

import (
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/render"
)

func (a *App) openSettings() {
	c := a.sidebarConfig
	a.settings = &render.Settings{Theme: c.ThemeName(), Sound: c.SoundEnabled(), Toast: string(c.ToastDelivery())}
	a.settingsSelectCurrent()
	a.dirty = true
}
func (a *App) settingsSelectCurrent() {
	s := a.settings
	s.Selected = 0
	switch s.Section {
	case 0:
		for i, n := range render.ThemeNames {
			if n == s.Theme {
				s.Selected = i
			}
		}
	case 1:
		if !s.Sound {
			s.Selected = 1
		}
	case 2:
		for i, n := range render.ToastNames {
			if n == s.Toast {
				s.Selected = i
			}
		}
	}
}
func (a *App) settingsCount() int {
	switch a.settings.Section {
	case 0:
		return len(render.ThemeNames)
	case 1:
		return 2
	default:
		return len(render.ToastNames)
	}
}
func (a *App) settingsApply() {
	s := a.settings
	var edit config.Edit
	switch s.Section {
	case 0:
		edit = config.Edit{Kind: "theme", Value: render.ThemeNames[s.Selected]}
	case 1:
		edit = config.Edit{Kind: "sound", Enabled: s.Selected == 0}
	case 2:
		edit = config.Edit{Kind: "toast", Value: render.ToastNames[s.Selected]}
	}
	a.editConfiguration(edit, func(c config.Config, err error) {
		if err != nil {
			a.worktreeError(err)
			return
		}
		panePalette := a.panePalette
		if a.configEdit != nil {
			a.setSidebarConfig(c, false)
		} else {
			a.SetSidebarConfig(c, false)
		}
		if a.serverUI {
			// Endpoint pane chrome changes on config reload, not settings apply.
			a.panePalette = panePalette
		}
		if a.configChanged != nil {
			a.configChanged(c)
		}
		s.Theme = c.ThemeName()
		s.Sound = c.SoundEnabled()
		s.Toast = string(c.ToastDelivery())
		if a.settings == s && s.Section == 0 {
			a.settings = nil
		}
		a.dirty = true
	})
}
func (a *App) settingsKey(k uv.Key) {
	s := a.settings
	switch k.Code {
	case uv.KeyEscape:
		a.settings = nil
	case uv.KeyEnter:
		a.settingsApply()
	case ' ':
		if s.Section != 0 {
			a.settingsApply()
		}
	case uv.KeyTab:
		dir := 1
		if k.Mod.Contains(uv.ModShift) {
			dir = -1
		}
		s.Section = (s.Section + dir + 3) % 3
		a.settingsSelectCurrent()
	case uv.KeyLeft, 'h':
		s.Section = (s.Section + 2) % 3
		a.settingsSelectCurrent()
	case uv.KeyRight, 'l':
		s.Section = (s.Section + 1) % 3
		a.settingsSelectCurrent()
	case uv.KeyUp, 'k':
		if s.Section != 1 {
			s.Selected = max(0, s.Selected-1)
		} else {
			s.Selected = (s.Selected + a.settingsCount() - 1) % a.settingsCount()
		}
	case uv.KeyDown, 'j':
		if s.Section != 1 {
			s.Selected = min(a.settingsCount()-1, s.Selected+1)
		} else {
			s.Selected = (s.Selected + 1) % a.settingsCount()
		}
	}
	a.settingsSection = s.Section
	if a.settings != nil && s.Section == 0 {
		s.Theme = render.ThemeNames[s.Selected]
	}
	a.dirty = true
}
func (a *App) settingsMouse(ev input.Event) {
	if ev.Kind != input.KindMouseClick {
		return
	}
	m := ev.Mouse
	r := render.SettingsRect(a.st.Cols, a.st.Rows)
	if m.X < r.X || m.X >= r.X+r.W || m.Y < r.Y || m.Y >= r.Y+r.H {
		a.settings = nil
		return
	}
	if m.Y == render.SettingsTabsY(r) {
		for i, offset := range []int{2, 10, 18} {
			if m.X >= r.X+offset && m.X < r.X+offset+6 {
				a.settings.Section = i
				a.settingsSection = i
				a.settingsSelectCurrent()
				return
			}
		}
	}
	offset := render.SettingsChoiceOffset(r, a.settings)
	for i := offset; i < a.settingsCount(); i++ {
		if !render.SettingsChoiceVisible(r, a.settings.Section, i-offset) {
			continue
		}
		if m.Y == render.SettingsChoiceY(r, a.settings.Section, i-offset) && m.X > r.X && m.X < r.X+r.W-1 {
			a.settings.Selected = i
			if a.settings.Section == 0 {
				a.settings.Theme = render.ThemeNames[i]
			}
			return
		}
	}
	apply, close := render.SettingsButtons(r)
	if m.Y == apply.Y && m.X >= apply.X && m.X < apply.X+apply.W {
		a.settingsApply()
	}
	if m.Y == close.Y && m.X >= close.X && m.X < close.X+close.W {
		a.settings = nil
	}
}
func (a *App) SetConfigChanged(hook func(config.Config)) { a.configChanged = hook }

func (a *App) toggleKoi() {
	a.editConfiguration(config.Edit{Kind: "koi", Enabled: !a.sidebarConfig.KoiEnabled()}, func(c config.Config, err error) {
		if err != nil {
			a.worktreeError(err)
			return
		}
		panePalette := a.panePalette
		if a.configEdit != nil {
			a.setSidebarConfig(c, false)
		} else {
			a.SetSidebarConfig(c, false)
		}
		if a.serverUI {
			a.panePalette = panePalette
		}
		if a.configChanged != nil {
			a.configChanged(c)
		}
		if !c.KoiEnabled() {
			a.koiLocalActive = false
		}
		if a.menu != nil && a.menu.kind == menuMain {
			a.menu.m.Items = a.mainMenuItems()
		}
		a.dirty = true
	})
}

func (a *App) cycleKoiTheme() {
	next := render.NextKoiTheme(a.sidebarConfig.KoiTheme(), "")
	a.editConfiguration(config.Edit{Kind: "koi_theme", Value: next}, func(c config.Config, err error) {
		if err != nil {
			a.worktreeError(err)
			return
		}
		panePalette := a.panePalette
		if a.configEdit != nil {
			a.setSidebarConfig(c, false)
		} else {
			a.SetSidebarConfig(c, false)
		}
		if a.serverUI {
			a.panePalette = panePalette
		}
		if a.configChanged != nil {
			a.configChanged(c)
		}
		if a.menu != nil && a.menu.kind == menuMain {
			a.menu.m.Items = a.mainMenuItems()
		}
		a.dirty = true
	})
}
