import Foundation
import XCTest
@testable import IkesuCore

// 長押しの枠探し（TerminalPress.searchFrame）の試験。
// (ア)(イ) は、重さの試験（1秒以内）。(ウ) は、今の探し方を写した naiveFrame と、乱数の小さな画面 2 万枚で結果が同じことを確かめる。
final class PaneFrameSearchTests: XCTestCase {

    /// 空白の行（cols 個）
    private func blankRow(_ cols: Int) -> [String] { [String](repeating: " ", count: cols) }

    private func screen(_ rows: [[String]]) -> TerminalScreenData {
        let cols = rows.first?.count ?? 0
        return TerminalScreenData(lines: rows, lineWraps: [Bool](repeating: false, count: rows.count), cols: cols, rows: rows.count)
    }

    /// 題の形（元の正規表現のまま。製品の読み取りとは別に書く）
    private static let title = try! NSRegularExpression(pattern: "^ +(?:ZOOM )?(?:🔔 )?%[0-9]+(?: |$)")
    private func isTitle(_ text: String) -> Bool {
        Self.title.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    /// 行の文字（1字 = 1列）で書いた画面
    private func screen(_ rows: String...) -> TerminalScreenData { screen(rows.map { $0.unicodeScalars.map { String($0) } }) }

    /// 今の探し方を、そのまま写した関数（試験の側だけに置く。上・左・右・下の順に、最初に合う組）
    private func naiveFrame(_ screen: TerminalScreenData, x: Int, y: Int) -> TerminalPaneRect? {
        let cols = screen.cols
        let rows = screen.rows
        let lines = screen.lines
        func at(_ cx: Int, _ cy: Int) -> String {
            guard cy >= 0, cy < lines.count, cx >= 0, cx < lines[cy].count else { return "" }
            return lines[cy][cx]
        }
        func wall(_ cell: String) -> Bool { cell == "│" || cell == "├" || cell == "┤" || cell == "┼" }
        func rowText(_ cy: Int, _ left: Int, _ right: Int) -> String {
            var out = ""
            if left < right {
                for cx in left..<right { out += at(cx, cy) }
            }
            return out
        }
        var frame: TerminalPaneRect? = nil
        search: for top in stride(from: y - 1, through: 0, by: -1) {
            for left in stride(from: x - 1, through: 0, by: -1) {
                guard ["┌", "┬", "├", "┼"].contains(at(left, top)) else { continue }
                for right in stride(from: x + 1, to: cols, by: 1) {
                    guard ["┐", "┬", "┤", "┼"].contains(at(right, top)) else { continue }
                    guard isTitle(rowText(top, left + 1, right)) else { continue }
                    for bottom in stride(from: y + 1, to: rows, by: 1) {
                        guard ["└", "┴", "├", "┼"].contains(at(left, bottom)) else { continue }
                        guard ["┘", "┴", "┤", "┼"].contains(at(right, bottom)) else { continue }
                        if (left + 1..<right).contains(where: { !["─", "┬", "┴", "┼"].contains(at($0, bottom)) }) { continue }
                        if (top + 1..<bottom).contains(where: { !wall(at(left, $0)) || !wall(at(right, $0)) }) { continue }
                        frame = TerminalPaneRect(left: left + 1, top: top + 1, right: right, bottom: bottom)
                        break search
                    }
                }
            }
        }
        return frame
    }

    // 押した行より下で、左か右の線が切れている枠は、枠でない
    func testABrokenWallBelowThePressedRowIsNotAFrame() {
        let whole = screen("┌ %1 ─┐", "│     │", "│     │", "└─────┘")
        let left = screen("┌ %1 ─┐", "│     │", "      │", "└─────┘")
        let right = screen("┌ %1 ─┐", "│     │", "│      ", "└─────┘")
        XCTAssertEqual(TerminalPress.searchFrame(whole, x: 2, y: 1), TerminalPaneRect(left: 1, top: 1, right: 6, bottom: 3))
        XCTAssertNil(TerminalPress.searchFrame(left, x: 2, y: 1), "左の線が切れている")
        XCTAssertNil(TerminalPress.searchFrame(right, x: 2, y: 1), "右の線が切れている")
    }

    // 同じ中心の、内側の組（下の辺が無い）と外側の組（下の辺がある）: 内側で「無い」と覚えた物を、外側に使わない
    func testConcentricCandidatesDoNotShareTheRememberedBottom() {
        let s = screen(
            "┌ %1 ───┐",
            "│┌ %2 ─┐│",
            "││     ││",
            "│       │",
            "└───────┘")
        XCTAssertEqual(TerminalPress.searchFrame(s, x: 4, y: 2), TerminalPaneRect(left: 1, top: 1, right: 8, bottom: 4))
    }

    // (ア) 300列×200行。上100行は左半分に「┌ %1 」を30回、右半分に「┼」。101行目（押した行）は空白。下99行は「┼」。
    // 151列101行目を長押し → 1秒以内。
    func testLongPressInALargeScreenWithAWallBelowIsFast() {
        var rows: [[String]] = []
        let left = (0..<30).flatMap { _ in ["┌", " ", "%", "1", " "] }   // 150 字
        for _ in 0..<100 { rows.append(left + [String](repeating: "┼", count: 150)) }
        rows.append(blankRow(300))
        for _ in 0..<99 { rows.append([String](repeating: "┼", count: 300)) }
        let s = screen(rows)
        let start = ContinuousClock.now
        let content = TerminalPress.read(s, col: 151, row: 101)
        let elapsed = ContinuousClock.now - start
        XCTAssertLessThan(elapsed, .seconds(1))
        XCTAssertEqual(content.text, "", "押した行が空白なので、枠は見つからない（読めるのは押した所だけ）")
    }

    // (イ) 101行目も壁にして、下の辺だけがどの組でも合わない画面（下は「│」だけで、角が1つも合わない）→ 1秒以内
    func testLongPressWithAWallOnThePressedRowButNoBottomCornerIsFast() {
        var rows: [[String]] = []
        let left = (0..<30).flatMap { _ in ["┌", " ", "%", "1", " "] }
        for _ in 0..<100 { rows.append(left + [String](repeating: "┼", count: 150)) }
        rows.append([String](repeating: "┼", count: 300))          // 101行目も壁
        for _ in 0..<99 { rows.append([String](repeating: "│", count: 300)) }   // 下は角が1つも合わない
        let s = screen(rows)
        let start = ContinuousClock.now
        let frame = TerminalPress.searchFrame(s, x: 150, y: 100)
        let elapsed = ContinuousClock.now - start
        XCTAssertLessThan(elapsed, .seconds(1))
        XCTAssertNil(frame, "下の角が合わないので、どの組でも枠は無い")
    }

    // (ウ) 乱数の小さな画面 2 万枚（最大 14 列 × 10 行）。今の探し方（naiveFrame）と結果が全部同じ。
    // 枠が見つかった枚数も数え、1,000 枚以上あることを確かめる（全部「無し」で合っても意味が無い）。
    func testFastSearchMatchesTheOriginalSearchOn20000RandomScreens() {
        // 種を固定した乱数（xorshift64）
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next(_ n: Int) -> Int {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Int(state % UInt64(n))
        }
        // 字: 枠の記号・空白・題の文字（ZOOM・🔔・%・数字）。結合文字と、幅 0 の続き（""）も入れる
        let alphabet: [String] = [
            "┌", "┬", "├", "┼", "┐", "┤", "└", "┴", "┘", "─", "│",
            " ", " ", " ", " ", "%", "1", "2", "Z", "O", "M", "🔔", "e\u{301}", "",
        ]
        let weights: [Int] = [
            2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 3,
            6, 6, 6, 6, 3, 3, 3, 1, 1, 1, 1, 1, 1,
        ]
        let total = weights.reduce(0, +)
        func randomCell() -> String {
            var r = next(total)
            for (i, w) in weights.enumerated() {
                if r < w { return alphabet[i] }
                r -= w
            }
            return " "
        }
        // 枠の形を描いた画面（角・壁・題）を、ランダムに置く。枠が無い画面だけだと、見つかる枚数が足りないため
        let topLeft = ["┌", "┬", "├", "┼"], topRight = ["┐", "┬", "┤", "┼"]
        let bottomLeft = ["└", "┴", "├", "┼"], bottomRight = ["┘", "┴", "┤", "┼"]
        let titles = [" %1", " %12 ", " ZOOM %3", " 🔔 %7 ", " %1X", " % 1", " %", "  %9"]
        func pick(_ a: [String]) -> String { a[next(a.count)] }
        var found = 0
        for _ in 0..<20_000 {
            let cols = 1 + next(14)
            let rows = 1 + next(10)
            var lines: [[String]] = []
            for _ in 0..<rows { lines.append((0..<cols).map { _ in randomCell() }) }
            var inside: (Int, Int)? = nil   // 描いた枠の中の点（押す所の候補）
            if next(20) < 19, cols >= 3, rows >= 3 {
                let t = next(rows - 2), b = t + 2 + next(rows - t - 2)
                let l = next(cols - 2), r = l + 2 + next(cols - l - 2)
                for cx in (l + 1)..<r {
                    lines[t][cx] = next(3) == 0 ? pick(["─", "┬", "┴", "┼"]) : "─"
                    lines[b][cx] = next(3) == 0 ? pick(["─", "┬", "┴", "┼"]) : "─"
                }
                for cy in (t + 1)..<b {
                    lines[cy][l] = next(3) == 0 ? pick(["│", "├", "┤", "┼"]) : "│"
                    lines[cy][r] = next(3) == 0 ? pick(["│", "├", "┤", "┼"]) : "│"
                }
                lines[t][l] = pick(topLeft)
                lines[t][r] = pick(topRight)
                lines[b][l] = pick(bottomLeft)
                lines[b][r] = pick(bottomRight)
                if next(12) == 0 {   // 枠の線を1か所だけ欠く（左・右・下。欠けた枠は、枠でない）
                    let cy = t + 1 + next(b - t)
                    switch next(3) {
                    case 0: lines[cy][l] = " "
                    case 1: lines[cy][r] = " "
                    default: lines[b][l + 1 + next(r - l - 1)] = " "
                    }
                }
                // 題を、左の角の右から置く（題は枠の上の辺の左から始まる。途中で切れる長さもある）
                let title = Array(pick(titles).map { String($0) })
                for (k, cell) in title.enumerated() where l + 1 + k < r { lines[t][l + 1 + k] = cell }
                inside = (l + 1 + next(r - l - 1), t + 1 + next(b - t - 1))
            }
            let s = screen(lines)
            let (x, y) = (next(10) < 9 ? inside : nil) ?? (next(cols), next(rows))
            let expected = naiveFrame(s, x: x, y: y)
            let actual = TerminalPress.searchFrame(s, x: x, y: y)
            XCTAssertEqual(actual, expected, "画面 \(lines) の (\(x), \(y))")
            if expected != nil { found += 1 }
        }
        XCTAssertGreaterThanOrEqual(found, 1_000, "枠が見つかった枚数（試験に意味があること）: \(found)")
    }
}
