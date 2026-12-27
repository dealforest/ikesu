package vt

import (
	"image/color"
	"io"
	"sync/atomic"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/ultraviolet/screen"
	"github.com/charmbracelet/x/ansi"
	"github.com/charmbracelet/x/ansi/parser"
)

// Logger represents a logger interface.
type Logger interface {
	Printf(format string, v ...any)
}

// Emulator represents a virtual terminal emulator.
type Emulator struct {
	handlers

	// The terminal's indexed 256 colors.
	colors [256]color.Color

	// Both main and alt screens and a pointer to the currently active screen.
	scrs [2]Screen
	scr  *Screen

	// Character sets
	charsets [4]CharSet

	// log is the logger to use.
	logger Logger

	// terminal default colors.
	defaultFg, defaultBg, defaultCur color.Color
	fgColor, bgColor, curColor       color.Color

	// Terminal modes.
	modes ansi.Modes
	// Character paths avoid map lookups; mode changes update these before callbacks.
	autoWrap, originMode, newLineMode bool

	// The last written character.
	lastChar rune // either ansi.Rune or ansi.Grapheme
	// The bytes of a grapheme cluster still being composed. Bytes rather than
	// runes, so the segmenter can read the buffer without a conversion on
	// every character.
	grapheme []byte

	// The ANSI parser to use.
	parser  *ansi.Parser
	partial []byte
	cb      Callbacks

	// The terminal's icon name and title.
	iconName, title string
	// The current reported working directory. This is not validated.
	cwd string

	// tabstop is the list of tab stops.
	tabstops              *uv.TabStops
	cellWidth, cellHeight int

	// I/O pipes.
	pr   *io.PipeReader
	pipe *io.PipeWriter
	// pw receives terminal responses and encoded input. It is the pipe
	// unless SetResponseWriter installed a direct writer.
	pw io.Writer

	// The GL and GR character set identifiers.
	gl, gr  int
	gsingle int // temporarily select GL or GR

	// Indicates if the terminal is closed.
	closed atomic.Bool

	// disableFastPrint forces [Emulator.Write] down the per-byte parser path.
	// Tests use it to diff the batched path against the regular one.
	disableFastPrint bool

	// preserveScrollbackOnED3 prevents CSI 3 J (ED 3) from wiping scrollback
	// when a full-screen TUI agent (e.g. agy/Ink) clears and redraws on Ask or resize.
	preserveScrollbackOnED3 bool

	// atPhantom indicates if the cursor is out of bounds.
	// When true, and a character is written, the cursor is moved to the next line.
	atPhantom bool

	keyboard keyboardTransfer
}

// KbdExplicit reports whether the pane has enabled or pushed kitty mode.
func (e *Emulator) KbdExplicit() bool { return len(e.keyboard.Stack) > 0 || e.keyboard.Flags != 0 }

var _ Terminal = (*Emulator)(nil)

// parserDataSize bounds the payload of one OSC/DCS/APC string. 4 MiB covers
// the largest legitimate payloads (OSC 52 clipboard writes; kitty graphics
// sends at most 4096 bytes per chunk).
const parserDataSize = 4 << 20

// MaxPendingSequence bounds the bytes kept for a sequence that has not ended
// yet. The parser never dispatches more than parserDataSize bytes of data, so
// a longer unterminated sequence keeps only its head: replaying that head
// (handoff) puts a new parser in the same string state with the same
// retained data. The margin covers the introducer and parameters.
const MaxPendingSequence = parserDataSize + 64<<10

// appendPendingSequence appends b to an unterminated sequence, stopping at
// MaxPendingSequence bytes.
func appendPendingSequence(partial, b []byte) []byte {
	room := MaxPendingSequence - len(partial)
	if room <= 0 {
		return partial
	}
	return append(partial, b[:min(room, len(b))]...)
}

// NewEmulator creates a new virtual terminal emulator.
func NewEmulator(w, h int) *Emulator {
	// A screen has at least one cell: every cursor clamp and row lookup
	// assumes a non-empty buffer, and a pane may briefly report zero rows.
	w, h = max(w, 1), max(h, 1)
	t := new(Emulator)
	t.scrs[0] = *NewScreen(w, h)
	t.scr = &t.scrs[0]
	t.scrs[0].cb = &t.cb
	t.scrs[1].cb = &t.cb
	t.parser = ansi.NewParser()
	t.parser.SetParamsSize(parser.MaxParamsSize)
	t.parser.SetDataSize(parserDataSize)
	t.setParserHandler()
	t.pr, t.pipe = io.Pipe()
	t.pw = t.pipe
	t.resetModes()
	t.tabstops = uv.DefaultTabStops(w)
	t.registerDefaultHandlers()

	// Default colors
	t.defaultFg = color.White
	t.defaultBg = color.Black
	t.defaultCur = color.White

	return t
}

