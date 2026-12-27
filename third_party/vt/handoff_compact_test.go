package vt

import (
	"bytes"
	"encoding/binary"
	"encoding/gob"
	"fmt"
	"image/color"
	"reflect"
	"strings"
	"testing"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
)

type unknownTestColor struct{}

func (unknownTestColor) RGBA() (r, g, b, a uint32) { return 0, 0, 0, 0 }

func equalScrollbackLines(a, b []uv.Line) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if len(a[i]) == 0 && len(b[i]) == 0 {
			continue
		}
		if !reflect.DeepEqual(a[i], b[i]) {
			return false
		}
	}
	return true
}

func TestCompactHandoffEquivalenceWithLegacyGob(t *testing.T) {
	t.Parallel()
	for _, byteLimited := range []bool{true, false} {
		for _, partial := range []string{"", "\x1b[2;", "\x1b]2;before", "\xe7\x8c"} {
			name := fmt.Sprintf("byteLimited=%v/partial=%x", byteLimited, partial)
			t.Run(name, func(t *testing.T) {
				t.Parallel()
				orig := NewEmulator(60, 8)
				defer orig.Close()
				orig.SetScrollbackSize(500)
				if byteLimited {
					orig.Scrollback().SetMaxBytes(500_000)
				}

				// Mix plain ASCII, empty lines, 256-color, TrueColor, CJK, combining marks,
				// ZWJ emoji, and OSC 8 hyperlinks.
				for i := range 80 {
					switch i % 6 {
					case 0:
						_, _ = orig.WriteString(fmt.Sprintf("plain ascii row %03d value=ok\r\n", i))
					case 1:
						_, _ = orig.WriteString("\r\n")
					case 2:
						_, _ = orig.WriteString(fmt.Sprintf("\x1b[38;5;39;48;5;236m日本語テスト %03d 漢字とカナ\x1b[0m\r\n", i))
					case 3:
						_, _ = orig.WriteString(fmt.Sprintf("\x1b[38;2;220;140;80;4:3mTrueColor\x1b[0m 👨‍👩‍👧‍👦 e\u0301 row=%d\r\n", i))
					case 4:
						_, _ = orig.WriteString(fmt.Sprintf("\x1b]8;id=l%d;https://example.com/%d\x1b\\link-%d\x1b]8;;\x1b\\\r\n", i, i, i))
					default:
						_, _ = orig.WriteString(fmt.Sprintf("\x1b[1;31mERR\x1b[0m \x1b[32mOK\x1b[0m %s\r\n", strings.Repeat("█", 10)))
					}
				}

				// Directly push rows exercising all 10 supported color.Color types and a dense
				// expanded row that packStyled cannot compress smaller than expanded cells.
				allColors := []color.Color{
					nil,
					ansi.BasicColor(3),
					ansi.IndexedColor(200),
					ansi.TrueColor(0x112233),
					ansi.RGBColor{R: 10, G: 20, B: 30},
					color.RGBA{R: 1, G: 2, B: 3, A: 255},
					color.NRGBA{R: 4, G: 5, B: 6, A: 200},
					color.RGBA64{R: 100, G: 200, B: 300, A: 65535},
					color.NRGBA64{R: 400, G: 500, B: 600, A: 50000},
					color.Gray{Y: 128},
					color.Gray16{Y: 32768},
				}
				denseLine := make(uv.Line, len(allColors))
				for idx, c := range allColors {
					denseLine[idx] = uv.Cell{
						Content: "X",
						Width:   1,
						Style: uv.Style{
							Fg:             c,
							Bg:             allColors[(idx+1)%len(allColors)],
							UnderlineColor: allColors[(idx+2)%len(allColors)],
							Underline:      uv.Underline(idx % 5),
							Attrs:          uint8(idx),
						},
						Link: uv.Link{URL: fmt.Sprintf("https://u/%d", idx), Params: fmt.Sprintf("k=%d", idx)},
					}
				}
				orig.Scrollback().Push(denseLine)

				// Exercise alt screen + modes + keyboard stack + partial parser state.
				_, _ = orig.WriteString("\x1b[?2004h\x1b[?1002h\x1b[>1u\x1b[?1049h\x1b[35mALT-VIEW\x1b7\x1b[3;5H" + partial)

				legacyBytes, err := orig.MarshalHandoff()
				if err != nil {
					t.Fatal(err)
				}
				compactBytes, err := orig.MarshalHandoffCompact()
				if err != nil {
					t.Fatal(err)
				}
				if len(compactBytes) >= len(legacyBytes) {
					t.Fatalf("compact handoff (%dB) did not shrink legacy gob (%dB)", len(compactBytes), len(legacyBytes))
				}

				legacyDst, compactDst := NewEmulator(1, 1), NewEmulator(1, 1)
				defer legacyDst.Close()
				defer compactDst.Close()
				if err := legacyDst.UnmarshalHandoff(legacyBytes); err != nil {
					t.Fatal(err)
				}
				if err := compactDst.UnmarshalHandoff(compactBytes); err != nil {
					t.Fatal(err)
				}

				suffix := map[string]string{"": "", "\x1b[2;": "3H", "\x1b]2;before": "-after\a", "\xe7\x8c": "\xab"}[partial]
				for _, e := range []*Emulator{orig, legacyDst, compactDst} {
					_, _ = e.WriteString(suffix + "Z\x1b8!")
				}
				if compactDst.Render() != legacyDst.Render() || compactDst.CursorPosition() != legacyDst.CursorPosition() {
					t.Fatalf("alt screen differs: compact=%q legacy=%q", compactDst.Render(), legacyDst.Render())
				}
				for _, e := range []*Emulator{orig, legacyDst, compactDst} {
					_, _ = e.WriteString("\x1b[<u\x1b[?1049l")
				}
				if compactDst.Render() != legacyDst.Render() || compactDst.title != legacyDst.title {
					t.Fatalf("main screen or title differs")
				}
				if compactDst.Scrollback().Bytes() != legacyDst.Scrollback().Bytes() {
					t.Fatalf("scrollback bytes differ: compact=%d legacy=%d", compactDst.Scrollback().Bytes(), legacyDst.Scrollback().Bytes())
				}
				if !reflect.DeepEqual(compactDst.Scrollback().Lines(), legacyDst.Scrollback().Lines()) {
					cl, ll := compactDst.Scrollback().Lines(), legacyDst.Scrollback().Lines()
					for idx := range min(len(cl), len(ll)) {
						if !reflect.DeepEqual(cl[idx], ll[idx]) {
							t.Fatalf("row %d differs: compact=%#v (nil=%v) legacy=%#v (nil=%v)", idx, cl[idx], cl[idx] == nil, ll[idx], ll[idx] == nil)
						}
					}
					t.Fatalf("scrollback lines len differ: compact=%d legacy=%d", len(cl), len(ll))
				}
				if !equalScrollbackLines(compactDst.Scrollback().Lines(), orig.Scrollback().Lines()) {
					t.Fatal("scrollback lines differ from original")
				}
			})
		}
	}
}

