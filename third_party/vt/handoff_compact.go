package vt

import (
	"errors"

	uv "github.com/charmbracelet/ultraviolet"
)

// CompactHandoffVersion identifies the gob compact scrollback representation in
// screenTransfer.CompactRows. Importers announce this version in handoffIdentity
// so senders fall back to legacy gob History on mismatch.
const CompactHandoffVersion = 2

const (
	maxCompactHistoryLimit = 1_000_000
	maxCompactRowCols      = 1 << 20
	maxCompactTotalCells   = 2_000_000
)

// errCompactHistoryUnsupported signals that scrollback cannot be represented in
// CompactRows so the caller falls back to legacy gob History for that screen.
var errCompactHistoryUnsupported = errors.New("scrollback unsupported in compact history")

type compactPaletteEntry struct {
	Style uv.Style
	Link  uv.Link
}

type compactRow struct {
	Packed []byte
	Text   string
	Glyphs []uint32
	Ends   []int
	Styles []int
	Cells  uv.Line
}

type compactHistory struct {
	Palette []compactPaletteEntry
	Rows    []compactRow
}

type appearanceEncoder struct {
	entries []compactPaletteEntry
	index   map[appearanceKey]int
}

func (p *appearanceEncoder) intern(style uv.Style, link uv.Link) int {
	ss := savedStyle{style: style, link: link}
	key := savedAppearanceKey(&ss)
	if p.index != nil {
		if idx, ok := p.index[key]; ok {
			return idx
		}
	} else {
		p.index = make(map[appearanceKey]int, 32)
	}
	idx := len(p.entries)
	p.entries = append(p.entries, compactPaletteEntry{Style: style, Link: link})
	p.index[key] = idx
	return idx
}

func encodeCompactHistory(sb *Scrollback) (*compactHistory, error) {
	if sb == nil || sb.Len() == 0 {
		return nil, nil
	}
	if !sb.byteLimited && sb.maxLines > maxCompactHistoryLimit {
		return nil, errCompactHistoryUnsupported
	}
	var pal appearanceEncoder
	rows := make([]compactRow, 0, sb.Len())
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

	appendStyled := func(sr *styledRow) {
		if len(sr.glyphs) == 0 {
			rows = append(rows, compactRow{})
			return
		}
		glyphs := make([]uint32, len(sr.glyphs))
		prevEnd := 0
		for i, g := range sr.glyphs {
			end := g.end()
			v := uint32(end-prevEnd)<<3 | uint32(g.width())<<1
			if g.zero() {
				v |= 1
			}
			glyphs[i] = v
			prevEnd = end
		}
		ends := make([]int, len(sr.runs))
		styles := make([]int, len(sr.runs))
		for i, run := range sr.runs {
			st := sr.styles[run.style]
			ends[i] = run.end
			styles[i] = pal.intern(st.style, st.link)
		}
		rows = append(rows, compactRow{
			Text:   sr.text,
			Glyphs: glyphs,
			Ends:   ends,
			Styles: styles,
		})
	}

	encodeLine := func(line uv.Line) error {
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
			rows = append(rows, compactRow{})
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
			cp := make([]byte, len(plainScratch))
			copy(cp, plainScratch)
			rows = append(rows, compactRow{Packed: cp})
			return nil
		}
		if sr := packStyled(line, styledReuse); sr != nil {
			styledReuse = sr
			appendStyled(sr)
			return nil
		}
		cp := make(uv.Line, len(line))
		copy(cp, line)
		styles := make([]int, len(cp))
		for i := range cp {
			styles[i] = pal.intern(cp[i].Style, cp[i].Link)
			cp[i].Style = uv.Style{}
			cp[i].Link = uv.Link{}
		}
		rows = append(rows, compactRow{Cells: cp, Styles: styles})
		return nil
	}

	for i := 0; i < sb.indexedLen(); i++ {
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
				rows = append(rows, compactRow{})
				continue
			}
			if err := checkCols(len(text)); err != nil {
				return nil, err
			}
			rows = append(rows, compactRow{Packed: text})
			continue
		}
		if len(sb.styled) > idx && sb.styled[idx] != nil {
			if err := checkCols(len(sb.styled[idx].glyphs)); err != nil {
				return nil, err
			}
			appendStyled(sb.styled[idx])
			continue
		}
		line := sb.lines[idx]
		if len(line) == 0 {
			rows = append(rows, compactRow{})
			continue
		}
		if err := encodeLine(line); err != nil {
			return nil, err
		}
	}
	return &compactHistory{Palette: pal.entries, Rows: rows}, nil
}

