import Foundation
import IkesuCore
import IkesuProtocol
import XCTest

// Kotlin の TerminalPressTest.kt（27本）の移し替え。入力と期待値は同じ。
// 位置は UTF-16 単位（Kotlin の添字と同じ）。
// 追加: 記号の直後に結合文字・幅0・制御文字がある入力、同じ記号が10万個続く入力（2秒以内）、B7 の rawText。
final class TerminalPressTests: XCTestCase {
    private func cellWidth(_ s: String) -> Int {
        s.unicodeScalars.reduce(0) { $0 + max(0, UnicodeWidth.width($1.value)) }
    }

    /// Kotlin の screen(vararg lines:, wraps:) と同じ。行の幅は最も広い行に合わせる。
    private func screen(_ lines: [String], wraps: [Bool]? = nil) -> TerminalScreenData {
        let width = lines.map(cellWidth).max() ?? 0
        let rows = lines.map { line -> [String] in
            var cells = [String](repeating: "", count: width)
            var x = 0
            var last = -1
            for scalar in line.unicodeScalars {
                let w = UnicodeWidth.width(scalar.value)
                let glyph = String(scalar)
                if w <= 0 {
                    if last >= 0 { cells[last] += glyph }
                } else {
                    if x >= width { break }
                    cells[x] = glyph
                    last = x
                    x += w
                }
            }
            return cells
        }
        return TerminalScreenData(lines: rows, lineWraps: wraps ?? [Bool](repeating: false, count: lines.count), cols: width, rows: lines.count)
    }

    /// Kotlin の padEnd（長さは UTF-16 単位で数える）。
    private func padEnd(_ s: String, _ n: Int, _ pad: String = " ") -> String {
        var out = s
        while out.utf16.count < n { out += pad }
        return out
    }

    private func chunked(_ s: String, _ n: Int) -> [String] {
        let chars = Array(s)
        return stride(from: 0, to: chars.count, by: n).map { String(chars[$0..<min($0 + n, chars.count)]) }
    }

    func testPaneIsolationAndUrls() {
        let lines = ["┌ %1 left ───────┐┌ %2 right ──────┐", "│https://a.co/x  ││https://b.co/y  │", "│more text       ││other           │", "└────────────────┘└────────────────┘"]
        let b = screen(lines)
        let result = TerminalPress.read(b, col: 5, row: 2)
        XCTAssertEqual(result.text, "https://a.co/x\nmore text")
        XCTAssertEqual(result.url, "https://a.co/x")
        XCTAssertNil(TerminalPress.read(b, col: 3, row: 3).url)
    }

    func testWrappedUrls() {
        let lines = ["┌ %1 test ───────────┐", "│https://one.co  abc │", "│https://example.com/│", "│path?q=1            │", "└────────────────────┘"]
        let b = screen(lines)
        XCTAssertEqual(TerminalPress.read(b, col: 3, row: 4).url, "https://example.com/path?q=1")
        XCTAssertEqual(TerminalPress.read(b, col: 4, row: 2).url, "https://one.co")
    }

    func testSeparateUrlsAndSafeFallback() {
        let b = screen(["https://a.co https://b.co"])
        XCTAssertEqual(TerminalPress.read(b, col: 3, row: 1).url, "https://a.co")
        XCTAssertEqual(TerminalPress.read(b, col: 18, row: 1).url, "https://b.co")
        XCTAssertNil(TerminalPress.read(b, col: 13, row: 1).url)
        XCTAssertEqual(TerminalPress.read(b, col: 18, row: 1).text, "https://b.co")
    }

    // 画面の文字の写し: 行の数が足りないときは入らない字を次の行へ折り返す（折り返した行は続きとして1つに読める）。
    // 行の数がそろう（全画面）ときは、入らない字を捨て、行を増やさない（以降の行の位置をずらさない）。
    func testOverflowWrapsOnlyWhenTheRowsAreNotFixed() {
        let wrapped = TerminalScreenData.fromText("abcdef", cols: 4, rows: 3)
        XCTAssertEqual(TerminalPress.read(wrapped, col: 1, row: 1).text, "abcd\nef")
        let fixed = TerminalScreenData.fromText("abcdef\nx", cols: 4, rows: 2)
        XCTAssertEqual(TerminalPress.read(fixed, col: 1, row: 1).text, "abcd")
        XCTAssertEqual(TerminalPress.read(fixed, col: 1, row: 2).text, "x")
    }

