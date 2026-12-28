package vt

import (
	"bytes"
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
				orig.Scrollback().Push(uv.Line{{Content: "W", Width: 4, Style: uv.Style{Fg: ansi.BasicColor(2)}}, {Content: "B", Width: 1}})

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
					t.Fatal("scrollback lines differ from legacy")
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
			orig.Scrollback().SetMaxBytes(60_000)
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
				t.Fatalf("initial metadata differs")
			}
			if !reflect.DeepEqual(compactDst.Scrollback().Lines(), orig.Scrollback().Lines()) {
				t.Fatal("initial compact lines differ from original")
			}

			var origDrops, legacyDrops, compactDrops int
			orig.Scrollback().OnDrop = func() { origDrops++ }
			legacyDst.Scrollback().OnDrop = func() { legacyDrops++ }
			compactDst.Scrollback().OnDrop = func() { compactDrops++ }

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
					t.Fatalf("after %d writes: bytes/len differ", i+1)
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

func TestCompactHandoffRejectsInvalidIndicesAndLimits(t *testing.T) {
	t.Parallel()
	pal := []compactPaletteEntry{{Style: uv.Style{Fg: ansi.BasicColor(1)}}}
	cases := []struct {
		name string
		h    *compactHistory
	}{
		{"palette_oob", &compactHistory{Rows: []compactRow{{Text: "a", Glyphs: []uint32{(1 << 3) | (1 << 1)}, Ends: []int{1}, Styles: []int{0}}}}},
		{"glyph_text_oob", &compactHistory{Palette: pal, Rows: []compactRow{{Text: "a", Glyphs: []uint32{(2 << 3) | (1 << 1)}, Ends: []int{1}, Styles: []int{0}}}}},
		{"zero_glyph_nonzero_delta", &compactHistory{Palette: pal, Rows: []compactRow{{Text: "a", Glyphs: []uint32{(1 << 3) | 1}, Ends: []int{1}, Styles: []int{0}}}}},
		{"run_end_oob", &compactHistory{Palette: pal, Rows: []compactRow{{Text: "a", Glyphs: []uint32{(1 << 3) | (1 << 1)}, Ends: []int{2}, Styles: []int{0}}}}},
		{"packed_non_ascii", &compactHistory{Rows: []compactRow{{Packed: []byte{0x80}}}}},
		{"empty_row_with_styles", &compactHistory{Palette: pal, Rows: []compactRow{{Styles: []int{0}}}}},
		{"packed_row_with_styles", &compactHistory{Palette: pal, Rows: []compactRow{{Packed: []byte("a"), Styles: []int{0}}}}},
		{"cells_styles_mismatch", &compactHistory{Palette: pal, Rows: []compactRow{{Cells: uv.Line{{Content: "a", Width: 1}}}}}},
		{"cells_palette_oob", &compactHistory{Palette: pal, Rows: []compactRow{{Cells: uv.Line{{Content: "a", Width: 1}}, Styles: []int{1}}}}},
		{"conflicting_row_kinds", &compactHistory{Rows: []compactRow{{Packed: []byte("a"), Cells: uv.Line{{Content: "a", Width: 1}}}}}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := decodeCompactHistory(tc.h, 100, true, 100_000); err == nil {
				t.Fatalf("%s unexpectedly succeeded", tc.name)
			}
		})
	}
	if _, err := decodeCompactHistory(&compactHistory{}, 1<<30, false, 0); err == nil {
		t.Fatal("oversized HistoryLimit unexpectedly succeeded")
	}
	// Cumulative byte budget overflow must fail.
	twoRowsLimit := 2 * (scrollbackRowBytes + 2*scrollbackCellBytes)
	threeRows := &compactHistory{Rows: []compactRow{{Packed: []byte("ab")}, {Packed: []byte("cd")}, {Packed: []byte("ef")}}}
	if _, err := decodeCompactHistory(threeRows, 100, true, twoRowsLimit); err == nil {
		t.Fatal("cumulative byte budget overflow unexpectedly succeeded")
	}
}

