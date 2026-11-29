package tui

import (
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/input"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/render"
)

const SidebarStyleMenu = "sidebar style…"
const SidebarStyleAction = "sidebar_style"
const SidebarStylePreview = "sidebar_style:preview:"

var sidebarStyles = [...]string{config.MachineSidebarRules, config.MachineSidebarBands}
var sidebarStyleDescriptions = [...]string{"rules   Horizontal lines around headings", "bands   Colored headings and indented groups"}

type sidebarStylePicker struct {
	selected int
	saving   bool
	err      string
}

func (f *MachineForms) OpenSidebarStyle(style string, state *model.AppState) {
	f.app.st = state
	f.app.menu = nil
	f.CloseDialog()
	f.sidebarStyle = &sidebarStylePicker{}
	if style == config.MachineSidebarBands {
		f.sidebarStyle.selected = 1
	}
}

func (f *MachineForms) SetConfigEditor(editor func(config.Edit, func(config.Config, error))) {
	f.app.configEdit = editor
}

func (p *sidebarStylePicker) dialog() render.Dialog {
	lines := append([]string(nil), sidebarStyleDescriptions[:]...)
	for i := range lines {
		mark := "  "
		if i == p.selected {
			mark = "› "
		}
		lines[i] = mark + lines[i]
	}
	d := render.Dialog{Title: "Sidebar style", Detail: "Preview the machine sidebars", Lines: lines, Confirm: "決定", Cancel: "cancel", DimPanesOnly: true}
	if p.err != "" {
		d.Detail = p.err
	}
	if p.saving {
		d.Confirm = "Saving…"
	}
	return d
}

func (f *MachineForms) sidebarStyleInput(event input.Event) {
	p := f.sidebarStyle
	if p.saving {
		return
	}
	selectRow := func(i int) {
		p.selected = i
		f.requestSidebarPreview(sidebarStyles[i])
	}
	switch event.Kind {
	case input.KindKey:
		switch event.Key.Code {
		case uv.KeyUp, uv.KeyDown:
			selectRow(1 - p.selected)
		case uv.KeyEnter:
			f.saveSidebarStyle()
		case uv.KeyEscape:
			f.closeSidebarStyle()
		}
	case input.KindMouseClick, input.KindMouseMotion:
		mouse := event.Mouse
		d := p.dialog()
		outer, cancel, confirm := render.DialogRects(&d, f.app.st.PanesArea())
		row := mouse.Y - outer.Y - 3
		if outer.Contains(mouse.X, mouse.Y) && row >= 0 && row < len(sidebarStyles) {
			selectRow(row)
		}
		if event.Kind != input.KindMouseClick || mouse.Button != uv.MouseLeft {
			return
		}
		if confirm.Contains(mouse.X, mouse.Y) {
			f.saveSidebarStyle()
		} else if cancel.Contains(mouse.X, mouse.Y) {
			f.closeSidebarStyle()
		}
	}
}

func (f *MachineForms) requestSidebarPreview(style string) {
	if err := f.app.machineRequest(SidebarStylePreview + style); err != nil {
		f.app.machineError(err)
	}
}

func (f *MachineForms) closeSidebarStyle() {
	f.sidebarStyle = nil
	f.requestSidebarPreview("")
}

func (f *MachineForms) saveSidebarStyle() {
	p := f.sidebarStyle
	p.saving = true
	p.err = ""
	f.app.editConfiguration(config.Edit{Kind: "sidebar", Key: "machine_sidebar_style", Value: sidebarStyles[p.selected]}, func(_ config.Config, err error) {
		if err != nil {
			p.saving = false
			p.err = err.Error()
			return
		}
		f.closeSidebarStyle()
	})
}