    func testWideAndCombiningCells() {
        let b = TerminalScreenData.fromText("漢\u{1F600}e\u{0301}", cols: 12, rows: 1)
        XCTAssertEqual(TerminalPress.read(b, col: 1, row: 1).text, "漢\u{1F600}e\u{0301}")
    }

    func testFullScreenTuiDoesNotShiftRowsOnSidebarEmojiWidthOverflow() {
        // 4行・36桁の画面。1行目の絵文字は UnicodeWidth が1マス多く数える。3行目の URL は3行目のまま。
        let text = [
            "🎏 HQ     │┌ %1 main ──────────────┐",
            "⭐ fav    ││hello                  │",
            "💼 work   ││https://example.com/ok │",
            "          │└───────────────────────┘",
        ].joined(separator: "\n")
        let snap = TerminalScreenData.fromText(text, cols: 36, rows: 4)
        let pressed = TerminalPress.read(snap, col: 16, row: 3)
        XCTAssertEqual(pressed.url, "https://example.com/ok")
    }

    func testMultipleUrlsInOnePaneLine() {
        let lines = ["┌ %1 test ────────────────────┐", "│https://a.co https://b.co    │", "└─────────────────────────────┘"]
        let b = screen(lines)
        XCTAssertEqual(TerminalPress.read(b, col: 4, row: 2).url, "https://a.co")
        XCTAssertEqual(TerminalPress.read(b, col: 19, row: 2).url, "https://b.co")
        XCTAssertNil(TerminalPress.read(b, col: 14, row: 2).url)
    }

    func testSharedBordersAndWrappedLink() {
        let leftWidth = 20
        let rightWidth = 17
        func header(_ title: String, _ width: Int) -> String { padEnd(" %\(title) ", width, "─") }
        let lines = [
            "┌" + header("1 left", leftWidth) + "┬" + header("2 right", rightWidth) + "┐",
            "│" + "https://example.com/" + "│" + padEnd("other pane", rightWidth) + "│",
            "│" + padEnd("tail?q=1", leftWidth) + "│" + padEnd("other row", rightWidth) + "│",
            "│" + padEnd("ordinary text", leftWidth) + "│" + padEnd("other text", rightWidth) + "│",
            "└" + String(repeating: "─", count: leftWidth) + "┴" + String(repeating: "─", count: rightWidth) + "┘",
        ]
        let b = screen(lines)
        let result = TerminalPress.read(b, col: 3, row: 3)
        XCTAssertEqual(result.url, "https://example.com/tail?q=1")
        XCTAssertEqual(result.text, "https://example.com/\ntail?q=1\nordinary text")
        XCTAssertEqual(TerminalPress.read(b, col: 25, row: 2).text, "other pane\nother row\nother text")
    }

    private func longUrl() -> String { "https://example.test/?data=" + String(repeating: "%AB", count: 164) }

    func testEightRowsWithMissingHeaderAndSharedWall() {
        let url = longUrl()
        let parts = chunked(url, 70)
        XCTAssertEqual(parts.count, 8)
        let lines = parts.enumerated().map { index, part in
            "│" + padEnd(part, 70) + "│" + padEnd("neighbor \(index)", 18) + "│"
        }
        let b = screen(lines)
        for row in [4, 8] {
            let result = TerminalPress.read(b, col: 3, row: row)
            XCTAssertEqual(result.url, url)
            XCTAssertEqual(result.text, parts.joined(separator: "\n"))
        }
        XCTAssertEqual(TerminalPress.read(b, col: 74, row: 4).text, (0...7).map { "neighbor \($0)" }.joined(separator: "\n"))
    }

