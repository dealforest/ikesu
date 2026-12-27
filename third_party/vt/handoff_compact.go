package vt

import (
	"encoding/binary"
	"errors"
	"fmt"
	"image/color"
	"math"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
)

// CompactHandoffVersion identifies the binary encoding used in
// screenTransfer.CompactHistory. Importers announce this version in
// handoffIdentity so senders fall back to legacy gob History on mismatch.
const CompactHandoffVersion = 1

var compactHistoryMagic = [4]byte{'I', 'K', 'S', 'B'}

const (
	rowTagEmpty byte = iota
	rowTagPacked
	rowTagStyled
	rowTagCells
)

const (
	colorTagNil byte = iota
	colorTagBasic
	colorTagIndexed
	colorTagTrue
	colorTagRGB
	colorTagRGBA
	colorTagNRGBA
	colorTagRGBA64
	colorTagNRGBA64
	colorTagGray
	colorTagGray16
)

const (
	cellFlagZero    byte = 1 << 0
	cellFlagContent byte = 1 << 1
	cellFlagStyle   byte = 1 << 2
)

const (
	// Hard caps for untrusted/corrupted wire headers and total decode memory.
	maxCompactHistoryLimit   = 1_000_000
	maxCompactRowCols        = 1 << 20
	maxCompactPaletteEntries = 1 << 16
	maxCompactTotalCells     = 2_000_000
)

// errCompactHistoryUnsupported signals that a scrollback row cannot be
// represented in CompactHistory (for example, an out-of-range cell width).
// The caller falls back to legacy gob History for that screen only.
var errCompactHistoryUnsupported = errors.New("scrollback row unsupported in compact history")

type paletteEntry struct {
	style uv.Style
	link  uv.Link
}

type appearanceEncoder struct {
	entries []paletteEntry
	index   map[appearanceKey]int
}

func (p *appearanceEncoder) intern(style uv.Style, link uv.Link) (int, error) {
	// Validate color types up front so unknown color.Color implementations fail closed
	// just like gob.Encode.
	if err := validateColor(style.Fg); err != nil {
		return 0, err
	}
	if err := validateColor(style.Bg); err != nil {
		return 0, err
	}
	if err := validateColor(style.UnderlineColor); err != nil {
		return 0, err
	}
	ss := savedStyle{style: style, link: link}
	key := savedAppearanceKey(&ss)
	if p.index != nil {
		if idx, ok := p.index[key]; ok {
			return idx, nil
		}
	} else {
		p.index = make(map[appearanceKey]int, 32)
	}
	if len(p.entries) >= maxCompactPaletteEntries {
		return 0, errCompactHistoryUnsupported
	}
	idx := len(p.entries)
	p.entries = append(p.entries, paletteEntry{style: style, link: link})
	p.index[key] = idx
	return idx, nil
}

func validateColor(c color.Color) error {
	switch c.(type) {
	case nil, ansi.BasicColor, ansi.IndexedColor, ansi.TrueColor, ansi.RGBColor,
		color.RGBA, color.NRGBA, color.RGBA64, color.NRGBA64, color.Gray, color.Gray16:
		return nil
	default:
		return fmt.Errorf("unsupported terminal handoff color type %T", c)
	}
}

func appendColor(dst []byte, c color.Color) ([]byte, error) {
	switch v := c.(type) {
	case nil:
		return append(dst, colorTagNil), nil
	case ansi.BasicColor:
		return append(dst, colorTagBasic, byte(v)), nil
	case ansi.IndexedColor:
		return append(dst, colorTagIndexed, byte(v)), nil
	case ansi.TrueColor:
		dst = append(dst, colorTagTrue)
		return binary.BigEndian.AppendUint32(dst, uint32(v)), nil
	case ansi.RGBColor:
		return append(dst, colorTagRGB, v.R, v.G, v.B), nil
	case color.RGBA:
		return append(dst, colorTagRGBA, v.R, v.G, v.B, v.A), nil
	case color.NRGBA:
		return append(dst, colorTagNRGBA, v.R, v.G, v.B, v.A), nil
	case color.RGBA64:
		dst = append(dst, colorTagRGBA64)
		dst = binary.BigEndian.AppendUint16(dst, v.R)
		dst = binary.BigEndian.AppendUint16(dst, v.G)
		dst = binary.BigEndian.AppendUint16(dst, v.B)
		return binary.BigEndian.AppendUint16(dst, v.A), nil
	case color.NRGBA64:
		dst = append(dst, colorTagNRGBA64)
		dst = binary.BigEndian.AppendUint16(dst, v.R)
		dst = binary.BigEndian.AppendUint16(dst, v.G)
		dst = binary.BigEndian.AppendUint16(dst, v.B)
		return binary.BigEndian.AppendUint16(dst, v.A), nil
	case color.Gray:
		return append(dst, colorTagGray, v.Y), nil
	case color.Gray16:
		dst = append(dst, colorTagGray16)
		return binary.BigEndian.AppendUint16(dst, v.Y), nil
	default:
		return nil, fmt.Errorf("unsupported terminal handoff color type %T", c)
	}
}

