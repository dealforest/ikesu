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
var sidebarStyleDescriptions = [...]string{"Horizontal lines around headings", "Colored headings and indented groups"}

const sidebarStyleTitle = "Sidebar style"
const sidebarStyleConfirm = "apply"

type sidebarStylePicker struct {
	style  func() string
	native bool
	cursor int
	saving bool
	err    string
}

func (p *sidebarStylePicker) selected() int {
	if p.style() == config.MachineSidebarBands {
		return 1
	}
	return 0
}

func (f *MachineForms) OpenSidebarStyle(style func() string, state *model.AppState, native bool) {
	f.app.st = state
	f.app.menu = nil
	f.CloseDialog()
	p := &sidebarStylePicker{style: style, native: native}
	p.cursor = p.selected()
	f.sidebarStyle = p
}

func (p *sidebarStylePicker) menu(state *model.AppState) render.Menu {
	items := make([]render.MenuItem, 0, len(sidebarStyles)+1)
	for i, style := range sidebarStyles {
		item := render.MenuItem{Label: style, Detail: sidebarStyleDescriptions[i], Disabled: p.saving}
		if i == p.selected() {
			item.Status = "Previewing"
		}
		items = append(items, item)
	}
	confirm := render.MenuItem{Label: sidebarStyleConfirm, Detail: p.err, Disabled: p.saving}
	if p.saving {
		confirm.Status = "Saving…"
	}
	items = append(items, confirm)
	area := state.PanesArea()
	return render.Menu{Title: sidebarStyleTitle, Items: items, Sel: p.cursor, X: area.X, Y: area.Y, Hover: -1}
}

func (f *MachineForms) SetConfigEditor(editor func(config.Edit, func(config.Config, error))) {
	f.app.configEdit = editor
}

func (p *sidebarStylePicker) dialog() render.Dialog {
	lines := make([]string, len(sidebarStyles))
	for i := range lines {
		mark := "  "
		if i == p.selected() {
			mark = "› "
		}
		lines[i] = mark + sidebarStyles[i] + "   " + sidebarStyleDescriptions[i]
	}
	d := render.Dialog{Title: sidebarStyleTitle, Detail: "Preview the machine sidebars", Lines: lines, Confirm: sidebarStyleConfirm, Cancel: "cancel", DimPanesOnly: true}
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
		f.requestSidebarPreview(sidebarStyles[i])
	}
	switch event.Kind {
	case input.KindKey:
		switch event.Key.Code {
		case uv.KeyUp, uv.KeyDown:
			if !p.native {
				selectRow(1 - p.selected())
				return
			}
			direction := 1
			if event.Key.Code == uv.KeyUp {
				direction = -1
			}
			count := len(sidebarStyles) + 1
			p.cursor = (p.cursor + direction + count) % count
		case uv.KeyEnter:
			if p.native && p.cursor < len(sidebarStyles) {
				selectRow(p.cursor)
				// The native menu closes on a tap. Move its cursor to Apply so
				// even reselecting the same style reopens the menu for confirmation.
				p.cursor = len(sidebarStyles)
			} else {
				f.saveSidebarStyle()
			}
		case uv.KeyEscape:
			f.closeSidebarStyle()
		}
	case input.KindMouseClick, input.KindMouseMotion:
		if p.native {
			return
		}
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
	f.app.editConfiguration(config.Edit{Kind: "sidebar", Key: "machine_sidebar_style", Value: p.style()}, func(_ config.Config, err error) {
		if err != nil {
			p.saving = false
			p.err = err.Error()
			return
		}
		f.closeSidebarStyle()
	})
}
