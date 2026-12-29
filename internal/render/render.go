package render

import "github.com/kazuph/ikesu/internal/benchstage"

import (
	"fmt"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/kazuph/ikesu/internal/config"
	"github.com/kazuph/ikesu/internal/kitty"
	"github.com/kazuph/ikesu/internal/layout"
	"github.com/kazuph/ikesu/internal/model"
	"github.com/kazuph/ikesu/internal/weblink"
	"image/color"
	"strings"
)

// Palette colors (Catppuccin Mocha-ish).
var (
	Accent  = color.RGBA{0x89, 0xb4, 0xfa, 0xff} // blue
	Dim     = color.RGBA{0x6c, 0x70, 0x86, 0xff} // overlay0
	Text    = color.RGBA{0xcd, 0xd6, 0xf4, 0xff} // text
	Subtle  = color.RGBA{0xa6, 0xad, 0xc8, 0xff} // subtext0
	Surface = color.RGBA{0x31, 0x32, 0x44, 0xff} // surface0
	SurfDim = color.RGBA{0x18, 0x18, 0x25, 0xff} // surface_dim (mantle)
	Red     = color.RGBA{0xf3, 0x8b, 0xa8, 0xff}
	Green   = color.RGBA{0xa6, 0xe3, 0xa1, 0xff}
	Yellow  = color.RGBA{0xf9, 0xe2, 0xaf, 0xff}
	Peach   = color.RGBA{0xfa, 0xb3, 0x87, 0xff}
	Mauve   = color.RGBA{0xcb, 0xa6, 0xf7, 0xff}
)

// StatusGlyph describes how a pane's agent status is drawn. Key is the
// state key (done / working / blocked / idle / unknown) used for counts;
// Rune is the currently displayed symbol (animated for working).
type StatusGlyph struct {
	Key   string
	Rune  string
	Color color.Color
	Bold  bool
}

// CursorInfo is the pane cursor position/visibility used for IME anchoring.
type CursorInfo struct {
	X, Y    int
	Visible bool
}

// PaneViewport relates a painted content rectangle to the terminal buffer
// and screen as they were when its grid was captured.
type PaneViewport struct {
	Inner                    layout.Rect
	BufferTop, ScreenTop     int
	Cols, Rows, CellW, CellH int
	Links                    *PaneLinks `json:",omitempty"`
}

// PaneLinks contains the link targets captured with the grid. A nil value
// denotes a viewport from a client that did not report link metadata.
type PaneLinks struct {
	Menu, Plugin []weblink.Span
}

// PaneSnap is everything render needs to draw one pane.
type PaneSnap struct {
	Viewport       PaneViewport
	Graphics       []kitty.Placement
	Seen           bool
	StateChangeSeq uint64
	Grid           [][]uv.Cell // content cells, [row][col], scroll applied
	Label          string      // process/agent name for the border title
	Title          string      // terminal OSC title
	TaskTitle      string      // reported display task, preferred over OSC
	Branch         string      // pane cwd branch, used only on the pane border
	Tokens         map[string]string
	StateLabels    map[string]string
	DisplayAgent   string
	Agent          string // detected agent id ("" = not identified)
	// Restore is "saved session" / "no saved session" for agent panes,
	// shown right-aligned on the top border (SPEC G1).
	Restore           string
	Status            StatusGlyph
	Focused           bool
	Dead              bool
	Cursor            CursorInfo
	ScrollOff         int // scrollback lines above the live screen
	ScrollN           int // total scrollback length
	SuppressScrollbar bool
}

// Selection is a linear (anchor→head) range inside one pane's inner rect,
// expressed in pane-content cell coordinates.
type Selection struct {
	Pane int
	// From/To are normalized (From is above-or-equal To).
	FromX, FromY int
	ToX, ToY     int
}

// Menu is a right-click popup.
type Menu struct {
	Worktree  bool
	Filter    string
	Filtering bool
	Total     int
	X, Y      int // requested position (top-left), clamped at draw
	Title     string
	Items     []MenuItem
	Global    bool
	MinWidth  int
	Scroll    int
	Hover     int // index under the pointer; -1 = none
	Sel       int // keyboard-selected item; -1 = none

	PaneSeparators bool // Use pane-style separators in a global menu.
}

// MenuItem is one menu row; Separator rows draw a rule.
type MenuItem struct {
	Detail    string
	Status    string
	Label     string
	Separator bool
	Disabled  bool
}

// Toast is a transient notification box shown at the top-right.
type Toast struct {
	Title    string
	Body     string
	Kind     string // "needs_attention" | "finished"
	Position string
}

// Input is everything Compose needs for one frame.
// JobDot is one colored ● shown on a workspace row for a meaningful
// background job (SPEC G2). The snapshot (status filtering and runner
// liveness) is computed upstream — rendering never probes processes.
type JobDot struct {
	Color color.Color
}

