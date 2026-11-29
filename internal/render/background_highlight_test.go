package render

import (
	"testing"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
)

func TestSidebarUnderlinesOnlyHighlightInSharedBackgroundTheme(t *testing.T) {
	for _, theme := range []string{"tokyo-night", "catppuccin"} {
		for _, mode := range []string{"single", "machines", "machines-rules"} {
			t.Run(theme+"/"+mode, func(t *testing.T) {
				s := model.New(t.TempDir(), 120, 32)
				s.SidebarVisible = true
				s.SidebarSize = 26
				s.ActiveWorkspace().Name = "Selected workspace"
				s.ActiveWorkspace().CustomName = true
				cfg := config.Config{}
				cfg.Theme.Name = theme
				if mode == "machines-rules" {
					cfg.UI.MachineSidebarStyle = config.MachineSidebarRules
				}
				in := Input{State: s, SidebarConfig: cfg}

				var f *Frame
				if mode == "single" {
					f = Compose(in).Frame
				} else {
					m := MachineSidebar{Active: "local", Groups: []MachineGroup{
						{ID: "local", Label: "Local", Status: "online", Input: &in},
						{ID: "remote", Label: "Mini", Status: "reconnecting"},
					}}
					f = ComposeMachines(in, &m).Frame
				}
				ground := map[string]int{"─": 0, "▾": 0, "│": 0}
				underlined := make(map[string]int, len(ground))
				selection := 0
				for i, area := range []layout.Rect{s.SidebarArea(), s.RightSidebarArea()} {
					for y := 0; y < f.H; y++ {
						var activeRow bool
						for x := area.X; x < area.X+area.W; x++ {
							cell := f.Cell(x, y)
							if _, ok := ground[cell.Content]; ok {
								ground[cell.Content]++
								if cell.Style.Underline != uv.UnderlineNone {
									underlined[cell.Content]++
								}
							}
							if i == 0 && cell.Content == "▌" {
								activeRow = true
							}
							if activeRow && cell.Content == "S" {
								selection++
								if cell.Style.Underline != uv.UnderlineSingle {
									t.Error("selected workspace text lost its underline")
								}
							}
						}
					}
				}
				for _, glyph := range []string{"─", "▾", "│"} {
					if ground[glyph] == 0 {
						t.Errorf("fixture is missing ground glyph %q", glyph)
					} else if underlined[glyph] != 0 {
						t.Errorf("ground glyph %q has underline in %d cells", glyph, underlined[glyph])
					}
				}
				if selection == 0 {
					t.Fatal("fixture is missing a selected row")
				}
			})
		}
	}
}