// SetLogger sets the terminal's logger.
func (e *Emulator) SetLogger(l Logger) {
	e.logger = l
}

// SetCallbacks sets the terminal's callbacks.
func (e *Emulator) SetCallbacks(cb Callbacks) {
	e.cb = cb
	e.scrs[0].cb = &e.cb
	e.scrs[1].cb = &e.cb
}

// Touched returns the touched lines in the current screen buffer.
func (e *Emulator) Touched() []*uv.LineData {
	return e.scr.Touched()
}

// String returns a string representation of the underlying screen buffer.
func (e *Emulator) String() string {
	s := e.scr.buf.String()
	return uv.TrimSpace(s)
}

// Render renders a snapshot of the terminal screen as a string with styles and
// links encoded as ANSI escape codes.
func (e *Emulator) Render() string {
	return e.scr.buf.Render()
}

var _ uv.Screen = (*Emulator)(nil)

// Bounds returns the bounds of the terminal.
func (e *Emulator) Bounds() uv.Rectangle {
	return e.scr.Bounds()
}

// CellAt returns the current focused screen cell at the given x, y position.
// It returns nil if the cell is out of bounds.
func (e *Emulator) CellAt(x, y int) *uv.Cell {
	return e.scr.CellAt(x, y)
}

// SetCell sets the current focused screen cell at the given x, y position.
func (e *Emulator) SetCell(x, y int, c *uv.Cell) {
	e.scr.SetCell(x, y, c)
}

// WidthMethod returns the width method used by the terminal.
func (e *Emulator) WidthMethod() uv.WidthMethod {
	if e.isModeSet(ansi.ModeUnicodeCore) {
		return ansi.GraphemeWidth
	}
	return ansi.WcWidth
}

// Draw implements the [uv.Drawable] interface.
func (e *Emulator) Draw(scr uv.Screen, area uv.Rectangle) {
	bg := uv.EmptyCell
	bg.Style.Bg = e.BackgroundColor()
	screen.FillArea(scr, &bg, area)
	for y := range e.Touched() {
		if y < 0 || y >= e.Height() {
			continue
		}
		for x := 0; x < e.Width(); {
			w := 1
			cell := e.CellAt(x, y)
			if cell != nil {
				cell = cell.Clone()
				if cell.Width > 1 {
					w = cell.Width
				}
				if cell.Style.Bg == nil && e.bgColor != nil {
					cell.Style.Bg = e.bgColor
				}
				if cell.Style.Fg == nil && e.fgColor != nil {
					cell.Style.Fg = e.fgColor
				}
				scr.SetCell(x+area.Min.X, y+area.Min.Y, cell)
			}
			x += w
		}
	}
}

// Height returns the height of the terminal.
func (e *Emulator) Height() int {
	return e.scr.Height()
}

// Width returns the width of the terminal.
func (e *Emulator) Width() int {
	return e.scr.Width()
}

// CursorPosition returns the terminal's cursor position.
func (e *Emulator) CursorPosition() uv.Position {
	x, y := e.scr.CursorPosition()
	return uv.Pos(x, y)
}

// Resize resizes the terminal.
func (e *Emulator) Resize(width int, height int) {
	width, height = max(width, 1), max(height, 1)
	if e.Width() == width && e.Height() == height {
		if e.isModeSet(ansi.ModeInBandResize) {
			e.reportResize()
		}
		return
	}
	x, y := e.scr.CursorPosition()
	if e.atPhantom {
		if x < width-1 {
			e.atPhantom = false
			x++
		}
	}

	if y < 0 {
		y = 0
	}
	if y >= height {
		y = height - 1
	}
	if x < 0 {
		x = 0
	}
	if x >= width {
		x = width - 1
	}

	previousWidth := e.scrs[0].Width()
	for i := range e.scrs {
		if i == 1 && e.scrs[i].buf == nil {
			if e.cb.Resize != nil {
				e.cb.Resize(true, previousWidth, height, 0, 0)
			}
			continue
		}
		oldWidth := e.scrs[i].Width()
		var pushed, pulled int
		if i == 0 {
			pushed, pulled = e.scrs[i].resize(width, height)
		} else {
			pushed, pulled = e.scrs[i].resizeWithoutRestore(width, height)
		}
		if e.cb.Resize != nil {
			e.cb.Resize(i == 1, oldWidth, height, pushed, pulled)
		}
	}
	_, y = e.scr.CursorPosition()
	y = min(max(y, 0), height-1)
	e.tabstops = uv.DefaultTabStops(width)

	e.setCursor(x, y)

	if e.isModeSet(ansi.ModeInBandResize) {
		e.reportResize()
	}
}

