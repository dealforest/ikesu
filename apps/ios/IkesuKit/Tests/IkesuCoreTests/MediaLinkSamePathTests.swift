import Foundation
@testable import IkesuCore
import XCTest

// パスの重複の判定（UTF-16 の並びで比べる）。合成済みの é と、e＋結合アクセントは、別のパス。
final class MediaLinkSamePathTests: XCTestCase {
    private let precomposed = "/tmp/caf\u{E9}.png"        // é（1つの印）
    private let decomposed = "/tmp/cafe\u{301}.png"      // e ＋ 結合アクセント（2つの印）

    func testSamePathComparesUTF16AndTheTwoSpellingsAreDifferent() {
        XCTAssertEqual(precomposed, decomposed, "Swift の == は同じと見る（この試験の前提）")
        XCTAssertFalse(MediaLinkFinder.samePath(precomposed, decomposed))
        XCTAssertTrue(MediaLinkFinder.samePath(precomposed, "/tmp/caf\u{E9}.png"))
    }

    // 両方のパスが同じ画面（枠の中）にある → 両方見つかり、後の方を長押ししても、その物が返る
    func testBothSpellingsInOnePaneAreFoundAndPressingTheSecondReturnsIt() {
        // 幅 30 のペインの枠（右の壁を揃える。é と e＋結合は、どちらも1マス）
        func line(_ text: String) -> String { "│ " + text + String(repeating: " ", count: 27 - text.count) + "│" }
        let rows = [
            "┌ %1 " + String(repeating: "─", count: 24) + "┐",
            line(precomposed),
            line(decomposed),
            "└" + String(repeating: "─", count: 28) + "┘",
        ]
        let screen = TerminalScreenData.fromText(rows.joined(separator: "\n"), cols: 30, rows: rows.count)
        let secondRow = 2
        let x = screen.lines[secondRow].firstIndex { $0.unicodeScalars.count == 2 && $0.unicodeScalars.first == "e" }!
        let pressed = TerminalPress.read(screen, col: x + 1, row: secondRow + 1)
        XCTAssertEqual(pressed.paneMediaLinks.count, 2, "両方のパスが見つかる")
        XCTAssertTrue(MediaLinkFinder.samePath(pressed.mediaLink?.normalizedPath ?? "", decomposed), "後の方（e＋結合）を押したら、その物が返る")
        XCTAssertTrue(pressed.paneMediaLinks.contains { MediaLinkFinder.samePath($0.normalizedPath, precomposed) })
    }
}