func estimateCompactRowsBytes(sb *Scrollback) int {
	est := sb.indexedLen() * 32
	for i := 0; i < sb.count; i++ {
		idx := sb.wrap(sb.start + i)
		switch {
		case len(sb.packed) > idx && sb.packed[idx] != nil:
			est += len(sb.packed[idx]) + 4
		case len(sb.styled) > idx && sb.styled[idx] != nil:
			sr := sb.styled[idx]
			est += len(sr.text) + len(sr.glyphs) + len(sr.runs)*4 + 8
		case len(sb.lines[idx]) > 0:
			est += len(sb.lines[idx])*8 + 4
		default:
			est++
		}
	}
	return est
}

func encodeCompactHistory(sb *Scrollback) ([]byte, error) {
	if sb == nil || sb.Len() == 0 {
		return nil, nil
	}
	if !sb.byteLimited && sb.maxLines > maxCompactHistoryLimit {
		return nil, errCompactHistoryUnsupported
	}
	total := sb.Len()
	indexed := sb.indexedLen()
	var pal appearanceEncoder
	rowsBuf := make([]byte, 0, estimateCompactRowsBytes(sb))
	var scratch uv.Line
	var plainScratch []byte
	var styledReuse *styledRow
	encodedCells := 0

	checkCols := func(cols int) error {
		if cols > maxCompactRowCols {
			return errCompactHistoryUnsupported
		}
		if !sb.byteLimited {
			encodedCells += cols
			if encodedCells > maxCompactTotalCells {
				return errCompactHistoryUnsupported
			}
		}
		return nil
	}

	encodeLine := func(line uv.Line) error {
		// Trim trailing blanks exactly like Scrollback.Push so indexed or uncompacted
		// rows produce identical results to the legacy Push path.
		lastNonEmpty := -1
		for i := len(line) - 1; i >= 0; i-- {
			if !blankCell(&line[i]) {
				lastNonEmpty = i
				break
			}
		}
		end := lastNonEmpty + 1
		if lastNonEmpty >= 0 {
			end = min(lastNonEmpty+max(line[lastNonEmpty].Width, 1), len(line))
		}
		line = line[:end]
		if len(line) == 0 {
			rowsBuf = append(rowsBuf, rowTagEmpty)
			return nil
		}
		if err := checkCols(len(line)); err != nil {
			return err
		}
		if cap(plainScratch) < len(line) {
			plainScratch = make([]byte, len(line))
		} else {
			plainScratch = plainScratch[:len(line)]
		}
		if packPlainRow(line, plainScratch) {
			rowsBuf = append(rowsBuf, rowTagPacked)
			rowsBuf = binary.AppendUvarint(rowsBuf, uint64(len(plainScratch)))
			rowsBuf = append(rowsBuf, plainScratch...)
			return nil
		}
		if sr := packStyled(line, styledReuse); sr != nil {
			styledReuse = sr
			return encodeStyledRow(&rowsBuf, &pal, sr)
		}
		return encodeExpandedRow(&rowsBuf, &pal, line)
	}

	for i := 0; i < indexed; i++ {
		scratch = sb.indexed.lineInto(i, scratch)
		if err := encodeLine(scratch); err != nil {
			return nil, err
		}
	}
	for i := 0; i < sb.count; i++ {
		idx := sb.wrap(sb.start + i)
		if len(sb.packed) > idx && sb.packed[idx] != nil {
			text := sb.packed[idx]
			if len(text) == 0 {
				rowsBuf = append(rowsBuf, rowTagEmpty)
				continue
			}
			if err := checkCols(len(text)); err != nil {
				return nil, err
			}
			rowsBuf = append(rowsBuf, rowTagPacked)
			rowsBuf = binary.AppendUvarint(rowsBuf, uint64(len(text)))
			rowsBuf = append(rowsBuf, text...)
			continue
		}
		if len(sb.styled) > idx && sb.styled[idx] != nil {
			if err := checkCols(len(sb.styled[idx].glyphs)); err != nil {
				return nil, err
			}
			if err := encodeStyledRow(&rowsBuf, &pal, sb.styled[idx]); err != nil {
				return nil, err
			}
			continue
		}
		line := sb.lines[idx]
		if len(line) == 0 {
			rowsBuf = append(rowsBuf, rowTagEmpty)
			continue
		}
		if err := encodeLine(line); err != nil {
			return nil, err
		}
	}

	out := make([]byte, 0, 32+len(pal.entries)*32+len(rowsBuf))
	out = append(out, compactHistoryMagic[:]...)
	out = append(out, CompactHandoffVersion)
	out = binary.AppendUvarint(out, uint64(total))
	out = binary.AppendUvarint(out, uint64(len(pal.entries)))
	for _, entry := range pal.entries {
		out = append(out, entry.style.Attrs, byte(entry.style.Underline))
		var err error
		if out, err = appendColor(out, entry.style.Fg); err != nil {
			return nil, err
		}
		if out, err = appendColor(out, entry.style.Bg); err != nil {
			return nil, err
		}
		if out, err = appendColor(out, entry.style.UnderlineColor); err != nil {
			return nil, err
		}
		out = binary.AppendUvarint(out, uint64(len(entry.link.URL)))
		out = append(out, entry.link.URL...)
		out = binary.AppendUvarint(out, uint64(len(entry.link.Params)))
		out = append(out, entry.link.Params...)
	}
	out = append(out, rowsBuf...)
	return out, nil
}

