import IkesuCore
import IkesuFeatures
import XCTest

/// キーの一覧（U13 の c）の表が、今のキーの決まりと合う事を見る。決まりを変えて表を直し忘れると落ちる
final class KeyGuideTests: XCTestCase {
    private func extraKey(_ label: String) -> ExtraKey? {
        ExtraKeys.rows.flatMap { $0 }.first { $0.label == label }
    }

    /// 表の行は、画面に出す文そのもの。ここで並びと文を1か所に固定する
    func testTheGuideHasTheDocumentedRows() {
        XCTAssertEqual(KeyGuide.rows, [
            KeyGuide.Row(keys: "入力欄の Return", action: "文字を送る（空なら Enter）"),
            KeyGuide.Row(keys: "入力欄を編集している間の / などの記号と /clear", action: "入力欄に入る（CTRL などの後の記号は、すぐ PC へ）"),
            KeyGuide.Row(keys: "CTRL を上へはじく", action: "Ctrl+C"),
            KeyGuide.Row(keys: "TAB を上へはじく", action: "Shift+Tab"),
            KeyGuide.Row(keys: "ESC を上へはじいて離す", action: "exit と Enter"),
            KeyGuide.Row(keys: "外付けの F12", action: "F12"),
            KeyGuide.Row(keys: "外付けの ⌘+.", action: "Esc"),
            KeyGuide.Row(keys: "入力欄を編集している間の Ctrl+Tab", action: "PC へ届く"),
        ])
    }

    func testCtrlPopupIsCtrlC() {
        XCTAssertEqual(extraKey("CTRL")?.popup, .bytes(Data([3])), "表の「Ctrl+C」は、CTRL の上へはじいた中身と同じ")
    }

    func testTabPopupIsShiftTab() {
        XCTAssertEqual(extraKey("TAB")?.popup, .code(.tab, mods: .shift), "表の「Shift+Tab」は、TAB の上へはじいた中身と同じ")
    }

    func testEscPopupIsExitAndEnterOnRelease() {
        let esc = ExtraKeys.fixedRow.first { $0.label == "ESC" }
        XCTAssertEqual(esc?.popup, .bytes(Data("exit\r".utf8)), "表の「exit と Enter」は、ESC の中身と同じ")
        XCTAssertEqual(esc?.popupOnRelease, true, "表の「離して」は、指を離した時に打つ（取り消せない exit）")
    }

    func testHardwareF12() {
        XCTAssertEqual(HardwareKeyMap.bytes(usage: 69, characters: "", charactersIgnoringModifiers: "", mods: [], cursorApp: false),
                       KeyBytes.code(.f(12), mods: [], cursorApp: false))
    }

    func testHardwareCommandPeriodIsEsc() {
        XCTAssertEqual(HardwareKeyMap.bytes(usage: 55, characters: "UIKeyInputEscape", charactersIgnoringModifiers: ".", mods: [], cursorApp: false),
                       KeyBytes.code(.escape, mods: [], cursorApp: false))
    }

    /// 表の「入力欄を編集している間の Ctrl+Tab → PC へ届く」: 外付けの Ctrl+Tab は、Ctrl 付きの Tab として PC へ行く（入力欄の転送は、App/ の ForwardedTab が Ctrl だけの時に通す）。Return の行は InputLineModelTests の testSubmitEmptySendsExactlyOneEnter が見る
    func testHardwareCtrlTabReachesThePcAsCtrlTab() {
        XCTAssertEqual(HardwareKeyMap.bytes(usage: 43, characters: "\t", charactersIgnoringModifiers: "\t", mods: .ctrl, cursorApp: false),
                       KeyBytes.code(.tab, mods: .ctrl, cursorApp: false))
    }
}
