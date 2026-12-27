import Foundation
import XCTest
import IkesuCore

// ExtraKeys・KeyRepeat・KeyPanel の試験。期待値は Android の ScreenActivity.kt:445-456（出し入れする3段）と
// 500-504（いつも出ている段）、KeyPanelTest.kt、KeySwipeTest.kt の KeyRepeatTest に合わせる。
// 出てくるバイト列は、Kotlin の byteArrayOf / "...".toByteArray() と1バイトも変えていない。
final class ExtraKeysTests: XCTestCase {

    private func labels(_ row: [ExtraKey]) -> [String] { row.map(\.label) }
    private func popupLabels(_ row: [ExtraKey]) -> [String?] { row.map(\.popupLabel) }

    // MARK: rows（出し入れする3段）

    func testRowsHaveThreeRowsOfFiveEightNine() {
        XCTAssertEqual(ExtraKeys.rows.map(\.count), [5, 8, 9])
    }

    func testFirstRowLabelsAndPopups() {
        let row = ExtraKeys.rows[0]
        XCTAssertEqual(labels(row), ["⇧", "⌘", "^T", "貼付", "📎"])
        XCTAssertEqual(popupLabels(row), [nil, nil, nil, nil, nil])
        XCTAssertEqual(row[0].main, .modifier(.shift))
        XCTAssertEqual(row[1].main, .modifier(.meta))
        XCTAssertEqual(row[2].main, .bytes(Data([20])))
        XCTAssertEqual(row[3].main, .action(.paste))
        XCTAssertEqual(row[4].main, .action(.pickFile))
    }

    func testSecondRowLabelsAndPopups() {
        let row = ExtraKeys.rows[1]
        XCTAssertEqual(labels(row), ["|", "$", "/", "#", "↑", "@", "\\", "BKSP"])
        XCTAssertEqual(popupLabels(row), ["PGUP", "PGDN", "clear", nil, "new", nil, nil, nil])
        XCTAssertEqual(row[0].main, .text("|"))
        XCTAssertEqual(row[0].popup, .code(.pageUp, mods: []))
        XCTAssertEqual(row[1].popup, .code(.pageDown, mods: []))
        XCTAssertEqual(row[2].popup, .text("/clear"))
        XCTAssertEqual(row[4].main, .code(.up, mods: []))
        XCTAssertEqual(row[4].popup, .bytes(Data([20])))
        XCTAssertEqual(row[7].main, .code(.backspace, mods: []))
        XCTAssertNil(row[7].popup)
    }

    func testThirdRowLabelsAndPopups() {
        let row = ExtraKeys.rows[2]
        XCTAssertEqual(labels(row), ["TAB", "CTRL", "ALT", "!", "←", "↓", "→", "~", "⏎"])
        XCTAssertEqual(popupLabels(row), ["S-TAB", "^C", nil, nil, "prev", nil, "next", "^", "\\⏎"])
        XCTAssertEqual(row[0].main, .code(.tab, mods: []))
        XCTAssertEqual(row[0].popup, .code(.tab, mods: .shift))
        XCTAssertEqual(row[1].main, .modifier(.ctrl))
        XCTAssertEqual(row[2].main, .modifier(.alt))
        // ^C は 0x03 の1バイト。
        XCTAssertEqual(row[1].popup, .bytes(Data([0x03])))
        XCTAssertEqual(row[4].main, .code(.left, mods: []))
        XCTAssertEqual(row[5].main, .code(.down, mods: []))
        XCTAssertEqual(row[6].main, .code(.right, mods: []))
        XCTAssertEqual(row[4].popup, .bytes(Data([16])))
        XCTAssertEqual(row[6].popup, .bytes(Data([14])))
        XCTAssertEqual(row[7].popup, .text("^"))
        // \⏎ は、バックスラッシュと CR（0x0D）の2バイト。
        XCTAssertEqual(row[8].main, .code(.enter, mods: []))
        XCTAssertEqual(row[8].popup, .bytes(Data([0x5C, 0x0D])))
    }

    func testEveryTextMainKeyIsCharacterOnly() {
        // 文字を打つキー（.text）の一覧。上へはじいたときの文字（popup）は、ここには入らない。
        let texts = ExtraKeys.rows.flatMap { $0 }.compactMap { key -> String? in
            if case .text(let t) = key.main { return t }
            return nil
        }
        XCTAssertEqual(texts, ["|", "$", "/", "#", "@", "\\", "!", "~"])
    }