    func testEightRowsWithMissingFooter() {
        let parts = chunked(longUrl(), 70)
        let header = "┌" + padEnd(" %33 pane ", 70, "─") + "┐"
        let lines = [header] + parts.map { "│" + padEnd($0, 70) + "│" }
        let b = screen(lines)
        XCTAssertEqual(TerminalPress.read(b, col: 3, row: 5).url, longUrl())
        XCTAssertEqual(TerminalPress.read(b, col: 3, row: 9).url, longUrl())
    }

    func testActualScreenSoftWrapAndOffscreenEnd() {
        let b = TerminalScreenData.fromText(longUrl(), cols: 70, rows: 8)
        XCTAssertEqual(TerminalPress.read(b, col: 2, row: 4).url, longUrl())
        XCTAssertEqual(TerminalPress.read(b, col: 2, row: 8).url, longUrl())
        let cropped = TerminalScreenData.fromText(longUrl(), cols: 70, rows: 7)
        XCTAssertNil(TerminalPress.read(cropped, col: 2, row: 4).url)
    }

    func testConsecutiveStandaloneUrlsRemainSeparate() {
        let first = "https://example.test/" + String(repeating: "a", count: 49)
        XCTAssertEqual(first.utf16.count, 70)
        let second = "https://other.test/next"
        let lines = ["│" + first + "│", "│" + padEnd(second, 70) + "│"]
        let b = screen(lines)
        XCTAssertEqual(TerminalPress.read(b, col: 4, row: 1).url, first)
        XCTAssertEqual(TerminalPress.read(b, col: 4, row: 2).url, second)
    }

    func testGhosttyTextProducesScreenEdgeWrap() {
        let b = TerminalScreenData.fromText(longUrl(), cols: 70, rows: 8)
        XCTAssertEqual(TerminalPress.read(b, col: 2, row: 4).url, longUrl())
        XCTAssertEqual(TerminalPress.read(b, col: 2, row: 8).url, longUrl())
    }

    func testCompleteFrameEightRowsStillReturnsWholePane() {
        let parts = chunked(longUrl(), 70)
        let lines = ["┌" + padEnd(" %33 pane ", 70, "─") + "┐"]
            + parts.map { "│" + padEnd($0, 70) + "│" }
            + ["└" + String(repeating: "─", count: 70) + "┘"]
        let b = screen(lines)
        let result = TerminalPress.read(b, col: 2, row: 9)
        XCTAssertEqual(result.url, longUrl())
        XCTAssertEqual(result.text, parts.joined(separator: "\n"))
    }

    private func authorizationUrl() -> String {
        let prefix = padEnd("https://auth.example.test/oauth/cli/authorize?code=true&client_id=", 70, "x")
        let middle = "&redirect_uri=https%3A%2F%2Fclient.example.test%2Fcallback%3Fa%3D1%26b%3D2"
            + "&scope=openid%20profile&code_challenge=" + String(repeating: "Z", count: 43)
            + "&code_challenge_method=S256&state="
        return padEnd(prefix + middle, 497, "s")
    }

    private func wideFrame(_ content: [String]) -> [String] {
        ["┌" + padEnd(" %33 auth ", 90, "─") + "┬" + padEnd(" %34 next ", 20, "─") + "┐"]
            + content.map { "│" + padEnd($0, 90) + "│" + padEnd("neighbor.example", 20) + "│" }
            + ["└" + String(repeating: "─", count: 90) + "┴" + String(repeating: "─", count: 20) + "┘"]
    }

    func testHardNewlinesReconstructAllAuthorizationParameters() {
        let url = authorizationUrl()
        let pieces = chunked(url, 70)
        XCTAssertEqual(pieces.map { $0.utf16.count }, [70, 70, 70, 70, 70, 70, 70, 7])
        let b = screen(wideFrame(pieces))
        for row in [2, 5, 9] {
            XCTAssertEqual(TerminalPress.read(b, col: 2, row: row).url, url)
        }
        XCTAssertEqual(TerminalPress.read(b, col: 8, row: 9).url, url)
        XCTAssertNil(TerminalPress.read(b, col: 94, row: 4).url)
        XCTAssertNil(TerminalPress.read(b, col: 80, row: 4).url)
    }