func TestCompactHandoffExceedingHistoryLimitFallsBackToGob(t *testing.T) {
	t.Parallel()
	orig := NewEmulator(20, 4)
	defer orig.Close()
	orig.SetScrollbackSize(maxCompactHistoryLimit + 1)
	for i := range 6 {
		_, _ = orig.WriteString(fmt.Sprintf("line-%d\r\n", i))
	}
	data, err := orig.MarshalHandoffCompact()
	if err != nil {
		t.Fatalf("MarshalHandoffCompact failed when HistoryLimit > maxCompactHistoryLimit: %v", err)
	}
	var tt terminalTransfer
	if err := gob.NewDecoder(bytes.NewReader(data)).Decode(&tt); err != nil {
		t.Fatal(err)
	}
	if tt.Screens[0].CompactRows != nil || len(tt.Screens[0].History) == 0 {
		t.Fatal("expected fallback to legacy gob History when HistoryLimit exceeds compact cap")
	}
	dst := NewEmulator(1, 1)
	defer dst.Close()
	if err := dst.UnmarshalHandoff(data); err != nil {
		t.Fatalf("UnmarshalHandoff failed after gob fallback: %v", err)
	}
	if !equalScrollbackLines(dst.Scrollback().Lines(), orig.Scrollback().Lines()) {
		t.Fatal("restored lines differ after HistoryLimit fallback")
	}
}

// Legacy fallback wire compatibility: exchanging between v1 (0.4.452, which
// carried a []byte CompactHistory field) and v2 (CompactRows) falls back to
// legacy History in both directions and preserves both screen and scrollback.
func TestLegacyGobFallbackWireCompatibilityWithV1FieldName(t *testing.T) {
	t.Parallel()
	type v1ScreenTransfer struct {
		Width, Height           int
		Cells                   []uv.Line
		History                 []uv.Line
		CompactHistory          []byte
		HistoryLimit, ByteLimit int
		ByteLimited             bool
		Cursor, Saved           Cursor
		Scroll                  uv.Rectangle
	}
	type v1TerminalTransfer struct {
		Screens                                       [2]v1ScreenTransfer
		Alternate                                     bool
		Modes                                         ansi.Modes
		Colors                                        [256]color.Color
		DefaultFg, DefaultBg, DefaultCur, Fg, Bg, Cur color.Color
		Charsets                                      [4]CharSet
		GL, GR, GSingle, Keyboard                     int
		KeyboardState                                 *keyboardTransfer
		Last                                          rune
		Grapheme                                      []byte
		Phantom                                       bool
		Icon, Title, Cwd                              string
		Tabs                                          []int
		Partial                                       []byte
	}
	orig := NewEmulator(40, 6)
	defer orig.Close()
	orig.SetScrollbackSize(200)
	orig.Scrollback().SetMaxBytes(200_000)
	for i := range 30 {
		_, _ = orig.WriteString(fmt.Sprintf("\x1b[32mrow-%02d\x1b[0m 日本語\r\n", i))
	}
	_, _ = orig.WriteString("\x1b[36mLIVE-SCREEN\x1b[0m")

	// Direction 1: v2 -> v1 via legacy MarshalHandoff (version mismatch fallback).
	legacyData, err := orig.MarshalHandoff()
	if err != nil {
		t.Fatal(err)
	}
	if HasCompactHandoff(legacyData) {
		t.Fatal("legacy fallback payload unexpectedly carried CompactRows")
	}
	var v1 v1TerminalTransfer
	if err := gob.NewDecoder(bytes.NewReader(legacyData)).Decode(&v1); err != nil {
		t.Fatalf("v1 decode of v2 legacy fallback failed: %v", err)
	}
	if v1.Screens[0].CompactHistory != nil || len(v1.Screens[0].History) != orig.Scrollback().Len() {
		t.Fatalf("v1 received unexpected history: compact=%v len=%d want=%d", v1.Screens[0].CompactHistory != nil, len(v1.Screens[0].History), orig.Scrollback().Len())
	}

	// Direction 2: v1 -> v2 via legacy gob payload containing CompactHistory []byte = nil.
	var buf bytes.Buffer
	if err := gob.NewEncoder(&buf).Encode(v1); err != nil {
		t.Fatal(err)
	}
	dst := NewEmulator(1, 1)
	defer dst.Close()
	if err := dst.UnmarshalHandoff(buf.Bytes()); err != nil {
		t.Fatalf("v2 decode of v1 legacy fallback failed: %v", err)
	}
	if dst.Render() != orig.Render() || dst.CursorPosition() != orig.CursorPosition() {
		t.Fatalf("screen differs after v1->v2 fallback: got %q want %q", dst.Render(), orig.Render())
	}
	if dst.Scrollback().Bytes() != orig.Scrollback().Bytes() || !equalScrollbackLines(dst.Scrollback().Lines(), orig.Scrollback().Lines()) {
		t.Fatalf("scrollback differs after v1->v2 fallback: bytes %d vs %d, len %d vs %d",
			dst.Scrollback().Bytes(), orig.Scrollback().Bytes(), dst.Scrollback().Len(), orig.Scrollback().Len())
	}
}