type Input struct {
	// LegacySidebarControls keeps input geometry aligned with older peers.
	LegacySidebarControls bool
	SidebarMenuRight      bool

	ApprovalCounts     map[int]int
	ApprovalGuardPanes map[int]bool
	Approval           *Approval
	RestoreFailures    map[int]string
	GraphicsPatches    []PaneGraphicsPatch
	SurfaceRevision    uint64
	PanePalette        *Palette
	ServerUI           bool
	// LocalFileLinks lets file:// links detected in pane text reach the host
	// (see LinkifyPaneText). Only the client sets it, and only while it shows
	// panes of its own machine: a remote pane's path names a remote file.
	LocalFileLinks    bool `json:"-"`
	State             *model.AppState
	SidebarConfig     config.Config
	SidebarPanel      *SidebarPanel // the usage and plugin block at the bottom of the left sidebar
	RightSidebarPanel *SidebarPanel
	groupedSidebars   bool
	bandedSidebars    bool
	leftSidebarCrop   int
	WorkspaceTokens   map[int]map[string]string
	Panes             map[int]*PaneSnap
	Scroll            map[int]int
	SidebarHover      bool
	RightSidebarHover bool
	// JobDots maps workspace index → job dots drawn on its sidebar row.
	JobDots         map[int][]JobDot
	Jobs            []JobRow
	JobsPanel       bool
	JobScroll       int
	Git             map[int]GitStatus
	WorkspaceNames  map[int]string
	BrowserOpen     map[int]bool    `json:"-"` // Window-local workspace IDs.
	BrowserOpenTabs map[string]bool `json:"-"` // Canonical sN:tN IDs, only in tab mode.
	BrowserPlaying  map[int]bool    `json:"-"` // Window-local, keyed by workspace ID.
	// WorkspacePreviews maps workspace ID → one line from its first tab's
	// first pane, shown as the full density card's third line.
	WorkspacePreviews map[int]string
	SelectedWorkspace *int
	// SectionKeyFocus is the section heading ⌘J/⌘K rests on.
	SectionKeyFocus model.Section
	// CommandHints are drawn over the left sidebar while ⌘ is held.
	CommandHints *CommandHints
	// PanelKeyFocus is the plugin heading (its Key) ⌘J/⌘K rests on.
	PanelKeyFocus    string
	DropIndex        *int
	DragSection      model.Section
	DraggedWorkspace int
	Dragging         bool
	DragFromGit      bool

	Navigator           *Navigator
	Settings            *Settings
	Menu                *Menu
	Dialog              *Dialog
	Sel                 *Selection
	ConfigWarning       string
	ConfigWarningBanner bool
	Toast               *Toast

	Spin                   int  // working-spinner frame
	Koi                    bool // Set only by the presenting client, never the server clock.
	KoiTime                float64
	KoiMotion              map[string]koiMotion `json:"-"`
	KoiRipple              *KoiRipple           `json:"-"`
	KoiGlow                map[string]bool      `json:"-"`
	KoiKitty               bool
	KoiCellW, KoiCellH     int
	Copied                 string // flash text, e.g. " copied 12 chars "
	ModeHint               string
	Prefix                 bool // prefix-key pending
	SidebarScroll          int  // workspace rows scrolled off the top
	AgentScroll            int
	MobileSwitcher         bool
	MobileMenu             []MenuItem
	TabScroll              int
	TabScrollManual        bool
	MobileScroll           int
	MobileOyagoi           int
	MobileOyagoiCollapsed  bool
	MobileOyagoiGeneration string
	MobileForeignOyagoi    string
	// CopyLabel is the action bar's left button text: " COPY ",
	// " PHONE COPY " or " EXIT COPY " (SPEC G1).
	CopyLabel string
	// Copy is the copy-mode view mark (nil = not in copy mode).
	Copy *CopyMark
	// CopyHint is the copy-mode help row drawn on the pane's bottom
	// frame row (in-layout) or the panes area's last row (fullscreen):
	// " COPY  h/j/k/l … " or the search prompt (SPEC G6).
	CopyHint string
	// Help is the keybind-help overlay (SPEC G6 prefix+? / [menu]→keybinds).
	Help *HelpInput
}

// CopyMark locates the copy-mode cursor in pane-inner cell coords and,
// when Fullscreen, makes the pane cover the whole panes area without a
// frame (SPEC G6).
type CopyMark struct {
	Pane       int
	X, Y       int // cursor in inner cell coords
	Fullscreen bool
	Sel        *Selection
}