func encodeStyledRow(dst *[]byte, pal *appearanceEncoder, sr *styledRow) error {
	if len(sr.glyphs) == 0 {
		*dst = append(*dst, rowTagEmpty)
		return nil
	}
	b := *dst
	b = append(b, rowTagStyled)
	b = binary.AppendUvarint(b, uint64(len(sr.glyphs)))
	b = binary.AppendUvarint(b, uint64(len(sr.text)))
	b = append(b, sr.text...)
	prevEnd := 0
	for _, g := range sr.glyphs {
		end := g.end()
		delta := uint64(end - prevEnd)
		prevEnd = end
		v := (delta << 3) | (uint64(g.width()) << 1)
		if g.zero() {
			v |= 1
		}
		if v < 0x80 {
			b = append(b, byte(v))
		} else {
			b = binary.AppendUvarint(b, v)
		}
	}
	b = binary.AppendUvarint(b, uint64(len(sr.runs)))
	for _, run := range sr.runs {
		st := sr.styles[run.style]
		idx, err := pal.intern(st.style, st.link)
		if err != nil {
			return err
		}
		b = binary.AppendUvarint(b, uint64(run.end))
		b = binary.AppendUvarint(b, uint64(idx))
	}
	*dst = b
	return nil
}

func encodeExpandedRow(dst *[]byte, pal *appearanceEncoder, line uv.Line) error {
	if len(line) == 0 {
		*dst = append(*dst, rowTagEmpty)
		return nil
	}
	b := *dst
	b = append(b, rowTagCells)
	b = binary.AppendUvarint(b, uint64(len(line)))
	for i := range line {
		c := &line[i]
		if c.Width == 0 && c.Content == "" && blankCell(c) {
			b = append(b, cellFlagZero)
			continue
		}
		var flags byte
		if c.Content != "" {
			flags |= cellFlagContent
		}
		hasStyle := int(c.Style.Attrs)|int(c.Style.Underline)|len(c.Link.URL)|len(c.Link.Params) != 0 ||
			c.Style.Fg != nil || c.Style.Bg != nil || c.Style.UnderlineColor != nil
		var palIdx int
		if hasStyle {
			var err error
			palIdx, err = pal.intern(c.Style, c.Link)
			if err != nil {
				return err
			}
			flags |= cellFlagStyle
		}
		if c.Width < 0 || c.Width > glyphWidthMask {
			return errCompactHistoryUnsupported
		}
		b = append(b, flags, byte(c.Width))
		if flags&cellFlagContent != 0 {
			b = binary.AppendUvarint(b, uint64(len(c.Content)))
			b = append(b, c.Content...)
		}
		if flags&cellFlagStyle != 0 {
			b = binary.AppendUvarint(b, uint64(palIdx))
		}
	}
	*dst = b
	return nil
}

