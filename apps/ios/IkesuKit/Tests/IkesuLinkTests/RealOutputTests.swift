import XCTest
import IkesuCore
import IkesuLink

/// 本物の ikesu の画面の出力（Fixtures/real-screen.bin。採り方は Fixtures/README.md）を、ScreenSession と同じ順
/// （NativeUiScanner.scan → TerminalInputFilter.filter）に通す試験。
/// 期待値は、この試験の中の読み取り器（本体の NativeUiScanner・TerminalInputFilter を呼ばない）で作る。
/// 読み取り器は、OSC 8・52・7767 と、カーソルの形（CSI … SP q）を丸ごと除くだけで、ほかは1バイトも変えない。
final class RealOutputTests: XCTestCase {

    /// 材料を採った時の画面（Fixtures/README.md: 列 80・行 24）
    private let cols = 80
    private let rows = 24

    /// 材料を読む。無ければ失敗（試験を飛ばさない）
    private func material() -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/real-screen.bin")
        guard let d = try? Data(contentsOf: url) else {
            XCTFail("材料が無い: \(url.path)")
            return Data()
        }
        return d
    }

    /// 期待値の読み取り器（試験の中だけ）。OSC は ESC ] 番号 ; … を BEL か ESC \ まで読む。番号が 8・52・7767 なら丸ごと除く。
    /// CSI は ESC [ … 終わりの字まで読む。終わりの字が q で、途中の字に空白（0x20）があれば（カーソルの形）丸ごと除く。
    private func expected(_ b: [UInt8]) -> (bytes: [UInt8], osc: Int, csiSGR: Int, csiCursor: Int, kitty: Int) {
        var out: [UInt8] = []
        var osc = 0, sgr = 0, cursor = 0, kitty = 0
        var i = 0
        while i < b.count {
            if b[i] == 0x1B, i + 1 < b.count, b[i + 1] == UInt8(ascii: "]") {
                var j = i + 2
                var code: [UInt8] = []
                while j < b.count, (0x30...0x39).contains(b[j]) { code.append(b[j]); j += 1 }
                var end: Int?
                var k = j
                while k < b.count {
                    if b[k] == 0x07 { end = k + 1; break }
                    if b[k] == 0x1B, k + 1 < b.count, b[k + 1] == UInt8(ascii: "\\") { end = k + 2; break }
                    k += 1
                }
                guard let e = end else {   // 閉じていない OSC は、そのまま（ESC の1バイトだけ残す）
                    out.append(b[i])
                    i += 1
                    continue
                }
                osc += 1
                let number = String(decoding: code, as: UTF8.self)
                if ["8", "52", "7767"].contains(number) {
                    i = e
                } else {
                    out += b[i..<e]
                    i = e
                }
                continue
            }
            if b[i] == 0x1B, i + 1 < b.count, b[i + 1] == UInt8(ascii: "_"), i + 2 < b.count, b[i + 2] == UInt8(ascii: "G") {
                kitty += 1   // 数えるだけ（この材料には無い想定）
                out.append(b[i])
                i += 1
                continue
            }
            if b[i] == 0x1B, i + 1 < b.count, b[i + 1] == UInt8(ascii: "[") {
                var j = i + 2
                while j < b.count, (0x30...0x3F).contains(b[j]) { j += 1 }
                var hasSpace = false
                while j < b.count, (0x20...0x2F).contains(b[j]) {
                    if b[j] == 0x20 { hasSpace = true }
                    j += 1
                }
                guard j < b.count, (0x40...0x7E).contains(b[j]) else {
                    out.append(b[i])
                    i += 1
                    continue
                }
                if b[j] == UInt8(ascii: "q"), hasSpace {
                    cursor += 1
                    i = j + 1
                    continue
                }
                if b[j] == UInt8(ascii: "m") { sgr += 1 }
                out += b[i...j]
                i = j + 1
                continue
            }
            out.append(b[i])
            i += 1
        }
        return (out, osc, sgr, cursor, kitty)
    }

    /// 2つの列を比べ、違えば最初の違う所の前後を失敗に書く（大きい出力を丸ごと出さない）
    private func assertSame(_ got: [UInt8], _ want: [UInt8], _ label: String) {
        guard got != want else { return }
        let n = min(got.count, want.count)
        var at = 0
        while at < n, got[at] == want[at] { at += 1 }
        let from = max(0, at - 24)
        let gotPart = String(decoding: got[from..<min(got.count, at + 24)], as: UTF8.self)
        let wantPart = String(decoding: want[from..<min(want.count, at + 24)], as: UTF8.self)
        XCTFail("\(label): \(got.count) バイト（期待 \(want.count)）。最初の違いは \(at) バイト目。\n得たもの: \(gotPart.debugDescription)\n期待: \(wantPart.debugDescription)")
    }

    /// 材料に、確かめる種類が入っている（README が「入っている」と書いた物。Kitty は入っていないと書いてある）
    func testMaterialContainsTheKindsItClaims() {
        let raw = material()
        XCTAssertGreaterThan(raw.count, 0)
        let bytes = [UInt8](raw)
        let e = expected(bytes)
        XCTAssertGreaterThan(e.csiSGR, 0, "SGR（色）が入っている")
        XCTAssertGreaterThan(e.osc, 0, "OSC（8・7767 など）が入っている")
        XCTAssertTrue(bytes.contains { (0xE3...0xE9).contains($0) }, "日本語（3バイトの文字）が入っている")
        XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains("\u{1B}]8;"), "OSC 8（リンク）が入っている")
        XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains("\u{1B}]7767;"), "OSC 7767（合図）が入っている")
        XCTAssertEqual(e.kitty, 0, "Kitty の画像は入っていない（README の記載どおり）")
    }

    /// 材料を1度に通すと、期待値と1バイトも違わない。合図は1つ以上出る
    func testWholeMaterialMatchesExpectedOutput() {
        let raw = material()
        let e = expected([UInt8](raw))
        var scanner = NativeUiScanner()
        var filter = TerminalInputFilter()
        filter.setTerminalSize(cols: cols, rows: rows)
        let (signals, screen) = scanner.scan(raw)
        let shown = filter.filter(screen)
        assertSame([UInt8](shown), e.bytes, "1度に通した出力")
        XCTAssertGreaterThan(signals.count, 0, "合図が切り出されている")
        XCTAssertFalse(String(decoding: shown, as: UTF8.self).contains("\u{1B}]7767;"), "合図が画面の側に残らない")
    }

    /// 材料を 1・7・4,096 バイトずつに切って通しても、同じ出力（合図の数も同じ）
    func testChunkedMaterialMatchesWholeOutput() {
        let raw = material()
        let e = expected([UInt8](raw))
        var wholeScanner = NativeUiScanner()
        var wholeFilter = TerminalInputFilter()
        wholeFilter.setTerminalSize(cols: cols, rows: rows)
        let (wholeSignals, wholeScreen) = wholeScanner.scan(raw)
        let wholeKinds = wholeSignals.map { $0.string("kind") }

        for size in [1, 7, 4_096] {
            var scanner = NativeUiScanner()
            var filter = TerminalInputFilter()
            filter.setTerminalSize(cols: cols, rows: rows)
            var out = Data()
            var kinds: [String] = []
            var i = 0
            while i < raw.count {
                let end = min(i + size, raw.count)
                let (signals, screen) = scanner.scan(Data(raw[i..<end]))
                kinds += signals.map { $0.string("kind") }
                out += filter.filter(screen)
                i = end
            }
            assertSame([UInt8](out), e.bytes, "\(size) バイトずつ")
            XCTAssertEqual(kinds, wholeKinds, "\(size) バイトずつの合図の並び")
        }
        XCTAssertEqual([UInt8](wholeFilter.filter(wholeScreen)), e.bytes, "1度に通した出力（比べる基準）")
    }

    /// 期待値の読み取り器の自己確認: OSC 8・7767 と カーソルの形は除かれ、SGR・日本語は残る（読み取り器が、除くだけで書き換えないこと）
    func testExpectedReaderOnlyRemovesWhatItClaims() {
        let sample: [UInt8] = Array("a".utf8)
            + [0x1B] + Array("]8;;http://x".utf8) + [0x07]
            + Array("あ".utf8)
            + [0x1B] + Array("[31m".utf8) + Array("b".utf8)
            + [0x1B] + Array("[2 q".utf8)
            + [0x1B] + Array("]7767;ikesu-ui;e30=".utf8) + [0x07]
            + [0x1B] + Array("]0;title".utf8) + [0x07]
        let e = expected(sample)
        XCTAssertEqual(String(decoding: e.bytes, as: UTF8.self), "aあ\u{1B}[31mb\u{1B}]0;title\u{07}")
        XCTAssertEqual(e.csiCursor, 1)
        XCTAssertEqual(e.csiSGR, 1)
    }
}