// Output is a composed frame plus the cursor anchor for IME positioning.
type Output struct {
	PaneViewports map[int]PaneViewport `json:",omitempty"`
	ApprovalRect  layout.Rect
	// ApprovalScroll is the first approval line shown; ApprovalMaxScroll is the
	// largest first line that still fills the dialog.
	ApprovalScroll    int `json:",omitempty"`
	ApprovalMaxScroll int `json:",omitempty"`
	AnswerRects       map[int]layout.Rect
	Frame             *Frame
	AnchorX           int
	AnchorY           int
	AnchorVisible     bool
	AnchorShape       int
	// TabHits maps each tab of the active workspace to its bar rect;
	// NewTabRect is the "+" button. Both feed the mouse layer.
	TabScroll, TabScrollLeft, TabScrollRight int
	TabLeftRect, TabRightRect                layout.Rect
	TabHits                                  []layout.Rect
	NewTabRect                               layout.Rect
	// ActionBar is the bottom pane action bar's button hit areas; zero
	// rects mean the button did not fit and must not fire.
	ActionBar ActionBarRects
	// MenuRect/DialogRects/ToastRect let the mouse layer hit-test overlays.
	ConfigWarningRect layout.Rect
	ToastRect         layout.Rect
	MenuRect          layout.Rect
	MenuItemRows      []layout.Rect // per-item row rects (absolute coords)
	DialogRect        layout.Rect
	DialogConfirm     layout.Rect
	DialogActions     []layout.Rect
	// HelpRect lets the mouse layer hit-test the help overlay.
	HelpRect     layout.Rect
	DialogCancel layout.Rect
}

// ActionBarRects are the bottom action bar's clickable regions (SPEC G1).
type ActionBarRects struct {
	Area     layout.Rect
	Copy     layout.Rect
	Preset   layout.Rect
	Cycle    layout.Rect
	Rotate   layout.Rect
	Equalize layout.Rect
}

// HelpRow is one row in the keybind help overlay: either a group header
// or a binding→command pair (SPEC G6).
type HelpRow struct {
	Group bool
	Bind  string
	Cmd   string
}

// HelpInput feeds the keybind help overlay.
type HelpInput struct {
	Rows   []HelpRow
	Scroll int // first visible content row
}

// Compose renders the entire screen into a frame.
func Compose(in Input) *Output {
	return compose(in, nil, "", false)
}

func ComposeMachines(in Input, machines *MachineSidebar) *Output {
	return compose(in, machines, "", false)
}

func ComposeClient(in Input, machines *MachineSidebar, version string, notice bool) *Output {
	return compose(in, machines, version, notice)
}

// Composer owns alternating frame buffers for a single presentation loop.
// A returned frame remains unchanged through the following composition, so
// the terminal encoder can compare it with the next frame. It must not escape
// that loop or be retained across two subsequent compositions.
type Composer struct{ latest, spare *Frame }

func (c *Composer) ComposeClient(in Input, machines *MachineSidebar, version string, notice bool) *Output {
	out := composeInto(in, machines, version, notice, c.spare)
	c.spare, c.latest = c.latest, out.Frame
	return out
}

func compose(in Input, machines *MachineSidebar, version string, notice bool) *Output {
	return composeInto(in, machines, version, notice, nil)
}