    func testAuthorizationFirstLineAloneIsNotOpened() {
        let b = screen(wideFrame([String(authorizationUrl().prefix(70)), ""]))
        XCTAssertNil(TerminalPress.read(b, col: 3, row: 2).url)
    }

    func testUnrelatedProseAndSeparateUrlsAreNotAppended() {
        let url = "https://example.test/normal?x=1"
        let b = screen(wideFrame([url, "ordinary prose follows here", "https://other.test/", "another unrelated sentence"]))
        XCTAssertEqual(TerminalPress.read(b, col: 3, row: 2).url, url)
        XCTAssertEqual(TerminalPress.read(b, col: 3, row: 4).url, "https://other.test/")
        XCTAssertNil(TerminalPress.read(b, col: 3, row: 3).url)
    }

    func testOrdinaryAuthorizationLinkWithoutRedirectIsAllowed() {
        let url = "https://auth.example.test/oauth/cli/authorize?response_type=code&client_id=demo"
        let b = screen(wideFrame([url, ""]))
        XCTAssertEqual(TerminalPress.read(b, col: 3, row: 2).url, url)
    }

    func testIncompleteAuthorizationWithShortVisibleContinuationIsNotOpened() {
        let prefix = String(authorizationUrl().prefix(70))
        let b = screen(wideFrame([prefix, String(repeating: "x", count: 70), "tail"]))
        XCTAssertNil(TerminalPress.read(b, col: 3, row: 2).url)
        XCTAssertNil(TerminalPress.read(b, col: 3, row: 4).url)
    }

    func testTwoFullRowsThenOrdinarySentenceDoNotJoin() {
        let first = "https://example.test/" + String(repeating: "x", count: 49)
        let b = screen(wideFrame([first, String(repeating: "a", count: 70), "ordinary prose here"]))
        XCTAssertEqual(TerminalPress.read(b, col: 3, row: 2).url, first)
        XCTAssertNil(TerminalPress.read(b, col: 3, row: 4).url)
    }

    func testNarrowPaneReflowsEachHardLineAndKeepsPressedCells() {
        let parts = chunked(authorizationUrl(), 70)
        let physical = parts.flatMap { chunked($0, 42) }
        let lines = ["┌" + padEnd(" %33 auth ", 42, "─") + "┐"]
            + physical.map { "│" + padEnd($0, 42) + "│" }
            + ["└" + String(repeating: "─", count: 42) + "┘"]
        let b = screen(lines)
        for row in [2, 3, 8, 15, 16] {
            XCTAssertEqual(TerminalPress.read(b, col: 2, row: row).url, authorizationUrl())
        }
    }

    func testMissingEndAfterRedirectDoesNotOpenKnownFlow() {
        let partial = Array(chunked(authorizationUrl(), 70).prefix(4))
        let b = screen(wideFrame(partial))
        for row in [2, 4, 5] { XCTAssertNil(TerminalPress.read(b, col: 3, row: row).url) }
        let shortPartial = authorizationUrl().components(separatedBy: "&state=")[0] + "&state="
        let partialBuffer = screen(wideFrame(chunked(shortPartial, 70)))
        XCTAssertNil(TerminalPress.read(partialBuffer, col: 3, row: 2).url)
    }

    func testKnownFlowGuardDoesNotDependOnLineWidth() {
        let first = String(authorizationUrl().prefix(68))
        let b = screen(wideFrame([first, ""]))
        XCTAssertNil(TerminalPress.read(b, col: 3, row: 2).url)
    }

    func testIncompleteEncodedSuffixIsNotOpened() {
        let partial = String(authorizationUrl().prefix(490)) + "%A"
        let b = screen(wideFrame(chunked(partial, 70)))
        XCTAssertNil(TerminalPress.read(b, col: 3, row: 2).url)
    }

    func testDifferentHardLineWidthAlsoReconstructs() {
        let b = screen(wideFrame(chunked(authorizationUrl(), 58)))
        XCTAssertEqual(TerminalPress.read(b, col: 3, row: 3).url, authorizationUrl())
    }

