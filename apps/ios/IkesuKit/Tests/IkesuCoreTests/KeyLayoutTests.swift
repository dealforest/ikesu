import XCTest
import IkesuCore

/// 追加のキーの並べ方（KeyLayout）の試験。並べ方を変えても、キーが減らない・増えない・中身が変わらないことと、どの並べ方を選ぶかを見る
final class KeyLayoutTests: XCTestCase {
    private func flat(_ layout: KeyLayout) -> [ExtraKey] { layout.pages.flatMap(\.rows).flatMap { $0 } }
    private func labels(_ layout: KeyLayout) -> [[[String]]] { layout.pages.map { $0.rows.map { $0.map(\.label) } } }

    func testRowsIsTheSameThreeRowsAsAndroid() {
        XCTAssertEqual(KeyLayout.rows.pages.map(\.rows), [ExtraKeys.rows])
    }

    /// 1段・大きな文字の並びも、3段と同じ22個を、ちょうど1つずつ持つ
    func testEveryLayoutHasTheSameKeysExactlyOnce() {
        let all = ExtraKeys.rows.flatMap { $0 }
        XCTAssertEqual(all.count, 22)
        for layout: KeyLayout in [.strip, .narrowStrip, .grid] {
            let keys = flat(layout)
            XCTAssertEqual(keys.count, all.count, "\(layout)")
            XCTAssertEqual(Set(keys.map(\.label)), Set(all.map(\.label)), "\(layout)")
            for key in all {
                XCTAssertTrue(keys.contains(key), "\(layout): \(key.label) の中身が、3段の物と違う")
            }
        }
    }

    /// 1段の並び: どちらの組も1段で11個。初めの組は、矢印と修飾
    func testStripHasOneRowPerPage() {
        XCTAssertEqual(labels(.strip), [
            [["TAB", "CTRL", "ALT", "⇧", "⌘", "←", "↓", "↑", "→", "BKSP", "⏎"]],
            [["^T", "貼付", "📎", "|", "$", "/", "#", "@", "\\", "!", "~"]],
        ])
    }

    /// 幅の足りない1段: 1組に6個まで。矢印は、同じ組にそろえる。切り替えのボタンの文字と読み上げは、どの並べ方でも、組ごとに違う
    func testNarrowStripSplitsIntoSmallerPages() {
        XCTAssertEqual(labels(.narrowStrip), [
            [["←", "↓", "↑", "→", "BKSP", "⏎"]],
            [["TAB", "CTRL", "ALT", "⇧", "⌘", "^T"]],
            [["貼付", "📎", "|", "$", "/"]],
            [["#", "@", "\\", "!", "~"]],
        ])
        for layout: KeyLayout in [.strip, .narrowStrip, .grid] {
            XCTAssertEqual(Set(layout.pages.map(\.name)).count, layout.pages.count, "\(layout)")
            XCTAssertEqual(Set(layout.pages.map(\.spoken)).count, layout.pages.count, "\(layout)")
        }
    }

    /// 組にある修飾キー（取っ手に出す文字を決める）
    func testPageKnowsItsModifiers() {
        let all: KeyMods = [.ctrl, .alt, .meta, .shift]
        XCTAssertEqual(KeyLayout.rows.pages.map(\.modifiers), [all])
        XCTAssertEqual(KeyLayout.strip.pages.map(\.modifiers), [all, []])
        XCTAssertEqual(KeyLayout.narrowStrip.pages.map(\.modifiers), [[], all, [], []])
        XCTAssertEqual(KeyLayout.grid.pages.map(\.modifiers), [all, []])
    }

    /// 大きな文字の並び: 1段に4つまで。最後の段は3つで、切り替えのボタンが4つ目に入る。↑ は ↓ の真上
    func testGridHasFourColumnsWithRoomForTheSwitch() {
        XCTAssertEqual(labels(.grid), [
            [["TAB", "CTRL", "ALT", "BKSP"], ["⇧", "↑", "⌘", "⏎"], ["←", "↓", "→"]],
            [["^T", "貼付", "📎", "|"], ["$", "/", "#", "@"], ["\\", "!", "~"]],
        ])
    }

    /// 縦が短い画面は、いつも1段。11個が入らない幅（パネルを並べた大きい iPhone・小さい iPhone の大きな文字）では、組を細かく分ける
    func testShortHeightIsAlwaysOneRow() {
        for (width, label, expected) in [(0.0, 44.0, KeyLayout.strip), (734, 44, .strip), (734, 140, .strip), (651, 44, .strip),
                                         (651, 140, .narrowStrip), (435, 44, .narrowStrip), (435, 140, .narrowStrip)] {
            let layout = KeyLayout.resolve(compactHeight: true, width: width, labelWidth: label)
            XCTAssertEqual(layout, expected, "幅 \(width)・名前 \(label)")
            XCTAssertEqual(layout.pages.map(\.rows.count), Array(repeating: 1, count: layout.pages.count), "1段")
        }
    }

    /// 3段の1つの幅は (幅 − 空き 8 か所) ÷ 9。名前を7割に縮めても入らなければ、大きな文字の並びにする
    func testLargeLabelsSwitchToTheGridAtTheLimit() {
        // 幅 392 → 1つ 40 ポイント。40 ÷ 0.7 = 57.14
        XCTAssertEqual(KeyLayout.resolve(compactHeight: false, width: 392, labelWidth: 44), .rows)
        XCTAssertEqual(KeyLayout.resolve(compactHeight: false, width: 392, labelWidth: 57), .rows)
        XCTAssertEqual(KeyLayout.resolve(compactHeight: false, width: 392, labelWidth: 58), .grid)
        XCTAssertEqual(KeyLayout.resolve(compactHeight: false, width: 1008, labelWidth: 140), .rows, "広い画面は、最大の文字でも3段のまま")
    }

    /// 幅をまだ測っていない間は、3段（初めの1回の描画で、並びを決めつけない）
    func testUnmeasuredWidthIsRows() {
        XCTAssertEqual(KeyLayout.resolve(compactHeight: false, width: 0, labelWidth: 140), .rows)
    }
}