func composeInto(in Input, machines *MachineSidebar, version string, notice bool, f *Frame) *Output {
	defer benchstage.Span("render.compose")()
	s := in.State
	if f == nil {
		f = NewFrame(s.Cols, s.Rows)
	} else {
		f.reset(s.Cols, s.Rows)
	}
	f.Palette = ConfigPalette(in.SidebarConfig)
	appliedPalette := f.Palette
	if in.Settings != nil {
		f.Palette = CustomPalette(in.Settings.Theme, in.SidebarConfig.Theme.Custom)
	}
	if value, explicit := in.SidebarConfig.Theme.Custom["surface0"]; explicit {
		if parsed, err := config.ParseThemeColor(value); err == nil && parsed == nil {
			f.Palette.Surface = transparentSurfaceBackground{}
		}
	}
	out := &Output{Frame: f, AnchorX: s.Cols - 1, AnchorY: s.Rows - 1}

	in.groupedSidebars = machines != nil && len(machines.Groups) > 1
	in.bandedSidebars = in.groupedSidebars && in.SidebarConfig.MachineSidebarStyle() == config.MachineSidebarBands
	drawSidebar(f, s, in)
	drawRightSidebar(f, s, in)
	if machines != nil {
		machines.draw(f, in)
	}
	drawSidebarPanelAt(f, in.RightSidebarPanel, RightSidebarPanelRect(s, in.RightSidebarPanel), in.bandedSidebars, in.PanelKeyFocus, in.panelHints())
	drawKoiDecoration(f, in, machines)
	drawTabBar(f, s, in, out)
	previewPalette := f.Palette
	if in.ServerUI {
		f.Palette = appliedPalette
		if in.PanePalette != nil {
			f.Palette = *in.PanePalette
		}
	}
	drawPanes(f, s, in, out)
	f.Palette = previewPalette
	drawSidebarBoundaries(f, s, in)
	if !in.LegacySidebarControls {
		drawSidebarMenu(f, s, in.ServerUI, in.SidebarMenuRight)
	}
	if machines != nil {
		machines.drawPaneStatus(f, in, out)
	}
	if in.ModeHint != "" && !(in.ServerUI && in.Prefix) {
		area := s.PanesArea()
		drawModeHint(f, area.X, area.Y+area.H-1, area.W, in.ModeHint)
	}
	drawActionBar(f, s, in, out)
	drawClientVersion(f, in, version, notice)
	if s.Mobile() {
		drawMobile(f, in, out, machines)
	}
	if in.ServerUI && in.Copy != nil {
		x := 0
		if in.Copied != "" {
			x = s.PanesArea().X
		}
		drawCopyStatus(f, x, s.Rows-1, s.Cols-x, in.CopyHint, in.ServerUI)
		out.ActionBar = ActionBarRects{}
	}
	if in.ServerUI {
		drawSidebarCopyFeedback(f, in)
	}
	applyPersistentBackground(f, in, out.TabHits)
	if _, tagged := f.Palette.Surface.(transparentSurfaceBackground); tagged {
		f.Palette.Surface = nil
	}
	// Floating surfaces erase underlying terminal text to stay readable.
	palette := f.Palette
	if f.Palette.PopupBG == nil {
		f.Palette.PopupBG = ThemePalette(in.SidebarConfig.ThemeName()).PopupBG
		if f.Palette.PopupBG == nil {
			f.Palette.PopupBG = f.Palette.PanelBG
		}
	}
	defer func() { f.Palette = palette }()

	drawPopup(f, in, out)
	drawApprovalIndicators(f, in, out)
	if in.Approval != nil {
		drawApproval(f, in, out)
	}
	if in.Dialog != nil || in.Help != nil || in.Settings != nil {
		for i := range f.Cells {
			if in.Dialog != nil && (in.Dialog.DimPanesOnly || !in.Dialog.InputEdit && !in.Dialog.CenterTerminal) {
				x, y := i%f.W, i/f.W
				area := s.PanesArea()
				if x < area.X || x >= area.X+area.W || y < area.Y || y >= area.Y+area.H {
					continue
				}
			}
			f.Cells[i].Style.Attrs |= uv.AttrFaint
		}
	}
	if in.Menu != nil {
		drawMenu(f, in.Menu, out)
	}
	actionDialog := in.Dialog != nil && len(in.Dialog.Actions) != 0
	if in.Dialog != nil && !actionDialog {
		area := s.PanesArea()
		if in.Dialog.InputEdit || in.Dialog.CenterTerminal {
			area = layout.Rect{W: f.W, H: f.H}
		}
		drawDialog(f, in.Dialog, out, area)
	}
	if in.ConfigWarning != "" && in.ConfigWarningBanner && in.ServerUI && !strings.HasPrefix(in.ConfigWarning, "config.toml") {
		drawEndpointWorktreeWarning(f, in, out)
	} else if in.ConfigWarning != "" {
		w := min(f.W, len(in.ConfigWarning)+2)
		r := layout.Rect{X: f.W - w, Y: 1, W: w, H: 1}
		out.ConfigWarningRect = r
		style := uv.Style{Fg: f.Palette.Yellow, Bg: f.Palette.Surface}
		if in.ConfigWarningBanner {
			r.Y = 0
			if strings.HasPrefix(in.ConfigWarning, "config.toml") {
				r = configWarningBounds(r, s.SidebarArea().W, f.W, out)
			}
			out.ConfigWarningRect = r
			style = uv.Style{Fg: f.Palette.SurfDim, Bg: f.Palette.Yellow, Attrs: uv.AttrBold}
			if in.Dialog != nil || in.Help != nil || in.Settings != nil {
				style.Attrs |= uv.AttrFaint
			}
		}
		f.Fill(r.X, r.Y, r.W, r.H, " ", style)
		f.Text(r.X+1, r.Y, in.ConfigWarning, style, r.X+r.W)
	}
	if in.Toast != nil {
		if in.ServerUI && s.Mobile() {
			drawMobileToast(f, in.Toast, out)
		} else {
			drawToast(f, in.Toast, out)
		}
	}
	if in.Copied != "" && !in.ServerUI && s.SidebarVisible && s.SidebarArea().W > 0 && (in.SidebarConfig.UI.Toast.Clipboard.Enabled == nil || *in.SidebarConfig.UI.Toast.Clipboard.Enabled) {
		if position := in.SidebarConfig.UI.Toast.Clipboard.Position; position != "" {
			drawToast(f, &Toast{Title: in.Copied, Position: position}, out)
		} else {
			drawCopyFeedback(f, s.PanesArea(), in.Copied)
		}
	}
	if in.Help != nil {
		drawHelp(f, in.Help, out)
	}
	if in.Settings != nil {
		drawSettings(f, in.Settings)
	}
	if in.Navigator != nil {
		spin := 0
		if in.ServerUI {
			spin = in.Spin
		}
		drawNavigator(f, in.Navigator, spin)
	}
	if actionDialog {
		drawDialog(f, in.Dialog, out, layout.Rect{W: f.W, H: f.H})
	}
	coverInputGraphics(in, out)
	return out
}

// --- panes ---