    func testKnownFlowGuardDoesNotApplyToOtherPathsOrCodeValues() {
        let urls = ["https://auth.example.test/oauth/cli/notauthorize?code=true&client_id=demo",
                    "https://auth.example.test/oauth/cli/authorize?code=false&client_id=demo"]
        let b = screen(wideFrame(urls))
        for (i, url) in urls.enumerated() {
            XCTAssertEqual(TerminalPress.read(b, col: 3, row: i + 2).url, url)
        }
    }

    func testPcPaneLayoutFindsAVisibleLinkWithoutBorders() throws {
        let width = 54
        let url = authorizationUrl()
        let pieces = chunked(url, width)
        let lines = [padEnd("outside the pane", width) + "another"]
            + pieces.map { padEnd($0, width) + "neighbor" }
            + [padEnd("ordinary text", width) + "neighbor"]
        let cols = lines.map { $0.utf16.count }.max() ?? 0
        let rows = lines.count
        let b = screen(lines)
        let json = """
        {"kind":"panes","cols":\(cols),"rows":\(rows),"panes":[
            {"id":33,"x":0,"y":1,"w":\(width),"h":\(rows - 1)},
            {"id":34,"x":\(width),"y":1,"w":8,"h":\(rows - 1)}]}
        """
        let layout = TerminalPaneLayout.decode(try JSONValue(parsing: Data(json.utf8)))

        XCTAssertNil(TerminalPress.read(b, col: 7, row: 5).url)
        for row in [2, 5, pieces.count + 1] {
            let result = TerminalPress.read(b, col: 7, row: row, layout: layout)
            XCTAssertEqual(result.url, url)
            XCTAssertEqual(result.text, (pieces + ["ordinary text"]).joined(separator: "\n"))
        }
        XCTAssertNil(TerminalPress.read(b, col: 7, row: 1, layout: layout).url)
        XCTAssertEqual(TerminalPress.read(b, col: 7, row: 1, layout: layout).text, "")
        XCTAssertEqual(TerminalPress.read(screen(Array(lines.dropLast())), col: 7, row: 5, layout: layout).text, "")
        XCTAssertNil(TerminalPress.read(b, col: width + 2, row: 5, layout: layout).url)
    }

    func testExtractsLocalHtmlAndImagePathsFromPane() {
        let lines = wideFrame([
            "Report saved: /Users/sample/Downloads/ikesu-report.html",
            "Screenshot: ~/Desktop/check_screen.png",
        ])
        let b = screen(lines)
        let pressedHtml = TerminalPress.read(b, col: 22, row: 2)
        XCTAssertEqual(pressedHtml.mediaLink?.normalizedPath, "/Users/sample/Downloads/ikesu-report.html")
        XCTAssertEqual(pressedHtml.mediaLink?.kind, "html")
        XCTAssertEqual(pressedHtml.paneMediaLinks.map { $0.normalizedPath },
                       ["/Users/sample/Downloads/ikesu-report.html", "~/Desktop/check_screen.png"])
    }

    /// 同じパスが何行も出ている時、どの行を押しても、押した所のパスが分かる。
    /// 「アプリ内で開く」には、押したパスが先に、同じパスは1つだけ並ぶ
    func testPressingAnyRepeatOfTheSamePathFindsIt() {
        let path = "/tmp/a/report.html"
        let b = screen(wideFrame(["$ open /var/other.html", path, path, path]))
        for row in 3...5 {
            let pressed = TerminalPress.read(b, col: 5, row: row)
            XCTAssertEqual(pressed.mediaLink?.normalizedPath, path, "\(row) 行目")
            XCTAssertEqual(pressed.paneMediaLinks.map { $0.normalizedPath }, [path, "/var/other.html"], "\(row) 行目")
        }
        XCTAssertNil(TerminalPress.read(b, col: 3, row: 2).mediaLink, "パスでない所を押した時は無い")
    }

