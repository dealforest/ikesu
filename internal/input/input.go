// Package input frames raw terminal input bytes into events. It buffers
// incomplete escape sequences across reads.
package input

import (
	"bytes"
	"unicode/utf8"

	uv "github.com/charmbracelet/ultraviolet"
)

// IdleFlushMs is how long the framer waits for the tail of a sequence before
// treating buffered bytes as complete input.
const IdleFlushMs = 10

// MouseFlushMs is the observed wait for a split SGR mouse report.
const MouseFlushMs = 150

// EndpointEscapeFlushMs is the observed standalone Escape wait in 0.2.55's client.
const EndpointEscapeFlushMs = 150

// PasteIdleMs is how long a bracketed paste may stall before it is treated
// as complete. A lost CSI 201~ (a dropped connection or a terminal that
// stalled mid-paste) otherwise turns every later key into paste text
// forever. Five seconds is far longer than any gap inside one paste from a
// local or remote terminal, and short enough that typing visibly recovers.
const PasteIdleMs = 5000

// MaxPasteBytes bounds one bracketed paste. The pane writer refuses a write
// larger than this whole (runtime ptyInputLimit), so a larger paste could
// never reach the pane; it is dropped up to its end marker instead of being
// held in memory.
const MaxPasteBytes = 8 << 20

// sgrTailCap bounds how many bytes the orphaned-SGR-tail discards.
const sgrTailCap = 32

// maxPendingInput bounds one incomplete input sequence. The largest
// legitimate one is an OSC 52 clipboard reply: the endpoint protocol caps
// clipboard text at 1 MiB, which is about 1.4 MiB of base64. A sequence that
// outgrows the bound is dropped through its terminator instead of being
// buffered (and rescanned) without limit.
const maxPendingInput = 4 << 20

// Kind classifies decoded input events.
type Kind int

const (
	// KindKey is a key press. Key holds the decoded key.
	KindKey Kind = iota
	// KindMouseClick / KindMouseRelease / KindMouseWheel / KindMouseMotion
	// are mouse events; Mouse holds the decoded struct.
	KindMouseClick
	KindMouseRelease
	KindMouseWheel
	KindMouseMotion
	// KindPaste is bracketed-paste content. Text holds the pasted bytes.
	KindPaste
	// KindFocus / KindBlur come from focus event reporting (1004).
	KindFocus
	KindBlur
	// KindUnknown covers every other sequence. It is never forwarded to a
	// pane; Raw keeps the bytes for diagnostics.
	KindUnknown
	KindTerminalReport
	KindKeyRelease
)

// Event is one framed input event.
type Event struct {
	Kind   Kind
	Raw    []byte
	Key    uv.Key
	Mouse  uv.Mouse
	Text   string
	Report uv.Event
}

// Framer buffers terminal input and emits complete events.
type Framer struct {
	buf []byte
	dec uv.EventDecoder
	// EscapeWaitMs overrides the local Escape wait for an endpoint client.
	EscapeWaitMs int
	// ColorReportPending permits one extra local Escape window for a host reply.
	ColorReportPending bool
	escHeld            bool

	// paste collects bracketed-paste payload bytes until CSI 201~.
	paste    bool
	pasteBuf []byte
	// pasteDropped marks a paste that outgrew MaxPasteBytes; only the tail
	// needed to find the end marker is kept.
	pasteDropped bool

	// scanned is how far the incomplete sequence at the head of buf was
	// already scanned without finding its end, so each Push only scans the
	// new bytes (linear instead of quadratic in the sequence length).
	scanned int
	// discard is the kind of an oversized sequence whose remaining bytes
	// are dropped up to its terminator.
	discard seqKind
}

// seqKind tells how an unbounded sequence ends.
type seqKind int

const (
	seqOther  seqKind = iota
	seqString         // OSC/DCS/SOS/PM/APC: BEL or ESC \
	seqCSI            // parameter bytes then a final byte
	seqSS3            // parameter bytes then a final byte
)

// PendingBytes returns incomplete input for a newly started framer.
func (f *Framer) PendingBytes() []byte {
	var pending []byte
	if f.paste {
		pending = append(pending, "\x1b[200~"...)
		pending = append(pending, f.pasteBuf...)
	}
	return append(pending, f.buf...)
}