func drawPanes(f *Frame, s *model.AppState, in Input, out *Output) {
	ws := s.ActiveWorkspace()
	if ws == nil {
		return
	}
	area := s.PanesArea()
	// Fullscreen copy: the pane covers the terminal area with no frame,
	// title, gutter or split border (SPEC G6).
	if in.Copy != nil && in.Copy.Fullscreen {
		if snap := in.Panes[in.Copy.Pane]; snap != nil {
			f.CopyGrid(area.X, area.Y, clipGrid(snap.Grid, area.W, area.H))
			linkifyPaneText(f, snap, area.X, area.Y, area.W, area.H, in.LocalFileLinks)
			paneGraphics(f, in.Copy.Pane, snap, area.X, area.Y, area.W, area.H)
			if in.Copy.Sel != nil {
				applyCopySelection(f, area.X, area.Y, area.W, area.H, in.Copy.Sel)
			}
			if in.Copy.X >= 0 && in.Copy.X < area.W && in.Copy.Y >= 0 && in.Copy.Y < area.H {
				drawCopyCursor(f, area.X+in.Copy.X, area.Y+in.Copy.Y, in.ServerUI)
			}
		}
		if !in.ServerUI {
			drawCopyStatus(f, area.X, area.Y+area.H-1, area.W, in.CopyHint, in.ServerUI)
		}
		return
	}
	t := ws.TabRef()
	if t == nil {
		return
	}
	panes := s.DisplayPaneRects()
	for _, pr := range panes {
		snap := in.Panes[pr.ID]
		inner, gutter := model.PaneContentRect(pr.Rect, s.PaneBorders)
		ix, iy, iw, ih := inner.X, inner.Y, inner.W, inner.H
		if s.PaneBorders && pr.Rect.W > 2 && pr.Rect.H > 2 {
			borderSty := uv.Style{Fg: f.Palette.Dim}
			if pr.IsFocused {
				borderSty = uv.Style{Fg: f.Palette.Accent}
			}
			if isPaneBlocked(snap) {
				borderSty = uv.Style{Fg: f.Palette.Red}
			}
			if snap != nil && snap.Dead {
				borderSty = uv.Style{Fg: f.Palette.Dim, Attrs: uv.AttrFaint}
			}
			// Share the sidebar's existing line without leaving detached corners
			// at the old pane edge. Content and PTY geometry remain unchanged.
			frame := paneFrameRect(s, pr.Rect)
			f.Box(frame.X, frame.Y, frame.W, frame.H, borderSty)

			// Title: " ZOOM? %<id> <label> <terminal title> " — hidden
			// below width 4, truncated to pane width-4 with '…'
			// (SPEC G1 pane contract). The agent restore label wins the
			// right edge; the left title yields to it.
			titleStop := pr.Rect.X + pr.Rect.W - 1
			titleAtJunction := false
			if snap != nil && snap.Restore != "" && snap.Agent != "" && pr.Rect.W >= 34 {
				rl := " " + snap.Restore + " "
				rw := len([]rune(rl))
				titleStop = pr.Rect.X + pr.Rect.W - 1 - rw
				restoreStyle := borderSty
				if in.ServerUI && pr.IsFocused && !snap.Dead {
					restoreStyle.Attrs |= uv.AttrBold
				}
				f.Text(titleStop, pr.Rect.Y, rl, restoreStyle, pr.Rect.X+pr.Rect.W-1)
			}
			// A gapless row can be both this header and the upper pane's bottom.
			// Leave the incoming divider visible instead of painting title text over it.
			if !s.PaneGaps {
				for _, above := range panes {
					if above.Rect.W <= 2 || above.Rect.H <= 2 || above.Rect.Y+above.Rect.H-1 != pr.Rect.Y {
						continue
					}
					border := paneFrameRect(s, above.Rect)
					for _, x := range []int{border.X, border.X + border.W - 1} {
						if x > pr.Rect.X && x < titleStop {
							titleStop = x
							titleAtJunction = true
						}
					}
				}
			}
			if pr.Rect.W > 4 {
				title := paneTitle(pr, snap, t)
				titleSty := borderSty
				if pr.IsFocused && (snap == nil || !snap.Dead) {
					titleSty.Attrs |= uv.AttrBold
				}
				// The reference admits a wide glyph whose head fits before the
				// restore slot, allowing its tail to occupy the leading space.
				x := pr.Rect.X + 1
				for text := " " + title + " "; text != ""; {
					if x >= titleStop {
						break
					}
					glyph, width := ansi.FirstGraphemeCluster(text, ansi.GraphemeWidth)
					text = text[len(glyph):]
					if width < 1 {
						width = 1
					}
					if x+width > titleStop && (titleAtJunction || titleStop == pr.Rect.X+pr.Rect.W-1) {
						f.Set(x, pr.Rect.Y, "…", titleSty)
						break
					}
					f.Set(x, pr.Rect.Y, glyph, titleSty)
					x += width
				}
			}

			// Scroll indicator on the top border, left of the restore
			// label's slot.
			if off := in.Scroll[pr.ID]; off > 0 && pr.Rect.W > 10 {
				ind := fmt.Sprintf(" ↑%d ", off)
				w := len([]rune(ind))
				f.Text(titleStop-w, pr.Rect.Y, ind, uv.Style{Fg: f.Palette.Yellow}, titleStop)
			}

		}
		// Content.
		if snap != nil {
			out.recordPaneViewport(pr.ID, inner, snap.Viewport)
			f.CopyGrid(ix, iy, clipGrid(snap.Grid, iw, ih))
			linkifyPaneText(f, snap, ix, iy, iw, ih, in.LocalFileLinks)
			paneGraphics(f, pr.ID, snap, ix, iy, iw, ih)
		}
		if reason, ok := in.RestoreFailures[pr.ID]; ok && iw > 0 && ih > 0 {
			lines := RestoreFailureLines(reason, iw)
			offset := min(max(in.Scroll[pr.ID], 0), max(len(lines)-ih, 0))
			for y := 0; y < ih && offset+y < len(lines); y++ {
				f.Text(ix, iy+y, lines[offset+y], uv.Style{Fg: f.Palette.Yellow}, ix+iw)
			}
		}
		if !in.ServerUI && (in.SelectedWorkspace != nil || in.Navigator != nil || in.Menu != nil) && !pr.IsFocused {
			for y := iy; y < iy+ih; y++ {
				for x := ix; x < ix+iw; x++ {
					f.Cells[y*f.W+x].Style.Attrs |= uv.AttrFaint
				}
			}
		}

		// Selection highlight (mouse drag or copy-mode anchor range).
		if in.Sel != nil && in.Sel.Pane == pr.ID {
			applySelection(f, ix, iy, iw, ih, in.Sel)
		}
		if in.Copy != nil && in.Copy.Pane == pr.ID {
			if in.Copy.Sel != nil {
				applyCopySelection(f, ix, iy, iw, ih, in.Copy.Sel)
			}
			// Copy cursor lives strictly inside the pane's inner rect.
			if cx, cy := ix+in.Copy.X, iy+in.Copy.Y; cx >= ix && cx < ix+iw && cy >= iy && cy < iy+ih {
				drawCopyCursor(f, cx, cy, in.ServerUI)
			}
			// The help row replaces the pane's bottom frame row.
			if !in.ServerUI {
				drawCopyStatus(f, pr.Rect.X, pr.Rect.Y+pr.Rect.H-1, pr.Rect.W, in.CopyHint, in.ServerUI)
			}
		}

		// Draw after the content/selection so visibility never changes PTY width.
		if gutter > 0 && in.SidebarConfig.PaneScrollbarMode() != "off" {
			off := in.Scroll[pr.ID]
			if in.Copy != nil && in.Copy.Pane == pr.ID && snap != nil {
				off = snap.ScrollOff
			}
			drawGutter(f, inner, snap, off, pr.IsFocused)
		}

		// IME cursor anchor for the focused pane.
		if pr.IsFocused && snap != nil {
			out.AnchorX = ix + snap.Cursor.X
			out.AnchorY = iy + snap.Cursor.Y
			out.AnchorVisible = snap.Cursor.Visible
			if !snap.Cursor.Visible && revealIMECursor(in.SidebarConfig, snap.Agent) {
				out.AnchorVisible = true
				out.AnchorShape = imeCursorShape(in.SidebarConfig.Experimental.CJKIMECursorShape)
			}
			if out.AnchorX < ix {
				out.AnchorX = ix
			}
			if out.AnchorY < iy {
				out.AnchorY = iy
			}
			if out.AnchorX >= ix+iw {
				out.AnchorX = ix + iw - 1
			}
			if out.AnchorY >= iy+ih {
				out.AnchorY = iy + ih - 1
			}
		}
	}
	joinPaneDividers(f, s, in.Panes)
}