    // B7: 折り返した1つの長い行。copyText は1行に戻り、rawText は画面どおりの2行になる。
    func testRawTextKeepsDrawnRowsWhileCopyTextRejoinsThem() {
        // 1行目は幅 90 の内側の 88 マス。次の行の最初の語（9字）は入らないので、折り返しと判定される。
        let first = String(repeating: "abcdefgh", count: 11)
        let b = screen(wideFrame([first, "continued here"]))
        let result = TerminalPress.read(b, col: 3, row: 2)
        XCTAssertEqual(result.copyText, first + " continued here")
        XCTAssertEqual(result.rawText, first + "\ncontinued here")
        XCTAssertEqual(result.rawText.components(separatedBy: "\n").count, 2)
    }

    // 押した所の左に全角の字がある行では、押した所の近くの URL に当てる（空白の上で押したとき）。
    func testNearWindowMatchesUrlBesideWideGlyph() {
        let one = TerminalScreenData.fromText("漢a https://a.co", cols: 30, rows: 1)
        XCTAssertEqual(TerminalPress.read(one, col: 4, row: 1).url, "https://a.co")
        XCTAssertEqual(TerminalPress.read(one, col: 5, row: 1).url, "https://a.co")
        let three = TerminalScreenData.fromText("漢a   https://a.co", cols: 30, rows: 1)
        XCTAssertEqual(TerminalPress.read(three, col: 6, row: 1).url, "https://a.co")
    }

    // 記号の直後に結合文字・幅0・制御文字がある入力。UrlFinder は記号の直後で止まり、押した所はその文字に当たる。
    func testCombiningAndZeroWidthAfterUrlCharactersStopTheUrl() {
        let b = screen(["│https://a.co/x\u{0301}  │", "│https://b.co/y\u{200B}  │", "│https://c.co/z\u{0007}  │"])
        XCTAssertEqual(TerminalPress.read(b, col: 3, row: 1).url, "https://a.co/x")
        XCTAssertEqual(TerminalPress.read(b, col: 3, row: 2).url, "https://b.co/y")
        XCTAssertEqual(TerminalPress.read(b, col: 3, row: 3).url, "https://c.co/z")
    }

    // 記号の直後に結合文字・幅0・制御文字があるパス。Kotlin と同じ: 拡張子の直後が区切りでなければ拾わない。
    func testMediaPathWithCombiningOrControlAfterExtensionIsNotPicked() {
        let b = screen(wideFrame([
            "a /tmp/one.png\u{0301} b",
            "a /tmp/two.png\u{0007} b",
            "a /tmp/three.png\u{200B} b",
        ]))
        XCTAssertNil(TerminalPress.read(b, col: 4, row: 2).mediaLink)
        XCTAssertNil(TerminalPress.read(b, col: 4, row: 3).mediaLink)
        XCTAssertNil(TerminalPress.read(b, col: 4, row: 4).mediaLink)
    }

    // 角の記号で埋まった画面（200×100）。角の組を全部試す作りだと、手元で4秒かかる。
    func testAScreenFullOfCornersFinishesWithinTwoSeconds() {
        let screen = TerminalScreenData.fromText(
            [String](repeating: String(repeating: "┼ ", count: 100), count: 100).joined(separator: "\n"), cols: 200, rows: 100)
        let start = cpuNow()
        XCTAssertNil(TerminalPress.read(screen, col: 100, row: 90).url)
        XCTAssertLessThan(cpuNow() - start, .seconds(2))
    }

    // 同じ記号が10万個続く入力（1行。記号ごとに2秒以内）。どの入力も、文字に比例する時間で終わり、結果も決まっている。
    func testHundredThousandSameSymbolsFinishWithinTwoSeconds() {
        let n = 100_000
        let symbols = ["/", ".", "[", "(", "~", "┌", "a", "%"]
        for symbol in symbols {
            let started = cpuNow()
            let row = String(repeating: symbol, count: n)
            let b = screen([row])
            let result = TerminalPress.read(b, col: n / 2, row: 1)
            XCTAssertEqual(result.text, row, symbol)
            XCTAssertNil(result.url, symbol)
            XCTAssertNil(result.mediaLink, symbol)
            XCTAssertLessThan(cpuNow() - started, .seconds(2), "10万個の「\(symbol)」の読み取りが2秒を超えた")
        }
    }
}