// Read reads data from the terminal input buffer.
func (e *Emulator) Read(p []byte) (n int, err error) {
	if e.closed.Load() {
		return 0, io.EOF
	}

	return e.pr.Read(p) //nolint:wrapcheck
}

// Close closes the terminal.
func (e *Emulator) Close() error {
	if e.closed.Swap(true) {
		return nil
	}
	return e.pipe.CloseWithError(io.EOF) //nolint:wrapcheck
}

// SetResponseWriter sends terminal responses and encoded input straight to w
// in call order instead of through the pipe read by [Emulator.Read]. w must
// not block: callers write while holding their own locks. Read then reports
// io.EOF.
func (e *Emulator) SetResponseWriter(w io.Writer) {
	e.pw = w
	_ = e.pipe.CloseWithError(io.EOF)
}

// Write writes data to the terminal output buffer.
func (e *Emulator) Write(p []byte) (n int, err error) {
	if e.closed.Load() {
		return 0, io.ErrClosedPipe
	}

	start := -1
	continuing := e.parser.State() != parser.GroundState
	if continuing {
		start = 0
	}
	for i := 0; i < len(p); i++ {
		b := p[i]
		if b-ansi.SP < ansi.DEL-ansi.SP && !e.disableFastPrint && e.canFastPrint() {
			// A run of printable ASCII in ground state all dispatches the
			// same print action, so it can be written as cells in one batch
			// instead of advancing the parser byte by byte.
			j := i + 1
			for j < len(p) && p[j]-ansi.SP < ansi.DEL-ansi.SP {
				j++
			}
			e.printRun(p[i:j])
			i = j - 1
			continue
		}
		if e.parser.State() == parser.GroundState {
			start = i
			continuing = false
		}
		e.parser.Advance(b)
		if state := e.parser.State(); state == parser.GroundState {
			start = -1
		} else if state != parser.Utf8State && len(e.grapheme) > 0 {
			// A sequence ends the cluster where it begins. Its handler runs at
			// its end, and not at all if a character cuts it short.
			e.flushGrapheme()
		}
	}
	if start >= 0 {
		if !continuing {
			e.partial = e.partial[:0]
		}
		e.partial = appendPendingSequence(e.partial, p[start:])
	} else {
		e.partial = e.partial[:0]
	}
	// Flush the last cluster once the whole slice is written. Every
	// sequence handler flushes on its own way in, so a cluster only has to
	// survive until either the next printable character extends it or the
	// write ends.
	//
	// The exception is a cluster that joins whatever character follows it, when
	// the write ends inside that character.
	if len(e.grapheme) > 0 && (e.parser.State() != parser.Utf8State || !e.joinsNextCharacter()) {
		e.flushGrapheme()
	}
	return len(p), nil
}

// canFastPrint reports whether the fast ASCII run path may be used. The run
// bytes are all printable ASCII reaching the parser in ground state, with no
// pending single-shift, no mapped GL charset, no cluster being composed, and
// no left/right margins that change wrapping behavior.
func (e *Emulator) canFastPrint() bool {
	if e.parser.State() != parser.GroundState {
		return false
	}
	if e.gsingle != 0 || e.charsets[e.gl] != nil {
		return false
	}
	if len(e.grapheme) > 1 || (len(e.grapheme) == 1 && !printableASCII(rune(e.grapheme[0]))) {
		return false
	}
	scroll := e.scr.scroll
	return scroll.Min.X == 0 && scroll.Max.X == e.scr.buf.Width()
}

// WriteString writes a string to the terminal output buffer.
func (e *Emulator) WriteString(s string) (n int, err error) {
	return e.Write([]byte(s))
}

// InputPipe returns the terminal's input pipe.
// This can be used to send input to the terminal.
func (e *Emulator) InputPipe() io.Writer {
	return e.pw
}

// Paste pastes text into the terminal.
// If bracketed paste mode is enabled, the text is bracketed with the
// appropriate escape sequences.
func (e *Emulator) Paste(text string) {
	// One write keeps the paste markers and the text together, so a writer
	// that accepts or refuses whole writes never splits a paste.
	if e.isModeSet(ansi.ModeBracketedPaste) {
		text = ansi.BracketedPasteStart + text + ansi.BracketedPasteEnd
	}
	_, _ = io.WriteString(e.pw, text)
}

// SendText sends arbitrary text to the terminal.
func (e *Emulator) SendText(text string) {
	_, _ = io.WriteString(e.pw, text)
}

// SendKeys sends multiple keys to the terminal.
func (e *Emulator) SendKeys(keys ...uv.KeyEvent) {
	for _, k := range keys {
		e.SendKey(k)
	}
}

// ForegroundColor returns the terminal's foreground color. This returns nil if
// the foreground color is not set which means the outer terminal color is
// used.
func (e *Emulator) ForegroundColor() color.Color {
	if e.fgColor == nil {
		return e.defaultFg
	}
	return e.fgColor
}