// RestoreFailureLines wraps the full error to the pane's cell width.
func RestoreFailureLines(reason string, width int) []string {
	return strings.Split(ansi.Hardwrap("シェルを起動できません: "+reason, max(width, 1), true), "\n")
}

func isPaneBlocked(snap *PaneSnap) bool {
	return snap != nil && !snap.Dead && snap.Status.Key == "blocked"
}

// paneTitle builds the border title: "ZOOM %<id> <label> <title>" for the
// zoomed focused pane, otherwise "%<id> <label> <title>". Blocked (ask) panes
// prepend a bell mark before "%<id>".
func paneTitle(pr layout.PaneRect, snap *PaneSnap, t *model.Tab) string {
	lbl := label(snap)
	title := fmt.Sprintf("%%%d %s", pr.ID, lbl)
	if isPaneBlocked(snap) {
		title = "🔔 " + title
	}
	if snap != nil {
		if text := paneTaskOrOSC(snap); text != "" {
			title += " " + text
		}
		if snap.Branch != "" {
			title += " " + snap.Branch
		}
	}
	if t.Zoomed == model.PaneID(pr.ID) {
		title = "ZOOM " + title
	}
	return truncateEllipsis(title, pr.Rect.W-4)
}

// truncateEllipsis limits terminal cells, keeping the ellipsis inside the frame.
func truncateEllipsis(s string, n int) string {
	if n <= 0 {
		return ""
	}
	return ansi.Truncate(s, n, "…")
}

// drawCopyCursor paints the copy-mode cursor: fg popup background, bg accent,
// BOLD (SPEC G1/G6).
func drawCopyCursor(f *Frame, x, y int, endpoint bool) {
	c := f.Cell(x, y)
	// The observed cursor is invisible on the trailing cell of a wide glyph.
	if c == nil || c.Width == 0 {
		return
	}
	if c.Content == "" {
		f.Set(x, y, " ", c.Style)
		c = f.Cell(x, y)
	}
	c.Style.Fg = copyControlText(f.Palette, endpoint)
	c.Style.Bg = f.Palette.Accent
	c.Style.Attrs = uv.AttrBold
}