type compactReader struct {
	data []byte
	pos  int
}

func (r *compactReader) remaining() int { return len(r.data) - r.pos }

func (r *compactReader) readByte() (byte, error) {
	if r.pos >= len(r.data) {
		return 0, errors.New("truncated compact terminal history")
	}
	b := r.data[r.pos]
	r.pos++
	return b, nil
}

func (r *compactReader) readBytes(n int) ([]byte, error) {
	if n < 0 || n > r.remaining() {
		return nil, errors.New("truncated compact terminal history")
	}
	out := r.data[r.pos : r.pos+n]
	r.pos += n
	return out, nil
}

func (r *compactReader) readUvarint() (uint64, error) {
	v, n := binary.Uvarint(r.data[r.pos:])
	if n <= 0 {
		return 0, errors.New("invalid varint in compact terminal history")
	}
	r.pos += n
	return v, nil
}

func (r *compactReader) readIntBounded(limit int) (int, error) {
	if limit < 0 {
		return 0, errors.New("count exceeds bounds in compact terminal history")
	}
	v, err := r.readUvarint()
	if err != nil {
		return 0, err
	}
	if v > uint64(limit) {
		return 0, errors.New("count exceeds bounds in compact terminal history")
	}
	return int(v), nil
}

func (r *compactReader) readColor() (color.Color, error) {
	tag, err := r.readByte()
	if err != nil {
		return nil, err
	}
	switch tag {
	case colorTagNil:
		return nil, nil
	case colorTagBasic:
		b, err := r.readByte()
		return ansi.BasicColor(b), err
	case colorTagIndexed:
		b, err := r.readByte()
		return ansi.IndexedColor(b), err
	case colorTagTrue:
		b, err := r.readBytes(4)
		if err != nil {
			return nil, err
		}
		return ansi.TrueColor(binary.BigEndian.Uint32(b)), nil
	case colorTagRGB:
		b, err := r.readBytes(3)
		if err != nil {
			return nil, err
		}
		return ansi.RGBColor{R: b[0], G: b[1], B: b[2]}, nil
	case colorTagRGBA:
		b, err := r.readBytes(4)
		if err != nil {
			return nil, err
		}
		return color.RGBA{R: b[0], G: b[1], B: b[2], A: b[3]}, nil
	case colorTagNRGBA:
		b, err := r.readBytes(4)
		if err != nil {
			return nil, err
		}
		return color.NRGBA{R: b[0], G: b[1], B: b[2], A: b[3]}, nil
	case colorTagRGBA64:
		b, err := r.readBytes(8)
		if err != nil {
			return nil, err
		}
		return color.RGBA64{
			R: binary.BigEndian.Uint16(b[0:2]),
			G: binary.BigEndian.Uint16(b[2:4]),
			B: binary.BigEndian.Uint16(b[4:6]),
			A: binary.BigEndian.Uint16(b[6:8]),
		}, nil
	case colorTagNRGBA64:
		b, err := r.readBytes(8)
		if err != nil {
			return nil, err
		}
		return color.NRGBA64{
			R: binary.BigEndian.Uint16(b[0:2]),
			G: binary.BigEndian.Uint16(b[2:4]),
			B: binary.BigEndian.Uint16(b[4:6]),
			A: binary.BigEndian.Uint16(b[6:8]),
		}, nil
	case colorTagGray:
		b, err := r.readByte()
		return color.Gray{Y: b}, err
	case colorTagGray16:
		b, err := r.readBytes(2)
		if err != nil {
			return nil, err
		}
		return color.Gray16{Y: binary.BigEndian.Uint16(b)}, nil
	default:
		return nil, fmt.Errorf("unknown color tag %d in compact terminal history", tag)
	}
}