// Push feeds freshly read bytes and returns every complete event. When the
// returned Pending is true the caller must arm an idle timer (TimeoutMs)
// and call FlushTimeout if no further input arrives.
func (f *Framer) Push(b []byte) []Event {
	if len(b) == 0 {
		return nil
	}
	f.escHeld = false
	f.buf = append(f.buf, b...)
	return f.drain(false)
}

// FlushTimeout resolves buffered input after TimeoutMs of inactivity.
func (f *Framer) FlushTimeout() []Event {
	if f.paste {
		// The paste stalled for PasteIdleMs: deliver what arrived and read
		// keys again.
		return f.endPaste(nil)
	}
	// An oversized sequence that stalled is over, like any other
	// incomplete sequence at timeout.
	f.discard = seqOther
	if len(f.buf) == 0 {
		return nil
	}
	if isIncompleteSGRMouse(f.buf) {
		f.buf = f.buf[:0]
		return nil
	}
	if len(f.buf) == 1 && f.buf[0] == 0x1b {
		if f.ColorReportPending && !f.escHeld {
			f.escHeld = true
			return nil
		}
		f.escHeld = false
		f.buf = f.buf[:0]
		return []Event{{Kind: KindKey, Raw: []byte{0x1b}, Key: uv.Key{Code: uv.KeyEscape}}}
	}
	return f.drain(true)
}

// TimeoutMs selects the idle wait for the pending sequence.
func (f *Framer) TimeoutMs() int {
	if f.paste {
		return PasteIdleMs
	}
	if f.escHeld {
		return IdleFlushMs
	}
	if isIncompleteSGRMouse(f.buf) {
		return MouseFlushMs
	}
	if len(f.buf) == 1 && f.buf[0] == 0x1b && f.EscapeWaitMs > 0 {
		return f.EscapeWaitMs
	}
	return IdleFlushMs
}

// Pending reports whether buffered bytes await more input or a flush.
func (f *Framer) Pending() bool {
	return len(f.buf) > 0 || f.paste || f.discard != seqOther
}

// Stuck reports part of a character: unlike the rest, no timeout ends it.
func (f *Framer) Stuck() bool { return !f.paste && f.discard == seqOther && incompleteRune(f.buf) }

// drain decodes as many complete events as possible from f.buf. At timeout
// (forced=true) incomplete non-SGR sequences are decoded as-is so unknown
// output drops through KindUnknown rather than stalling forever.
func (f *Framer) drain(forced bool) []Event {
	var out []Event
	for len(f.buf) > 0 {
		if f.discard != seqOther {
			n, done := discardLen(f.buf, f.discard)
			f.buf = f.buf[n:]
			if !done {
				break
			}
			f.discard = seqOther
			continue
		}
		if f.paste {
			n, done := f.collectPaste(f.buf)
			f.buf = f.buf[n:]
			if done {
				out = f.endPaste(out)
				continue
			}
			if len(f.pasteBuf) > MaxPasteBytes {
				// Keep only what may hold the start of a split end marker.
				keep := len("\x1b[201~") - 1
				f.pasteBuf = append(f.pasteBuf[:0], f.pasteBuf[len(f.pasteBuf)-keep:]...)
				f.pasteDropped = true
			}
			break
		}

		// Orphaned SGR tail with the ESC itself lost: "[<35;61;8M". Discard
		// it whole; if incomplete, wait for the terminator (or drop at flush).
		if n, ok := orphanMouseLen(f.buf); n > 0 {
			if !ok {
				if !forced {
					break // wait for 'M'/'m'
				}
				n = len(f.buf)
			}
			f.buf = f.buf[n:]
			continue
		}

		n, complete := seqLen(f.buf, f.scanned)
		if !complete {
			if len(f.buf) > maxPendingInput {
				// Drop the oversized sequence; its tail must not become keys.
				f.discard = pendingKind(f.buf)
				f.buf = f.buf[:0]
				f.scanned = 0
				continue
			}
			if !forced || incompleteRune(f.buf) {
				f.scanned = max(len(f.buf)-1, 0)
				break
			}
			// At timeout, decode what we have; unknowns are dropped.
			n = len(f.buf)
		}
		f.scanned = 0
		raw := f.buf[:n]
		// A minus is not an SGR parameter byte. The terminal decoder can
		// stop at it; consume the complete report so its tail is never text.
		if (bytes.HasPrefix(raw, []byte("\x1b[<")) || bytes.HasPrefix(raw, []byte("\x9b<"))) && bytes.IndexByte(raw, '-') >= 0 {
			f.buf = f.buf[n:]
			continue
		}
		n2, ev := f.dec.Decode(raw)
		if n2 <= 0 || n2 > n {
			n2 = n
		}
		f.buf = f.buf[n2:]
		out = append(out, f.convert(raw[:n2], ev))
	}
	return out
}