// --- bottom pane action bar (SPEC G1) ---

// drawActionBar draws the one-row bar under the panes: the sidebar preset
// and copy controls on the left, CYCLE LAYOUT / ROTATE PANES / EQUALIZE right-aligned with
// 1-cell gaps and a 1-cell right margin. Buttons that do not fit are
// neither drawn nor clickable.
func drawActionBar(f *Frame, s *model.AppState, in Input, out *Output) {
	area := s.ActionBarArea()
	if area.W <= 0 {
		return
	}
	out.ActionBar.Area = area
	base := uv.Style{Fg: f.Palette.Dim} // reset bg, overlay0 fg
	btn := uv.Style{Fg: f.Palette.Accent, Attrs: uv.AttrBold, Underline: uv.UnderlineSingle}
	f.Fill(area.X, area.Y, area.W, 1, " ", base)

	copyLabel := in.CopyLabel
	if copyLabel == "" {
		copyLabel = " COPY "
	}
	x := area.X
	cw := len([]rune(copyLabel))
	preset := s.PresetLabel()
	if sidebar := s.SidebarArea(); !in.LegacySidebarControls && s.SidebarVisible && sidebar.W > 0 && area.W >= cw+len(preset) {
		f.Text(x, area.Y, preset, btn, area.X+area.W)
		out.ActionBar.Preset = layout.Rect{X: x, Y: area.Y, W: len(preset), H: 1}
		x += len(preset)
	}
	if cw > 0 {
		cw = min(cw, area.X+area.W-x)
		f.Text(x, area.Y, copyLabel, btn, area.X+area.W)
		out.ActionBar.Copy = layout.Rect{X: x, Y: area.Y, W: cw, H: 1}
		x += cw
	}

	labels := []struct {
		text string
		slot *layout.Rect
	}{
		{" CYCLE LAYOUT ", &out.ActionBar.Cycle},
		{" ROTATE PANES ", &out.ActionBar.Rotate},
		{" EQUALIZE ", &out.ActionBar.Equalize},
	}
	total := 0
	for _, l := range labels {
		total += len(l.text)
	}
	gap, margin := 1, 1
	if in.LegacySidebarControls {
		x = area.X
	} else if area.X+area.W-x < total+len(labels) {
		// The labels carry their own padding when the extra gaps do not fit.
		gap, margin = 0, 0
	}
	x = max(x, area.X+area.W-total-gap*(len(labels)-1)-margin)
	for _, l := range labels {
		w := len([]rune(l.text))
		if x+w > area.X+area.W {
			continue
		}
		f.Text(x, area.Y, l.text, btn, area.X+area.W)
		*l.slot = layout.Rect{X: x, Y: area.Y, W: w, H: 1}
		x += w + gap
	}
}

// drawCopyHint renders the copy-mode help/search row at (x, y); the
// row (the pane's bottom frame row) is cleared first so no border
// remnants show past the text.
func drawCopyHint(f *Frame, x, y, w int, hint string) {
	if hint == "" || w <= 0 {
		return
	}
	f.Fill(x, y, w, 1, " ", uv.Style{})
	f.Text(x, y, hint, uv.Style{Fg: f.Palette.Dim}, x+w)
}

func drawCopyStatus(f *Frame, x, y, w int, hint string, endpoint bool) {
	if hint == "" || w <= 0 {
		return
	}
	base := uv.Style{Bg: f.Palette.PopupBG}
	f.Fill(x, y, w, 1, " ", base)
	dim := base
	dim.Fg = f.Palette.Dim
	f.Text(x, y, hint, dim, x+w)
	key := uv.Style{Fg: f.Palette.Accent, Bg: f.Palette.PopupBG, Attrs: uv.AttrBold}
	if !strings.HasPrefix(hint, " COPY  h/j/k/l") {
		query := strings.TrimPrefix(hint, " COPY  ")
		if i := strings.Index(query, "█"); i >= 0 {
			start := x + len(" COPY  ")
			f.Text(start, y, query[:1], key, x+w)
			f.Text(start+1, y, query[1:i], uv.Style{Fg: f.Palette.Text, Bg: f.Palette.PopupBG}, x+w)
			f.Text(start+ansi.StringWidth(query[:i]), y, "█", key, x+w)
		}
	} else {
		for _, token := range []string{"h/j/k/l w/b/e { }", "/ ?", "n/N", "v/space", "y/enter", "q/esc", "esc"} {
			if i := strings.Index(hint, token); i >= 0 {
				f.Text(x+ansi.StringWidth(hint[:i]), y, token, key, x+w)
			}
		}
	}
	f.Text(x, y, " COPY ", uv.Style{Fg: copyControlText(f.Palette, endpoint), Bg: f.Palette.Accent, Attrs: uv.AttrBold}, x+w)
	if c := f.Cell(x+len(" COPY "), y); c != nil && len(hint) > len(" COPY ") && len(" COPY ") < w {
		c.Style = base
	}
}