// SetForegroundColor sets the terminal's foreground color.
func (e *Emulator) SetForegroundColor(c color.Color) {
	if c == nil {
		c = e.defaultFg
	}
	e.fgColor = c
	if e.cb.ForegroundColor != nil {
		e.cb.ForegroundColor(c)
	}
}

// SetDefaultForegroundColor sets the terminal's default foreground color.
func (e *Emulator) SetDefaultForegroundColor(c color.Color) {
	if c == nil {
		c = color.White
	}
	e.defaultFg = c
}

// BackgroundColor returns the terminal's background color. This returns nil if
// the background color is not set which means the outer terminal color is
// used.
func (e *Emulator) BackgroundColor() color.Color {
	if e.bgColor == nil {
		return e.defaultBg
	}
	return e.bgColor
}

// SetBackgroundColor sets the terminal's background color.
func (e *Emulator) SetBackgroundColor(c color.Color) {
	if c == nil {
		c = e.defaultBg
	}
	e.bgColor = c
	if e.cb.BackgroundColor != nil {
		e.cb.BackgroundColor(c)
	}
}

// SetDefaultBackgroundColor sets the terminal's default background color.
func (e *Emulator) SetDefaultBackgroundColor(c color.Color) {
	if c == nil {
		c = color.Black
	}
	e.defaultBg = c
}

// CursorColor returns the terminal's cursor color. This returns nil if the
// cursor color is not set which means the outer terminal color is used.
func (e *Emulator) CursorColor() color.Color {
	if e.curColor == nil {
		return e.defaultCur
	}
	return e.curColor
}

// SetCursorColor sets the terminal's cursor color.
func (e *Emulator) SetCursorColor(c color.Color) {
	if c == nil {
		c = e.defaultCur
	}
	e.curColor = c
	if e.cb.CursorColor != nil {
		e.cb.CursorColor(c)
	}
}

// SetDefaultCursorColor sets the terminal's default cursor color.
func (e *Emulator) SetDefaultCursorColor(c color.Color) {
	if c == nil {
		c = color.White
	}
	e.defaultCur = c
}

// IndexedColor returns a terminal's indexed color. An indexed color is a color
// between 0 and 255.
func (e *Emulator) IndexedColor(i int) color.Color {
	if i < 0 || i > 255 {
		return nil
	}

	c := e.colors[i]
	if c == nil {
		// Return the default color.
		return ansi.IndexedColor(i)
	}

	return c
}

// SetIndexedColor sets a terminal's indexed color.
// The index must be between 0 and 255.
func (e *Emulator) SetIndexedColor(i int, c color.Color) {
	if i < 0 || i > 255 {
		return
	}

	e.colors[i] = c
}

// resetTabStops resets the terminal tab stops to the default set.
func (e *Emulator) resetTabStops() {
	e.tabstops = uv.DefaultTabStops(e.Width())
}

func (e *Emulator) logf(format string, v ...any) {
	if e.logger != nil {
		e.logger.Printf(format, v...)
	}
}

// Scrollback returns the scrollback buffer for the main screen.
// Returns nil if the terminal is in alternate screen mode, as the alternate
// screen typically doesn't use scrollback.
func (e *Emulator) Scrollback() *Scrollback {
	// Return main screen's scrollback only
	return e.scrs[0].Scrollback()
}

// ScrollbackLen returns the number of lines in the scrollback buffer.
func (e *Emulator) ScrollbackLen() int {
	sb := e.Scrollback()
	if sb == nil {
		return 0
	}
	return sb.Len()
}

// ScrollbackCellAt returns the cell at the given position in the scrollback buffer.
// x is the column, y is the line index (0 = oldest line in scrollback).
// Returns nil if position is out of bounds.
func (e *Emulator) ScrollbackCellAt(x, y int) *uv.Cell {
	sb := e.Scrollback()
	if sb == nil {
		return nil
	}
	return sb.CellAt(x, y)
}

// SetScrollbackSize sets the maximum number of lines in the scrollback buffer.
func (e *Emulator) SetScrollbackSize(maxLines int) {
	e.scrs[0].SetScrollbackSize(maxLines)
}

// ClearScrollback clears the scrollback buffer.
func (e *Emulator) ClearScrollback() {
	sb := e.Scrollback()
	if sb != nil {
		sb.Clear()
	}
}

// SetPreserveScrollbackOnED3 controls whether CSI 3 J (ED 3) preserves scrollback.
func (e *Emulator) SetPreserveScrollbackOnED3(on bool) {
	e.preserveScrollbackOnED3 = on
}

// IsAltScreen returns whether the terminal is in alternate screen mode.
func (e *Emulator) IsAltScreen() bool {
	return e.scr == &e.scrs[1]
}