func TestCompactHandoffExpandedRowDeduplicatesLinksAndKeepsOriginal(t *testing.T) {
	t.Parallel()
	const rowCount = 2000
	longLink := uv.Link{URL: "https://example.com/" + strings.Repeat("a", 4096), Params: "id=dup"}

	// Case 1: thousands of 1-cell rows carrying the same 4 KiB link (short rows
	// stay expanded because packStyled is not smaller than 1 cell).
	orig := NewEmulator(20, 4)
	defer orig.Close()
	orig.SetScrollbackSize(rowCount + 10)
	orig.Scrollback().SetMaxBytes(10_000_000)
	for range rowCount {
		orig.Scrollback().Push(uv.Line{{
			Content: "x",
			Width:   1,
			Style:   uv.Style{Fg: ansi.BasicColor(2)},
			Link:    longLink,
		}})
	}
	compactBytes, err := orig.MarshalHandoffCompact()
	if err != nil {
		t.Fatal(err)
	}
	// Without palette interning for Cells, 2000 * 4 KiB exceeds 8 MiB.
	const maxExpected = 512 << 10
	if len(compactBytes) > maxExpected {
		t.Fatalf("compact handoff size %dB scaled with rows*linkLen (want <= %dB)", len(compactBytes), maxExpected)
	}
	dst := NewEmulator(1, 1)
	defer dst.Close()
	if err := dst.UnmarshalHandoff(compactBytes); err != nil {
		t.Fatal(err)
	}
	if !equalScrollbackLines(dst.Scrollback().Lines(), orig.Scrollback().Lines()) {
		t.Fatal("restored expanded link rows differ from original")
	}

	// Case 2: expanded row where every cell has distinct color and link;
	// round-trip must preserve all cells and MarshalHandoffCompact must not
	// mutate the original scrollback row.
	denseOrig := NewEmulator(20, 4)
	defer denseOrig.Close()
	denseOrig.SetScrollbackSize(20)
	denseOrig.Scrollback().SetMaxBytes(100_000)
	denseRow := make(uv.Line, 8)
	for i := range denseRow {
		denseRow[i] = uv.Cell{
			Content: fmt.Sprintf("%d", i),
			Width:   1,
			Style:   uv.Style{Fg: ansi.IndexedColor(uint8(16 + i)), Bg: ansi.RGBColor{R: uint8(i * 20), G: 40, B: 80}},
			Link:    uv.Link{URL: fmt.Sprintf("https://example.com/cell/%d", i), Params: fmt.Sprintf("k=%d", i)},
		}
	}
	denseOrig.Scrollback().Push(denseRow)
	beforeSnap := denseOrig.Scrollback().Lines()
	denseData, err := denseOrig.MarshalHandoffCompact()
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(denseOrig.Scrollback().Lines(), beforeSnap) {
		t.Fatal("MarshalHandoffCompact mutated original scrollback row")
	}
	denseDst := NewEmulator(1, 1)
	defer denseDst.Close()
	if err := denseDst.UnmarshalHandoff(denseData); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(denseDst.Scrollback().Lines(), beforeSnap) {
		t.Fatal("restored dense expanded row differs from original")
	}
}