    // MARK: fixedRow（いつも出ている段: ESC・🎤・⏎）

    func testFixedRowHasEscVoiceAndSubmit() {
        let row = ExtraKeys.fixedRow
        XCTAssertEqual(labels(row), ["ESC", "🎤", "⏎"])
        XCTAssertEqual(row[0].main, .code(.escape, mods: []))
        XCTAssertEqual(row[0].popupLabel, "exit")
        // 上へはじくと exit と Enter（exit の4文字 + CR）。
        XCTAssertEqual(row[0].popup, .bytes(Data("exit\r".utf8)))
        // 指を離した時だけ打つのは、ESC の exit だけ
        XCTAssertEqual((row + ExtraKeys.rows.flatMap { $0 }).filter(\.popupOnRelease).map(\.label), ["ESC"])
        XCTAssertEqual(row[1].main, .action(.voice))
        XCTAssertEqual(row[2].main, .action(.submit))
        XCTAssertNil(row[2].popup)
    }

    // MARK: KeyRepeat

    func testRepeatTimesMatchKotlin() {
        XCTAssertEqual(KeyRepeat.delay, 0.35)
        XCTAssertEqual(KeyRepeat.interval, 0.05)
    }

    func testKeysWithoutAlternativeThatTypeRepeat() {
        XCTAssertTrue(KeyRepeat.repeats(ExtraKey(label: "BKSP", main: .code(.backspace, mods: []))))
        XCTAssertTrue(KeyRepeat.repeats(ExtraKey(label: "↓", main: .code(.down, mods: []))))
        XCTAssertTrue(KeyRepeat.repeats(ExtraKey(label: "#", main: .text("#"))))
    }

    func testKeysWithAlternativeModifiersActionsAndBytesDoNotRepeat() {
        // 上へはじく形（popup）があるキーは、押し続けても打ち直さない。ほかは、種類で決まる。
        XCTAssertFalse(KeyRepeat.repeats(ExtraKey(label: "|", main: .text("|"), popupLabel: "PGUP", popup: .code(.pageUp, mods: []))))
        XCTAssertFalse(KeyRepeat.repeats(ExtraKey(label: "ESC", main: .code(.escape, mods: []), popupLabel: "exit", popup: .bytes(Data("exit\r".utf8)))))
        XCTAssertFalse(KeyRepeat.repeats(ExtraKey(label: "⇧", main: .modifier(.shift))))
        XCTAssertFalse(KeyRepeat.repeats(ExtraKey(label: "🎤", main: .action(.voice))))
        XCTAssertFalse(KeyRepeat.repeats(ExtraKey(label: "^T", main: .bytes(Data([20])))))
    }

    // MARK: KeyPanel.handleLabel

    func testClosedWithNothingWaitingHasNoText() {
        XCTAssertEqual(KeyPanel.handleLabel(open: false, mods: []), "")
    }

    func testOpenHasNoTextEvenWithModifiers() {
        // 開いているときは、待っている修飾キーはキーの上に出るので、文字は出さない。
        XCTAssertEqual(KeyPanel.handleLabel(open: true, mods: []), "")
        XCTAssertEqual(KeyPanel.handleLabel(open: true, mods: .ctrl), "")
        XCTAssertEqual(KeyPanel.handleLabel(open: true, mods: [.ctrl, .shift], visible: []), "CTRL ⇧", "今の組に無い修飾キーは、開いていても出す")
        XCTAssertEqual(KeyPanel.handleLabel(open: true, mods: [.ctrl, .shift], visible: .shift), "CTRL")
        XCTAssertEqual(KeyPanel.handleLabel(open: false, mods: .ctrl, visible: .ctrl), "CTRL", "閉じている間は、いつも出す")
    }

    func testClosedListsWaitingModifiersInOrder() {
        XCTAssertEqual(KeyPanel.handleLabel(open: false, mods: .ctrl), "CTRL")
        XCTAssertEqual(KeyPanel.handleLabel(open: false, mods: .shift), "⇧")
        XCTAssertEqual(KeyPanel.handleLabel(open: false, mods: .meta), "⌘")
        XCTAssertEqual(KeyPanel.handleLabel(open: false, mods: .alt), "ALT")
        XCTAssertEqual(KeyPanel.handleLabel(open: false, mods: [.ctrl, .alt, .meta, .shift]), "CTRL ALT ⌘ ⇧")
    }
}