func decodeCompactHistory(h *compactHistory, historyLimit int, byteLimited bool, byteLimit int) (*Scrollback, error) {
	if historyLimit < 0 || (byteLimited && byteLimit < 0) {
		return nil, errors.New("negative limit in compact terminal history")
	}
	if !byteLimited && historyLimit > maxCompactHistoryLimit {
		return nil, errors.New("history limit exceeds bounds in compact terminal history")
	}
	effectiveLimit := historyLimit
	if effectiveLimit == 0 {
		effectiveLimit = DefaultScrollbackSize
	}
	maxAllowedRows := effectiveLimit
	if byteLimited {
		maxAllowedRows = byteLimit / scrollbackRowBytes
	}
	if len(h.Rows) > maxAllowedRows {
		return nil, errors.New("compact terminal history exceeds row limit")
	}
	ring := effectiveLimit
	if byteLimited {
		ring = max(1, min(maxAllowedRows, min(effectiveLimit, len(h.Rows))))
	}
	sb := NewScrollback(ring)
	if byteLimited {
		sb.SetMaxBytes(byteLimit)
	}

	decodedCells := 0
	reserveRowBudget := func(cols int) error {
		if cols > maxCompactRowCols {
			return errors.New("compact terminal history row exceeds column limit")
		}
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

	for i := range h.Rows {
		row := &h.Rows[i]
		hasPacked := len(row.Packed) > 0
		hasStyled := len(row.Glyphs) > 0 || len(row.Ends) > 0 || row.Text != ""
		hasCells := len(row.Cells) > 0
		kinds := 0
		if hasPacked {
			kinds++
		}
		if hasStyled {
			kinds++
		}
		if hasCells {
			kinds++
		}
		if kinds > 1 {
			return nil, errors.New("conflicting row kinds in compact terminal history")
		}
		switch {
		case kinds == 0:
			if len(row.Styles) > 0 {
				return nil, errors.New("unexpected styles on empty row in compact terminal history")
			}
			if err := reserveRowBudget(0); err != nil {
				return nil, err
			}
			sb.appendDecodedRow(nil, nil, nil, 0)
		case hasPacked:
			if len(row.Styles) > 0 {
				return nil, errors.New("unexpected styles on packed row in compact terminal history")
			}
			if err := reserveRowBudget(len(row.Packed)); err != nil {
				return nil, err
			}
			for _, b := range row.Packed {
				if b >= 128 {
					return nil, errors.New("non-ASCII byte in packed compact terminal row")
				}
			}
			if byteLimited {
				sb.appendDecodedRow(nil, row.Packed, nil, len(row.Packed))
			} else {
				sb.appendDecodedRow(unpackRow(row.Packed), nil, nil, len(row.Packed))
			}
		case hasStyled:
			if len(row.Glyphs) == 0 || len(row.Ends) == 0 || len(row.Ends) != len(row.Styles) {
				return nil, errors.New("invalid styled row in compact terminal history")
			}
			if err := reserveRowBudget(len(row.Glyphs)); err != nil {
				return nil, err
			}
			glyphs := make([]savedGlyph, len(row.Glyphs))
			prevEnd := 0
			for j, raw := range row.Glyphs {
				zero := raw&1 != 0
				width := int((raw >> 1) & glyphWidthMask)
				delta := raw >> 3
				if delta > uint32(len(row.Text)-prevEnd) {
					return nil, errors.New("glyph offset out of range in compact terminal history")
				}
				if zero && (delta != 0 || width != 0) {
					return nil, errors.New("invalid zero glyph in compact terminal history")
				}
				end := prevEnd + int(delta)
				glyphs[j] = makeSavedGlyph(end, width, zero)
				prevEnd = end
			}
			if prevEnd != len(row.Text) {
				return nil, errors.New("trailing unreferenced text in styled row")
			}
			runs := make([]savedRun, len(row.Ends))
			localStyles := make([]savedStyle, 0, min(len(row.Ends), 8))
			localMap := make(map[int]int, min(len(row.Ends), 8))
			prevRunEnd := 0
			for j, runEnd := range row.Ends {
				if runEnd <= prevRunEnd || runEnd > len(glyphs) {
					return nil, errors.New("run end out of range in compact terminal history")
				}
				palIdx := row.Styles[j]
				if palIdx < 0 || palIdx >= len(h.Palette) {
					return nil, errors.New("palette index out of range in compact terminal history")
				}
				localIdx, ok := localMap[palIdx]
				if !ok {
					localIdx = len(localStyles)
					localMap[palIdx] = localIdx
					entry := h.Palette[palIdx]
					localStyles = append(localStyles, savedStyle{style: entry.Style, link: entry.Link})
				}
				runs[j] = savedRun{end: runEnd, style: localIdx}
				prevRunEnd = runEnd
			}
			if prevRunEnd != len(glyphs) {
				return nil, errors.New("runs do not cover styled row in compact terminal history")
			}
			sr := &styledRow{glyphs: glyphs, runs: runs, styles: localStyles, text: row.Text}
			if byteLimited {
				sb.appendDecodedRow(nil, nil, sr, len(glyphs))
			} else {
				sb.appendDecodedRow(sr.line(), nil, nil, len(glyphs))
			}
		default:
			if len(row.Styles) != len(row.Cells) {
				return nil, errors.New("cell styles length mismatch in compact terminal history")
			}
			if err := reserveRowBudget(len(row.Cells)); err != nil {
				return nil, err
			}
			for j, palIdx := range row.Styles {
				if palIdx < 0 || palIdx >= len(h.Palette) {
					return nil, errors.New("palette index out of range in compact terminal history")
				}
				entry := h.Palette[palIdx]
				row.Cells[j].Style = entry.Style
				row.Cells[j].Link = entry.Link
			}
			sb.appendDecodedRow(row.Cells, nil, nil, len(row.Cells))
		}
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