func clipGrid(g [][]uv.Cell, w, h int) [][]uv.Cell {
	if len(g) > h {
		g = g[:max(h, 0)]
	}
	for _, row := range g {
		if len(row) > w {
			clipped := make([][]uv.Cell, len(g))
			for i, row := range g {
				clipped[i] = row[:min(len(row), max(w, 0))]
			}
			return clipped
		}
	}
	return g
}

func applySelection(f *Frame, ix, iy, iw, ih int, sel *Selection) {
	applySelectionStyle(f, ix, iy, iw, ih, sel)
}

func applyCopySelection(f *Frame, ix, iy, iw, ih int, sel *Selection) {
	applySelectionStyle(f, ix, iy, iw, ih, sel)
}

func applySelectionStyle(f *Frame, ix, iy, iw, ih int, sel *Selection) {
	for y := 0; y < ih; y++ {
		var x0, x1 int
		switch {
		case y < sel.FromY || y > sel.ToY:
			continue
		case sel.FromY == sel.ToY:
			x0, x1 = sel.FromX, sel.ToX
		case y == sel.FromY:
			x0, x1 = sel.FromX, iw-1
		case y == sel.ToY:
			x0, x1 = 0, sel.ToX
		default:
			x0, x1 = 0, iw-1
		}
		for x := x0; x <= x1 && x < iw; x++ {
			if c := f.Cell(ix+x, iy+y); c != nil {
				// Both mouse and copy-mode selections use the captured terminal colors.
				c.Style = uv.Style{Fg: ansi.IndexedColor(15), Bg: color.RGBA{71, 71, 71, 255}}
			}
		}
	}
}

// --- status line ---

// StatusButtons returns the clickable rects for the three status buttons
// (split vertical, split horizontal, close) on the status line.
func StatusButtons(cols, rows int) (splitV, splitH, close layout.Rect) {
	y := rows - 1
	if y < 0 {
		return
	}
	close = layout.Rect{X: cols - 7, Y: y, W: 7, H: 1}
	splitH = layout.Rect{X: cols - 7 - 10, Y: y, W: 10, H: 1}
	splitV = layout.Rect{X: cols - 7 - 10 - 10, Y: y, W: 10, H: 1}
	return
}

func drawStatusLine(f *Frame, s *model.AppState, in Input) {
	if !s.Mobile() {
		return
	}
	y := s.Rows - 1
	if y < 0 {
		return
	}
	base := uv.Style{Fg: f.Palette.Subtle, Bg: f.Palette.Surface}
	f.Fill(0, y, s.Cols, 1, " ", base)

	x := f.Text(0, y, " ikesu  prefix: C-b", base, s.Cols)
	if in.Prefix {
		f.Text(x, y, "  PREFIX ", uv.Style{Attrs: uv.AttrReverse, Bg: f.Palette.Surface}, s.Cols)
	}
	f.Text(x+9, y, fmt.Sprintf("  workspace %d/%d", s.Active+1, len(s.Workspaces)), base, s.Cols)

	// Right side: agent counts + buttons (hidden when too narrow).
	right := s.Cols - 1
	if s.Cols >= 60 {
		sv, sh, cl := StatusButtons(s.Cols, s.Rows)
		btn := uv.Style{Fg: f.Palette.Subtle, Bg: f.Palette.Surface}
		f.Text(sv.X, y, "[split │]", btn, sv.X+sv.W)
		f.Text(sh.X, y, "[split ─]", btn, sh.X+sh.W)
		f.Text(cl.X, y, "[close]", btn, cl.X+cl.W)
		right = sv.X - 1
	}

	// Agent summary counts by state key, ahead of the buttons.
	counts := map[string]int{}
	for _, ws := range s.Workspaces {
		for _, t := range ws.Tabs {
			for _, pid := range t.Layout.PaneIDs() {
				if snap := in.Panes[pid]; snap != nil && snap.Status.Key != "" {
					counts[snap.Status.Key]++
				}
			}
		}
	}
	order := []struct {
		key, g string
		c      color.Color
	}{
		{"idle", "○", f.Palette.Dim}, {"done", "●", f.Palette.Green}, {"working", workingRune(in.Spin), f.Palette.Yellow}, {"blocked", "▲", Peach},
	}
	for _, o := range order {
		if n := counts[o.key]; n > 0 {
			txt := fmt.Sprintf("%s %d ", o.g, n)
			right -= len([]rune(txt))
			f.Text(right, y, txt, uv.Style{Fg: o.c, Bg: f.Palette.Surface}, s.Cols-1)
		}
	}
}

func (out *Output) recordPaneViewport(pid int, inner layout.Rect, view PaneViewport) {
	if view.Cols <= 0 || view.Rows <= 0 {
		return
	}
	if out.PaneViewports == nil {
		out.PaneViewports = make(map[int]PaneViewport)
	}
	view.Inner = inner
	out.PaneViewports[pid] = view
}