// endPaste leaves paste mode, appending the paste unless it was dropped.
func (f *Framer) endPaste(out []Event) []Event {
	if !f.pasteDropped {
		out = append(out, Event{Kind: KindPaste, Text: string(f.pasteBuf)})
	}
	f.pasteBuf = f.pasteBuf[:0]
	f.paste, f.pasteDropped = false, false
	return out
}

// collectPaste consumes bytes until the bracketed-paste terminator CSI 201~.
func (f *Framer) collectPaste(b []byte) (consumed int, done bool) {
	previous := len(f.pasteBuf)
	f.pasteBuf = append(f.pasteBuf, b...)
	start := max(0, previous-len("\x1b[201~")+1)
	i := bytes.Index(f.pasteBuf[start:], []byte("\x1b[201~"))
	if i < 0 {
		return len(b), false
	}
	i += start
	f.pasteBuf = f.pasteBuf[:i]
	return i + len("\x1b[201~") - previous, true
}

func incompleteRune(b []byte) bool {
	if len(b) > 1 && b[0] == 0x1b {
		b = b[1:]
	}
	return len(b) > 0 && b[0] >= 0xc0 && !utf8.FullRune(b)
}

// orphanMouseLen matches an SGR mouse tail whose ESC was lost entirely:
// "[<" + digits/';'/'-' + 'M'/'m'. It returns the byte count to drop and whether
// the terminator was seen. Returns (0,false) for anything else, and once the
// run exceeds sgrTailCap bytes it stops being a mouse tail.
func orphanMouseLen(b []byte) (int, bool) {
	if len(b) < 2 || b[0] != '[' || b[1] != '<' {
		return 0, false
	}
	for i := 2; i < len(b) && i <= 2+sgrTailCap; i++ {
		c := b[i]
		if c == 'M' || c == 'm' {
			return i + 1, true
		}
		if (c < '0' || c > '9') && c != ';' && c != '-' {
			return 0, false
		}
	}
	if len(b) >= 2+sgrTailCap {
		return 0, false
	}
	return len(b), false
}

// isIncompleteSGRMouse reports whether buf looks like a truncated SGR mouse
// report: ESC [ < followed only by digits, ';', or a coordinate's '-'.
func isIncompleteSGRMouse(buf []byte) bool {
	i := 0
	if len(buf) > 0 && buf[0] == 0x9b { // C1 CSI
		i = 1
	} else if len(buf) >= 2 && buf[0] == 0x1b && buf[1] == '[' {
		i = 2
	} else {
		return false
	}
	if i >= len(buf) || buf[i] != '<' || len(buf) > i+1+sgrTailCap {
		// A mouse report is short; a longer run is not one, and checking
		// only the head keeps this constant time per call.
		return false
	}
	for i++; i < len(buf); i++ {
		c := buf[i]
		if c == 'M' || c == 'm' {
			return false // complete
		}
		if (c < '0' || c > '9') && c != ';' && c != '-' {
			return false
		}
	}
	return true
}