func TestCompactHandoffPreservesLazyAltScreen(t *testing.T) {
	t.Parallel()
	orig := NewEmulator(40, 6)
	defer orig.Close()
	orig.Scrollback().SetMaxBytes(100_000)
	for i := range 20 {
		_, _ = orig.WriteString(fmt.Sprintf("row %d\r\n", i))
	}
	data, err := orig.MarshalHandoffCompact()
	if err != nil {
		t.Fatal(err)
	}
	dst := NewEmulator(1, 1)
	defer dst.Close()
	if err := dst.UnmarshalHandoff(data); err != nil {
		t.Fatal(err)
	}
	if dst.scrs[1].buf != nil {
		t.Fatal("unused alt screen was eagerly allocated during compact handoff restore")
	}
}

func TestCompactHandoffByteLimitRingWrapAndOnDrop(t *testing.T) {
	t.Parallel()
	for _, before := range []int{0, 1, 30, 120} {
		t.Run(fmt.Sprintf("before=%d", before), func(t *testing.T) {
			t.Parallel()
			orig := NewEmulator(40, 4)
			defer orig.Close()
			orig.SetScrollbackSize(1000)
			orig.Scrollback().SetMaxBytes(60_000) // ~13 rows of 40 cells; forces wrap & eviction
			for i := range before {
				_, _ = orig.WriteString(fmt.Sprintf("\x1b[3%dmold-%03d %s\x1b[m\r\n", i%7, i, strings.Repeat("a", i%25)))
			}

			legacyData, err := orig.MarshalHandoff()
			if err != nil {
				t.Fatal(err)
			}
			compactData, err := orig.MarshalHandoffCompact()
			if err != nil {
				t.Fatal(err)
			}

			legacyDst, compactDst := NewEmulator(1, 1), NewEmulator(1, 1)
			defer legacyDst.Close()
			defer compactDst.Close()
			if err := legacyDst.UnmarshalHandoff(legacyData); err != nil {
				t.Fatal(err)
			}
			if err := compactDst.UnmarshalHandoff(compactData); err != nil {
				t.Fatal(err)
			}

			if compactDst.Scrollback().Bytes() != orig.Scrollback().Bytes() ||
				compactDst.Scrollback().Len() != orig.Scrollback().Len() ||
				compactDst.Scrollback().maxLines != orig.Scrollback().maxLines ||
				compactDst.Scrollback().maxBytes != orig.Scrollback().maxBytes {
				t.Fatalf("initial metadata differs: compact=(len=%d bytes=%d maxL=%d maxB=%d) orig=(len=%d bytes=%d maxL=%d maxB=%d)",
					compactDst.Scrollback().Len(), compactDst.Scrollback().Bytes(), compactDst.Scrollback().maxLines, compactDst.Scrollback().maxBytes,
					orig.Scrollback().Len(), orig.Scrollback().Bytes(), orig.Scrollback().maxLines, orig.Scrollback().maxBytes)
			}
			if !reflect.DeepEqual(compactDst.Scrollback().Lines(), orig.Scrollback().Lines()) {
				t.Fatal("initial compact lines differ from original")
			}

			var origDrops, legacyDrops, compactDrops int
			orig.Scrollback().OnDrop = func() { origDrops++ }
			legacyDst.Scrollback().OnDrop = func() { legacyDrops++ }
			compactDst.Scrollback().OnDrop = func() { compactDrops++ }

			// Continue writing past ring wrap and byte eviction; all three must match
			// in lines, Bytes(), rowBytes, and OnDrop counts at every step.
			for i := range 250 {
				var line string
				switch i % 4 {
				case 0:
					line = fmt.Sprintf("plain-%03d %s\r\n", i, strings.Repeat("p", i%30))
				case 1:
					line = fmt.Sprintf("\x1b[3%dmstyled-%03d 日本語 %s\x1b[m\r\n", i%7, i, strings.Repeat("x", i%20))
				case 2:
					line = "\r\n"
				default:
					line = fmt.Sprintf("\x1b[38;2;%d;%d;100mrgb-%03d\x1b[0m\r\n", (i*7)%255, (i*13)%255, i)
				}
				for _, e := range []*Emulator{orig, legacyDst, compactDst} {
					_, _ = e.WriteString(line)
				}
				if compactDrops != origDrops || compactDrops != legacyDrops {
					t.Fatalf("after %d writes: OnDrop counts differ compact=%d legacy=%d orig=%d", i+1, compactDrops, legacyDrops, origDrops)
				}
				if compactDst.Scrollback().Bytes() != orig.Scrollback().Bytes() ||
					compactDst.Scrollback().Len() != orig.Scrollback().Len() {
					t.Fatalf("after %d writes: bytes/len differ compact=(%d,%d) orig=(%d,%d)",
						i+1, compactDst.Scrollback().Len(), compactDst.Scrollback().Bytes(), orig.Scrollback().Len(), orig.Scrollback().Bytes())
				}
				if !reflect.DeepEqual(compactDst.Scrollback().Lines(), orig.Scrollback().Lines()) ||
					!reflect.DeepEqual(compactDst.Scrollback().Lines(), legacyDst.Scrollback().Lines()) {
					t.Fatalf("after %d writes: lines differ", i+1)
				}
			}
			if compactDrops == 0 {
				t.Fatal("expected evictions (OnDrop > 0) during continued writes")
			}
		})
	}
}