func decodeCompactHistory(data []byte, historyLimit int, byteLimited bool, byteLimit int) (*Scrollback, error) {
	if historyLimit < 0 {
		return nil, errors.New("negative history limit in compact terminal history")
	}
	if byteLimited && byteLimit < 0 {
		return nil, errors.New("negative byte limit in compact terminal history")
	}
	if !byteLimited && historyLimit > maxCompactHistoryLimit {
		return nil, errors.New("history limit exceeds bounds in compact terminal history")
	}
	r := compactReader{data: data}
	magic, err := r.readBytes(4)
	if err != nil || magic[0] != compactHistoryMagic[0] || magic[1] != compactHistoryMagic[1] ||
		magic[2] != compactHistoryMagic[2] || magic[3] != compactHistoryMagic[3] {
		return nil, errors.New("invalid compact terminal history header")
	}
	ver, err := r.readByte()
	if err != nil {
		return nil, err
	}
	if ver != CompactHandoffVersion {
		return nil, fmt.Errorf("unsupported compact terminal history version %d", ver)
	}
	effectiveLimit := historyLimit
	if effectiveLimit == 0 {
		effectiveLimit = DefaultScrollbackSize
	}
	maxAllowedRows := effectiveLimit
	maxCols := min((math.MaxInt-scrollbackRowBytes)/scrollbackCellBytes, maxCompactRowCols)
	if byteLimited {
		maxAllowedRows = max(1, byteLimit/scrollbackRowBytes)
		if byteLimit < scrollbackRowBytes {
			maxAllowedRows = 0
			maxCols = 0
		} else {
			maxCols = min(maxCols, (byteLimit-scrollbackRowBytes)/scrollbackCellBytes)
		}
	}
	// Each row takes at least 1 byte and each palette entry takes at least 7 bytes.
	rowCount, err := r.readIntBounded(min(r.remaining(), maxAllowedRows))
	if err != nil {
		return nil, err
	}
	maxPalette := min(r.remaining()/7, maxCompactPaletteEntries)
	if rowCount == 0 {
		maxPalette = 0
	} else if byteLimited {
		maxCells := max(0, byteLimit/scrollbackCellBytes)
		maxPalette = min(maxPalette, maxCells)
	}
	paletteCount, err := r.readIntBounded(maxPalette)
	if err != nil {
		return nil, err
	}

	palette := make([]paletteEntry, paletteCount)
	for i := range paletteCount {
		attrs, err := r.readByte()
		if err != nil {
			return nil, err
		}
		ul, err := r.readByte()
		if err != nil {
			return nil, err
		}
		fg, err := r.readColor()
		if err != nil {
			return nil, err
		}
		bg, err := r.readColor()
		if err != nil {
			return nil, err
		}
		ulc, err := r.readColor()
		if err != nil {
			return nil, err
		}
		urlLen, err := r.readIntBounded(r.remaining())
		if err != nil {
			return nil, err
		}
		urlBytes, err := r.readBytes(urlLen)
		if err != nil {
			return nil, err
		}
		paramsLen, err := r.readIntBounded(r.remaining())
		if err != nil {
			return nil, err
		}
		paramsBytes, err := r.readBytes(paramsLen)
		if err != nil {
			return nil, err
		}
		palette[i] = paletteEntry{
			style: uv.Style{
				Fg:             fg,
				Bg:             bg,
				UnderlineColor: ulc,
				Underline:      uv.Underline(ul),
				Attrs:          attrs,
			},
			link: uv.Link{
				URL:    string(urlBytes),
				Params: string(paramsBytes),
			},
		}
	}

	ring := effectiveLimit
	if byteLimited {
		ring = max(1, min(maxAllowedRows, min(effectiveLimit, rowCount)))
	}
	sb := NewScrollback(ring)
	if byteLimited {
		sb.SetMaxBytes(byteLimit)
	}

	decodedCells := 0
	reserveRowBudget := func(cols int) error {
		if byteLimited {
			cost := scrollbackRowBytes + cols*scrollbackCellBytes
			if sb.bytes+cost > sb.maxBytes || sb.Len() >= sb.maxLines {
				return errors.New("compact terminal history exceeds byte budget")
			}
			return nil
		}
		if cols > maxCompactTotalCells-decodedCells {
			return errors.New("compact terminal history exceeds total cell limit")
		}
		decodedCells += cols
		return nil
	}

	for range rowCount {
		tag, err := r.readByte()
		if err != nil {
			return nil, err
		}
		switch tag {
		case rowTagEmpty:
			if err := reserveRowBudget(0); err != nil {
				return nil, err
			}
			sb.appendDecodedRow(nil, nil, nil, 0)
		case rowTagPacked:
			n, err := r.readIntBounded(min(r.remaining(), maxCols))
			if err != nil {
				return nil, err
			}
			if err := reserveRowBudget(n); err != nil {
				return nil, err
			}
			raw, err := r.readBytes(n)
			if err != nil {
				return nil, err
			}
			for _, b := range raw {
				if b >= 128 {
					return nil, errors.New("non-ASCII byte in packed compact terminal row")
				}
			}
			if byteLimited {
				text := make([]byte, n)
				copy(text, raw)
				sb.appendDecodedRow(nil, text, nil, n)
			} else {
				sb.appendDecodedRow(unpackRow(raw), nil, nil, n)
			}
		case rowTagStyled:
			glyphCount, err := r.readIntBounded(min(r.remaining(), maxCols))
			if err != nil {
				return nil, err
			}
			if glyphCount == 0 {
				return nil, errors.New("empty styled row in compact terminal history")
			}
			if err := reserveRowBudget(glyphCount); err != nil {
				return nil, err
			}
			textLen, err := r.readIntBounded(min(r.remaining(), glyphEndMask))
			if err != nil {
				return nil, err
			}
			textBytes, err := r.readBytes(textLen)
			if err != nil {
				return nil, err
			}
			if r.remaining() < glyphCount {
				return nil, errors.New("truncated compact terminal history")
			}
			glyphs := make([]savedGlyph, glyphCount)
			prevEnd := 0
			for i := range glyphCount {
				var v uint64
				if r.pos >= len(r.data) {
					return nil, errors.New("truncated compact terminal history")
				}
				if b := r.data[r.pos]; b < 0x80 {
					v = uint64(b)
					r.pos++
				} else {
					v, err = r.readUvarint()
					if err != nil {
						return nil, err
					}
				}
				zero := v&1 != 0
				width := int((v >> 1) & glyphWidthMask)
				delta := v >> 3
				if delta > uint64(textLen-prevEnd) {
					return nil, errors.New("invalid glyph offset in compact terminal history")
				}
				if zero && (delta != 0 || width != 0) {
					return nil, errors.New("invalid zero glyph in compact terminal history")
				}
				end := prevEnd + int(delta)
				glyphs[i] = makeSavedGlyph(end, width, zero)
				prevEnd = end
			}
			if prevEnd != textLen {
				return nil, errors.New("trailing unreferenced text in styled row")
			}
			runCount, err := r.readIntBounded(min(glyphCount, r.remaining()/2))
			if err != nil {
				return nil, err
			}
			if runCount == 0 {
				return nil, errors.New("empty run list in compact terminal history")
			}
			runs := make([]savedRun, runCount)
			localStyles := make([]savedStyle, 0, min(runCount, 8))
			localMap := make(map[int]int, min(runCount, 8))
			prevRunEnd := 0
			for i := range runCount {
				runEnd, err := r.readIntBounded(glyphCount)
				if err != nil {
					return nil, err
				}
				if runEnd <= prevRunEnd {
					return nil, errors.New("non-increasing run end in compact terminal history")
				}
				palIdx, err := r.readIntBounded(paletteCount - 1)
				if err != nil {
					return nil, err
				}
				localIdx, ok := localMap[palIdx]
				if !ok {
					localIdx = len(localStyles)
					localMap[palIdx] = localIdx
					entry := palette[palIdx]
					localStyles = append(localStyles, savedStyle{style: entry.style, link: entry.link})
				}
				runs[i] = savedRun{end: runEnd, style: localIdx}
				prevRunEnd = runEnd
			}
			if prevRunEnd != glyphCount {
				return nil, errors.New("runs do not cover full styled row in compact terminal history")
			}
			sr := &styledRow{
				glyphs: glyphs,
				runs:   runs,
				styles: localStyles,
				text:   string(textBytes),
			}
			if byteLimited {
				sb.appendDecodedRow(nil, nil, sr, glyphCount)
			} else {
				sb.appendDecodedRow(sr.line(), nil, nil, glyphCount)
			}
		case rowTagCells:
			cellCount, err := r.readIntBounded(min(r.remaining(), maxCols))
			if err != nil {
				return nil, err
			}
			if cellCount == 0 {
				return nil, errors.New("empty cell row in compact terminal history")
			}
			if err := reserveRowBudget(cellCount); err != nil {
				return nil, err
			}
			line := make(uv.Line, cellCount)
			for i := range cellCount {
				flags, err := r.readByte()
				if err != nil {
					return nil, err
				}
				if flags&^(cellFlagZero|cellFlagContent|cellFlagStyle) != 0 {
					return nil, errors.New("unknown cell flags in compact terminal history")
				}
				if flags&cellFlagZero != 0 {
					if flags != cellFlagZero {
						return nil, errors.New("invalid zero cell flags in compact terminal history")
					}
					continue
				}
				w, err := r.readByte()
				if err != nil {
					return nil, err
				}
				if w > glyphWidthMask {
					return nil, errors.New("invalid cell width in compact terminal history")
				}
				var content string
				if flags&cellFlagContent != 0 {
					cLen, err := r.readIntBounded(r.remaining())
					if err != nil {
						return nil, err
					}
					cBytes, err := r.readBytes(cLen)
					if err != nil {
						return nil, err
					}
					content = string(cBytes)
				}
				var st uv.Style
				var lk uv.Link
				if flags&cellFlagStyle != 0 {
					palIdx, err := r.readIntBounded(paletteCount - 1)
					if err != nil {
						return nil, err
					}
					entry := palette[palIdx]
					st, lk = entry.style, entry.link
				}
				line[i] = uv.Cell{Content: content, Width: int(w), Style: st, Link: lk}
			}
			sb.appendDecodedRow(line, nil, nil, cellCount)
		default:
			return nil, fmt.Errorf("unknown row tag %d in compact terminal history", tag)
		}
	}
	if r.remaining() != 0 {
		return nil, errors.New("trailing bytes in compact terminal history")
	}
	return sb, nil
}