// seqLen returns how many bytes the first input sequence occupies and
// whether it is complete. Text (UTF-8 runs) counts as one rune-grapheme.
// A non-zero from is where an earlier scan of the same head stopped: the
// bytes before it hold no terminator, so the body scan resumes there.
func seqLen(b []byte, from int) (int, bool) {
	if len(b) == 0 {
		return 0, false
	}
	switch b[0] {
	case 0x1b: // ESC
		if len(b) == 1 {
			return 0, false // could be a lone ESC or sequence prefix
		}
		return escSeqLen(b, 1, from)
	case 0x9b: // C1 CSI
		return csiLen(b, max(1, from))
	case 0x9d: // C1 OSC
		return strLen(b, max(1, from))
	case 0x90, 0x98, 0x9e, 0x9f: // DCS SOS PM APC
		return strLen(b, max(1, from))
	case 0x8f: // C1 SS3
		return ss3Len(b, max(1, from))
	default:
		if b[0] < 0x80 {
			return 1, true // ASCII control or printable
		}
		if b[0] >= 0x80 && b[0] <= 0x9f {
			return 1, true // stray C1
		}
		// UTF-8 multi-byte
		if !utf8.FullRune(b) && b[0] >= 0xc0 {
			return 0, false // incomplete utf8 sequence
		}
		_, size := utf8.DecodeRune(b)
		return size, true
	}
}

// escSeqLen measures an ESC-introduced sequence. i points past the ESC.
func escSeqLen(b []byte, i, from int) (int, bool) {
	if i >= len(b) {
		return 0, false
	}
	switch b[i] {
	case '[':
		if i+1 < len(b) && b[i+1] == 'M' {
			// Legacy X10 mouse report: CSI M then three raw bytes (button,
			// column, row). Those bytes can be anything, ESC included, so
			// they belong to the report and must never be read as keys.
			if len(b) < i+5 {
				return 0, false
			}
			return i + 5, true
		}
		return csiLen(b, max(i+1, from))
	case ']':
		return strLen(b, max(i+1, from))
	case 'P', '_', '^', 'X':
		return strLen(b, max(i+1, from))
	case 'O':
		return ss3Len(b, max(i+1, from))
	case 0x1b:
		// ESC ESC <sequence> is a meta-prefixed key: terminals that send
		// Option/Alt as ESC report Alt+Right as "\x1b\x1b[C". Measure the
		// inner sequence too, so its tail is never typed into the pane as
		// text. A third ESC ends the pair, which keeps the scan linear.
		if i+1 >= len(b) {
			return 0, false
		}
		if b[i+1] == 0x1b {
			return i + 1, true
		}
		return escSeqLen(b, i+1, from)
	default:
		if !utf8.FullRune(b[i:]) {
			return 0, false
		}
		_, size := utf8.DecodeRune(b[i:])
		return i + size, true
	}
}

// csiLen scans a CSI body (params/intermediates/final) starting at i.
func csiLen(b []byte, i int) (int, bool) {
	for ; i < len(b); i++ {
		c := b[i]
		if c >= 0x40 && c <= 0x7e {
			return i + 1, true
		}
		if c < 0x20 || c > 0x3f {
			// Not a CSI byte; sequence is malformed — emit what we saw.
			return i, true
		}
	}
	return 0, false
}

// strLen scans a string sequence (OSC/DCS/APC/PM/SOS) ending at BEL or ESC ST.
func strLen(b []byte, i int) (int, bool) {
	for ; i < len(b); i++ {
		c := b[i]
		if c == 0x07 {
			return i + 1, true
		}
		if c == 0x1b {
			if i+1 < len(b) {
				if b[i+1] == '\\' {
					return i + 2, true
				}
				return i + 1, true // aborted by a new escape
			}
			return 0, false
		}
	}
	return 0, false
}

// pendingKind classifies the incomplete sequence at the head of b.
func pendingKind(b []byte) seqKind {
	i := 0
	for i < len(b) && b[i] == 0x1b {
		i++
	}
	if i >= len(b) {
		return seqOther
	}
	c := b[i]
	if i == 0 {
		switch c {
		case 0x9b:
			return seqCSI
		case 0x9d, 0x90, 0x98, 0x9e, 0x9f:
			return seqString
		case 0x8f:
			return seqSS3
		}
		return seqOther
	}
	switch c {
	case '[':
		return seqCSI
	case ']', 'P', '_', '^', 'X':
		return seqString
	case 'O':
		return seqSS3
	}
	return seqOther
}