func TestCompactHandoffRejectsUnknownColor(t *testing.T) {
	t.Parallel()
	e := NewEmulator(20, 4)
	defer e.Close()
	e.Scrollback().SetMaxBytes(100_000)
	e.Scrollback().Push(uv.Line{{Content: "x", Width: 1, Style: uv.Style{Fg: unknownTestColor{}}}})
	if _, err := e.MarshalHandoffCompact(); err == nil {
		t.Fatal("MarshalHandoffCompact accepted unknown color type")
	}
}

func TestCompactHandoffRejectsCorruptAndOversizedInputs(t *testing.T) {
	t.Parallel()
	// Build a valid compact history payload first for mutation/truncation tests.
	e := NewEmulator(30, 4)
	defer e.Close()
	e.Scrollback().SetMaxBytes(100_000)
	for i := range 10 {
		_, _ = e.WriteString(fmt.Sprintf("plain row %d\r\n\x1b[31mstyled row %d\x1b[0m\r\n", i, i))
	}
	valid, err := encodeCompactHistory(e.Scrollback())
	if err != nil {
		t.Fatal(err)
	}

	// Every prefix truncation must fail cleanly without panicking.
	for cut := range len(valid) {
		if _, err := decodeCompactHistory(valid[:cut], 100, true, 100_000); err == nil {
			t.Fatalf("truncated compact history at %d/%d unexpectedly succeeded", cut, len(valid))
		}
	}

	// Trailing garbage byte must fail.
	if _, err := decodeCompactHistory(append(append([]byte(nil), valid...), 0x00), 100, true, 100_000); err == nil {
		t.Fatal("compact history with trailing byte unexpectedly succeeded")
	}

	makeHeader := func(ver byte, rows, pal uint64, tail ...byte) []byte {
		var b []byte
		b = append(b, 'I', 'K', 'S', 'B', ver)
		b = binary.AppendUvarint(b, rows)
		b = binary.AppendUvarint(b, pal)
		return append(b, tail...)
	}

	badPayloads := []struct {
		name string
		data []byte
	}{
		{"bad_magic", []byte("NOPE\x01\x00\x00")},
		{"bad_version_0", makeHeader(0, 0, 0)},
		{"bad_version_2", makeHeader(2, 0, 0)},
		{"huge_row_count", makeHeader(1, 1<<30, 0)},
		{"huge_palette_count", makeHeader(1, 0, 1<<30)},
		{"unknown_row_tag", makeHeader(1, 1, 0, 99)},
		{"packed_huge_len", makeHeader(1, 1, 0, rowTagPacked, 0xff, 0xff, 0xff, 0xff, 0x0f)},
		{"packed_non_ascii", makeHeader(1, 1, 0, rowTagPacked, 1, 0x80)},
		{"styled_zero_glyphs", makeHeader(1, 1, 0, rowTagStyled, 0)},
		{"styled_huge_glyphs", makeHeader(1, 1, 0, rowTagStyled, 0xff, 0xff, 0xff, 0xff, 0x0f)},
		{"styled_palette_empty_oob", func() []byte {
			// 1 glyph ("a", end=1, w=1), 1 run (end=1, palIdx=0) but paletteCount=0
			tail := []byte{rowTagStyled, 1, 1, 'a'}
			tail = binary.LittleEndian.AppendUint32(tail, uint32(makeSavedGlyph(1, 1, false)))
			tail = append(tail, 1, 1, 0)
			return makeHeader(1, 1, 0, tail...)
		}()},
		{"styled_non_monotonic_glyph_end", func() []byte {
			// paletteCount=1 (plain entry), 2 glyphs with end 2 then 1
			pal := []byte{0, 0, colorTagNil, colorTagNil, colorTagNil, 0, 0}
			tail := append(pal, rowTagStyled, 2, 2, 'a', 'b')
			tail = binary.LittleEndian.AppendUint32(tail, uint32(makeSavedGlyph(2, 1, false)))
			tail = binary.LittleEndian.AppendUint32(tail, uint32(makeSavedGlyph(1, 1, false)))
			tail = append(tail, 1, 2, 0)
			return makeHeader(1, 1, 1, tail...)
		}()},
		{"styled_incomplete_runs", func() []byte {
			pal := []byte{0, 0, colorTagNil, colorTagNil, colorTagNil, 0, 0}
			tail := append(pal, rowTagStyled, 2, 2, 'a', 'b')
			tail = binary.LittleEndian.AppendUint32(tail, uint32(makeSavedGlyph(1, 1, false)))
			tail = binary.LittleEndian.AppendUint32(tail, uint32(makeSavedGlyph(2, 1, false)))
			tail = append(tail, 1, 1, 0) // run ends at 1 < glyphCount(2)
			return makeHeader(1, 1, 1, tail...)
		}()},
		{"unknown_color_tag", makeHeader(1, 0, 1, 0, 0, 99, 0, 0, 0, 0)},
		{"cells_huge_count", makeHeader(1, 1, 0, rowTagCells, 0xff, 0xff, 0xff, 0xff, 0x0f)},
		{"cells_invalid_width", makeHeader(1, 1, 0, rowTagCells, 1, 0, 4)},
		{"cells_unknown_flags", makeHeader(1, 1, 0, rowTagCells, 1, 0x80, 1)},
	}
	for _, tc := range badPayloads {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := decodeCompactHistory(tc.data, 100, true, 100_000); err == nil {
				t.Fatalf("%s unexpectedly succeeded", tc.name)
			}
		})
	}

	// Conflicting CompactHistory + History in the same terminalTransfer must fail.
	var tt terminalTransfer
	data, err := e.MarshalHandoffCompact()
	if err != nil {
		t.Fatal(err)
	}
	if err := gob.NewDecoder(bytes.NewReader(data)).Decode(&tt); err != nil {
		t.Fatal(err)
	}
	tt.Screens[0].History = []uv.Line{{uv.Cell{Content: "a", Width: 1}}}
	var badBuf bytes.Buffer
	if err := gob.NewEncoder(&badBuf).Encode(tt); err != nil {
		t.Fatal(err)
	}
	dst := NewEmulator(1, 1)
	defer dst.Close()
	if err := dst.UnmarshalHandoff(badBuf.Bytes()); err == nil {
		t.Fatal("conflicting compact and legacy history unexpectedly succeeded")
	}
}