// appendDecodedRow inserts an already-validated row directly into sb without
// re-scanning or re-packing cells, preserving the exact ring and byte-budget
// invariants of Scrollback.Push.
func (s *Scrollback) appendDecodedRow(line uv.Line, packed []byte, styled *styledRow, columns int) {
	if s.byteLimited {
		cost := scrollbackRowBytes + columns*scrollbackCellBytes
		for s.Len() > 0 && (s.bytes+cost > s.maxBytes || s.Len() >= s.maxLines) {
			s.dropOldest()
		}
		if cost > s.maxBytes {
			return
		}
		if s.count == len(s.lines) {
			n := min(s.maxLines, max(1, 2*len(s.lines)))
			rows := make([]uv.Line, n)
			sizes := make([]int, n)
			pks := make([][]byte, n)
			sts := make([]*styledRow, n)
			for i := 0; i < s.count; i++ {
				idx := s.wrap(s.start + i)
				rows[i] = s.lines[idx]
				sizes[i] = s.rowBytes[idx]
				pks[i] = s.packed[idx]
				sts[i] = s.styled[idx]
			}
			s.lines, s.rowBytes, s.packed, s.styled, s.start = rows, sizes, pks, sts, 0
		}
		idx := s.wrap(s.start + s.count)
		switch {
		case packed != nil:
			s.packed[idx], s.lines[idx], s.styled[idx] = packed, nil, nil
		case styled != nil:
			s.styled[idx], s.lines[idx], s.packed[idx] = styled, nil, nil
		default:
			s.lines[idx], s.packed[idx], s.styled[idx] = line, nil, nil
		}
		s.rowBytes[idx] = cost
		s.bytes += cost
		s.count++
		return
	}
	if s.count < s.maxLines {
		s.lines[s.wrap(s.start+s.count)] = line
		s.count++
		return
	}
	idx := s.start
	s.lines[idx] = line
	s.start = s.wrap(s.start + 1)
}