// discardLen measures the rest of a dropped sequence of the given kind,
// ending the same way strLen, csiLen and ss3Len do.
func discardLen(b []byte, kind seqKind) (int, bool) {
	for i, c := range b {
		switch kind {
		case seqString:
			if c == 0x07 {
				return i + 1, true
			}
			if c == 0x1b {
				if i+1 >= len(b) {
					return i, false // keep the ESC until its next byte
				}
				if b[i+1] == '\\' {
					return i + 2, true
				}
				return i + 1, true
			}
		case seqCSI, seqSS3:
			lo := byte(0x20)
			if kind == seqSS3 {
				lo = 0x30
			}
			if c >= 0x40 && c <= 0x7e {
				return i + 1, true
			}
			if c < lo || c > 0x3f {
				return i, true
			}
		case seqOther:
			return 0, true
		}
	}
	return len(b), false
}

// ss3Len scans an SS3 sequence: optional params then a final byte.
func ss3Len(b []byte, i int) (int, bool) {
	for ; i < len(b); i++ {
		c := b[i]
		if c >= 0x40 && c <= 0x7e {
			return i + 1, true
		}
		if c < 0x30 || c > 0x3f {
			return i, true
		}
	}
	return 0, false
}

func (f *Framer) convert(raw []byte, ev uv.Event) Event {
	if _, ok := ev.(uv.BackgroundColorEvent); ok {
		f.ColorReportPending = false
	}
	switch e := ev.(type) {
	case uv.CellSizeEvent, uv.PixelSizeEvent, uv.ModeReportEvent, uv.BackgroundColorEvent, uv.DarkColorSchemeEvent, uv.LightColorSchemeEvent:
		return Event{Kind: KindTerminalReport, Raw: append([]byte(nil), raw...), Report: ev}
	case uv.KeyPressEvent:
		return Event{Kind: KindKey, Raw: append([]byte(nil), raw...), Key: uv.Key(e)}
	case uv.KeyReleaseEvent:
		return Event{Kind: KindKeyRelease, Raw: append([]byte(nil), raw...), Key: uv.Key(e)}
	case uv.MouseClickEvent:
		return Event{Kind: KindMouseClick, Raw: append([]byte(nil), raw...), Mouse: uv.Mouse(e)}
	case uv.MouseReleaseEvent:
		return Event{Kind: KindMouseRelease, Raw: append([]byte(nil), raw...), Mouse: uv.Mouse(e)}
	case uv.MouseWheelEvent:
		return Event{Kind: KindMouseWheel, Raw: append([]byte(nil), raw...), Mouse: uv.Mouse(e)}
	case uv.MouseMotionEvent:
		return Event{Kind: KindMouseMotion, Raw: append([]byte(nil), raw...), Mouse: uv.Mouse(e)}
	case uv.PasteStartEvent:
		f.paste, f.pasteDropped = true, false
		f.pasteBuf = f.pasteBuf[:0]
		return Event{Kind: KindUnknown, Raw: append([]byte(nil), raw...)}
	case uv.PasteEndEvent:
		// Stray end marker without a start; ignore.
		return Event{Kind: KindUnknown, Raw: append([]byte(nil), raw...)}
	case uv.FocusEvent:
		return Event{Kind: KindFocus, Raw: append([]byte(nil), raw...)}
	case uv.BlurEvent:
		return Event{Kind: KindBlur, Raw: append([]byte(nil), raw...)}
	default:
		return Event{Kind: KindUnknown, Raw: append([]byte(nil), raw...)}
	}
}

// CommandHintsOn and CommandHintsOff are what Ikesu.app sends once ⌘ alone
// has been held a moment, and when the hold ends: ikesu then draws the ⌘
// keys in place. An APC string no keyboard sends; it decodes as KindUnknown,
// which no pane receives, so an ikesu that does not know it drops it.
const (
	CommandHintsOn  = "\x1b_ikesu;command-hints=1\x1b\\"
	CommandHintsOff = "\x1b_ikesu;command-hints=0\x1b\\"
)

// CommandHintsRequest reports whether e is that request, and whether it
// starts (true) or ends the hold.
func CommandHintsRequest(e Event) (held, ok bool) {
	if e.Kind != KindUnknown {
		return false, false
	}
	switch string(e.Raw) {
	case CommandHintsOn:
		return true, true
	case CommandHintsOff:
		return false, true
	}
	return false, false
}
