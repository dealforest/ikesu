import Foundation
import XCTest
import IkesuCore

// KeyBytes の試験。期待値は Android の KeyBytesTest.kt（KT/KeyBytesTest.kt）と、同じ入力・同じ出力。
// Kotlin の KEYCODE_* は TermKey に読み替えた。出るバイト列は1バイトも変えていない。
final class KeyBytesTests: XCTestCase {
    private func str(_ d: Data?) -> String? { d.map { String(decoding: $0, as: UTF8.self) } }
    private func bytes(_ d: Data?) -> [UInt8]? { d.map { [UInt8]($0) } }

    // MARK: text（1文字のキー + 修飾キー）

    func testPlainTextGoesAsIs() {
        XCTAssertEqual(str(KeyBytes.text("ls", mods: [])), "ls")
    }

    func testCtrlTurnsLettersIntoControlBytes() {
        XCTAssertEqual(bytes(KeyBytes.text("c", mods: .ctrl)), [3])
        XCTAssertEqual(bytes(KeyBytes.text("t", mods: .ctrl)), [20])
        XCTAssertEqual(bytes(KeyBytes.text("C", mods: .ctrl)), [3])
        XCTAssertEqual(bytes(KeyBytes.text(" ", mods: .ctrl)), [0])
    }

    func testCtrlSpecialCharacters() {
        // '@' は 0x40、'[' は 0x5B、'?' は 0x7F（削除）。範囲 '@'...'_' の両端を見る。
        XCTAssertEqual(bytes(KeyBytes.text("@", mods: .ctrl)), [0])
        XCTAssertEqual(bytes(KeyBytes.text("[", mods: .ctrl)), [0x1B])
        XCTAssertEqual(bytes(KeyBytes.text("_", mods: .ctrl)), [0x1F])
        XCTAssertEqual(bytes(KeyBytes.text("?", mods: .ctrl)), [0x7F])
    }

    func testCtrlOutsideRangeKeepsTheCharacter() {
        // 範囲の外（'`' は 0x60 で、'_' の次）と、非 ASCII は、Ctrl があっても文字のまま。
        XCTAssertEqual(str(KeyBytes.text("`", mods: .ctrl)), "`")
        XCTAssertEqual(str(KeyBytes.text("é", mods: .ctrl)), "é")
    }

    func testShiftAndAlt() {
        XCTAssertEqual(str(KeyBytes.text("a", mods: .shift)), "A")
        XCTAssertEqual(str(KeyBytes.text("1", mods: .shift)), "1")
        XCTAssertEqual(str(KeyBytes.text("x", mods: .alt)), "\u{1B}x")
    }

    func testAltWithCtrlPutsEscapeFirst() {
        XCTAssertEqual(bytes(KeyBytes.text("c", mods: [.ctrl, .alt])), [0x1B, 3])
    }

    func testCommandIsSentAsKittySuper() {
        XCTAssertEqual(str(KeyBytes.text("v", mods: .meta)), "\u{1B}[118;9u")
        XCTAssertEqual(str(KeyBytes.text("V", mods: .meta)), "\u{1B}[118;9u")
        XCTAssertEqual(str(KeyBytes.text("c", mods: [.meta, .ctrl])), "\u{1B}[99;13u")
    }

    func testMultiCharacterTextIgnoresModifiers() {
        // 1文字でない（2文字・空）ときは、修飾キーを見ないで、そのまま送る。
        XCTAssertEqual(str(KeyBytes.text("ab", mods: .ctrl)), "ab")
        XCTAssertEqual(str(KeyBytes.text("ab", mods: .meta)), "ab")
        XCTAssertEqual(str(KeyBytes.text("", mods: .ctrl)), "")
    }

    // MARK: code（特別なキー）

    func testCommandArrowAndSpecialKeys() {
        XCTAssertEqual(str(KeyBytes.code(.up, mods: .meta, cursorApp: false)), "\u{1B}[1;9A")
        XCTAssertEqual(str(KeyBytes.code(.down, mods: .meta, cursorApp: false)), "\u{1B}[1;9B")
        XCTAssertEqual(str(KeyBytes.code(.right, mods: .meta, cursorApp: false)), "\u{1B}[1;9C")
        XCTAssertEqual(str(KeyBytes.code(.left, mods: .meta, cursorApp: false)), "\u{1B}[1;9D")
        XCTAssertEqual(str(KeyBytes.code(.enter, mods: .meta, cursorApp: false)), "\u{1B}[13;9u")
        XCTAssertEqual(str(KeyBytes.code(.tab, mods: .meta, cursorApp: false)), "\u{1B}[9;9u")
        XCTAssertEqual(str(KeyBytes.code(.backspace, mods: .meta, cursorApp: false)), "\u{1B}[127;9u")
        XCTAssertEqual(str(KeyBytes.code(.escape, mods: .meta, cursorApp: false)), "\u{1B}[27;9u")
    }

    func testCommandOnAKeyWithoutSuperFormIsNil() {
        // ⌘ と組める形が無いキー（Home・F1）は、送るものが無い（nil）。
        XCTAssertNil(KeyBytes.code(.home, mods: .meta, cursorApp: false))
        XCTAssertNil(KeyBytes.code(.f(1), mods: .meta, cursorApp: false))
    }

    func testCtrlTabKeepsItsModifier() {
        XCTAssertEqual(str(KeyBytes.code(.tab, mods: .ctrl, cursorApp: false)), "\u{1B}[9;5u")
        XCTAssertEqual(str(KeyBytes.code(.tab, mods: [.ctrl, .shift], cursorApp: false)), "\u{1B}[9;6u")
        XCTAssertEqual(str(KeyBytes.code(.tab, mods: [], cursorApp: false)), "\t")
        XCTAssertEqual(str(KeyBytes.code(.tab, mods: .shift, cursorApp: false)), "\u{1B}[Z")
        XCTAssertEqual(str(KeyBytes.code(.tab, mods: .alt, cursorApp: false)), "\u{1B}\t")
        XCTAssertEqual(str(KeyBytes.code(.tab, mods: [.alt, .shift], cursorApp: false)), "\u{1B}[9;4u")
    }

    func testShiftEnterIsCSIU() {
        // ⇧ を待っていて ⏎ を押した列（ikesu の空の ⏎ に、待っている修飾キーを付ける）。
        XCTAssertEqual(str(KeyBytes.code(.enter, mods: .shift, cursorApp: false)), "\u{1B}[13;2u")
        XCTAssertEqual(str(KeyBytes.code(.enter, mods: [], cursorApp: false)), "\r")
        XCTAssertEqual(str(KeyBytes.code(.enter, mods: .alt, cursorApp: false)), "\u{1B}\r")
        XCTAssertEqual(str(KeyBytes.code(.enter, mods: .ctrl, cursorApp: false)), "\u{1B}[13;5u")
    }

    func testBackspaceVariants() {
        XCTAssertEqual(bytes(KeyBytes.code(.backspace, mods: [], cursorApp: false)), [0x7F])
        XCTAssertEqual(bytes(KeyBytes.code(.backspace, mods: .alt, cursorApp: false)), [27, 0x7F])
        XCTAssertEqual(bytes(KeyBytes.code(.backspace, mods: .ctrl, cursorApp: false)), [0x08])
        XCTAssertEqual(str(KeyBytes.code(.backspace, mods: .shift, cursorApp: false)), "\u{1B}[127;2u")
    }

    func testEscapeVariants() {
        XCTAssertEqual(bytes(KeyBytes.code(.escape, mods: [], cursorApp: false)), [27])
        XCTAssertEqual(bytes(KeyBytes.code(.escape, mods: .alt, cursorApp: false)), [27, 27])
        XCTAssertEqual(bytes(KeyBytes.code(.escape, mods: .ctrl, cursorApp: false)), [27])
    }

    func testNavigationAndFunctionKeysEncodeWithoutTermux() {
        XCTAssertEqual(str(KeyBytes.code(.up, mods: [], cursorApp: false)), "\u{1B}[A")
        XCTAssertEqual(str(KeyBytes.code(.up, mods: [], cursorApp: true)), "\u{1B}OA")
        for (key, letter) in [(TermKey.down, "B"), (.right, "C"), (.left, "D"), (.home, "H"), (.end, "F")] {
            XCTAssertEqual(str(KeyBytes.code(key, mods: [], cursorApp: false)), "\u{1B}[\(letter)")
            XCTAssertEqual(str(KeyBytes.code(key, mods: [], cursorApp: true)), "\u{1B}O\(letter)")
        }
        XCTAssertEqual(str(KeyBytes.code(.down, mods: .shift, cursorApp: false)), "\u{1B}[1;2B")
        XCTAssertEqual(str(KeyBytes.code(.right, mods: .ctrl, cursorApp: true)), "\u{1B}[1;5C")
        XCTAssertEqual(str(KeyBytes.code(.home, mods: [], cursorApp: false)), "\u{1B}[H")
        XCTAssertEqual(str(KeyBytes.code(.end, mods: [], cursorApp: true)), "\u{1B}OF")
        XCTAssertEqual(str(KeyBytes.code(.insert, mods: [], cursorApp: false)), "\u{1B}[2~")
        XCTAssertEqual(str(KeyBytes.code(.pageUp, mods: [], cursorApp: false)), "\u{1B}[5~")
        XCTAssertEqual(str(KeyBytes.code(.pageDown, mods: [], cursorApp: false)), "\u{1B}[6~")
        XCTAssertEqual(str(KeyBytes.code(.delete, mods: [], cursorApp: false)), "\u{1B}[3~")
        XCTAssertEqual(str(KeyBytes.code(.f(12), mods: [], cursorApp: false)), "\u{1B}[24~")
    }

    func testFunctionKeyTable() {
        // F1〜F4 は SS3 の P Q R S。F5〜F12 は ~ の前の番号が 15, 17, 18, 19, 20, 21, 23, 24。
        XCTAssertEqual(str(KeyBytes.code(.f(1), mods: [], cursorApp: false)), "\u{1B}OP")
        XCTAssertEqual(str(KeyBytes.code(.f(2), mods: [], cursorApp: false)), "\u{1B}OQ")
        XCTAssertEqual(str(KeyBytes.code(.f(3), mods: [], cursorApp: false)), "\u{1B}OR")
        XCTAssertEqual(str(KeyBytes.code(.f(4), mods: [], cursorApp: false)), "\u{1B}OS")
        XCTAssertEqual(str(KeyBytes.code(.f(5), mods: [], cursorApp: false)), "\u{1B}[15~")
        XCTAssertEqual(str(KeyBytes.code(.f(6), mods: [], cursorApp: false)), "\u{1B}[17~")
        XCTAssertEqual(str(KeyBytes.code(.f(7), mods: [], cursorApp: false)), "\u{1B}[18~")
        XCTAssertEqual(str(KeyBytes.code(.f(8), mods: [], cursorApp: false)), "\u{1B}[19~")
        XCTAssertEqual(str(KeyBytes.code(.f(9), mods: [], cursorApp: false)), "\u{1B}[20~")
        XCTAssertEqual(str(KeyBytes.code(.f(10), mods: [], cursorApp: false)), "\u{1B}[21~")
        XCTAssertEqual(str(KeyBytes.code(.f(11), mods: [], cursorApp: false)), "\u{1B}[23~")
        XCTAssertEqual(str(KeyBytes.code(.f(12), mods: [], cursorApp: false)), "\u{1B}[24~")
    }

    func testFunctionKeysOutsideTheTableAreNil() {
        // F0 と F13 は表に無い（上の境界の1つ外）。
        XCTAssertNil(KeyBytes.code(.f(0), mods: [], cursorApp: false))
        XCTAssertNil(KeyBytes.code(.f(13), mods: [], cursorApp: false))
    }

    func testModifiedNavigationUsesParameters() {
        // 修飾キーが付くと、カーソル応用モードに関係なく、修飾の番号つきの形になる。
        XCTAssertEqual(str(KeyBytes.code(.up, mods: .alt, cursorApp: true)), "\u{1B}[1;3A")
        XCTAssertEqual(str(KeyBytes.code(.pageUp, mods: .shift, cursorApp: false)), "\u{1B}[5;2~")
        XCTAssertEqual(str(KeyBytes.code(.f(1), mods: .shift, cursorApp: false)), "\u{1B}[1;2P")
    }

    // MARK: マウス・貼り付け

    func testClickIsAnSGRPressAndRelease() {
        XCTAssertEqual(str(KeyBytes.click(col: 5, row: 7)), "\u{1B}[<0;5;7M\u{1B}[<0;5;7m")
        XCTAssertEqual(str(KeyBytes.click(col: 5, row: 7, button: 2)), "\u{1B}[<2;5;7M\u{1B}[<2;5;7m")
    }

    func testWheelIsAnSGRPress() {
        XCTAssertEqual(str(KeyBytes.wheel(up: true, col: 5, row: 7)), "\u{1B}[<64;5;7M")
        XCTAssertEqual(str(KeyBytes.wheel(up: false, col: 5, row: 7)), "\u{1B}[<65;5;7M")
    }

    func testPasteIsBracketedAndDropsEscapes() {
        XCTAssertEqual(str(KeyBytes.paste("a\u{1B}b")), "\u{1B}[200~ab\u{1B}[201~")
    }

    func testPasteDropsEscapeEvenBeforeACombiningCharacter() {
        for mark in ["\u{301}", "\u{FE0F}", "\u{20E3}", "\u{200D}"] {
            XCTAssertEqual([UInt8](KeyBytes.paste("a\u{1B}\(mark)[201~b")),
                           [UInt8]("\u{1B}[200~a".utf8) + [UInt8]("\(mark)[201~b\u{1B}[201~".utf8))
        }
    }

    func testPasteIsOneBlockWithJapaneseText() {
        // 日本語と ESC を1つ混ぜた文字: 始まりの印と終わりの印が1つずつ、間が ESC を除いた元の文字。
        let data = KeyBytes.paste("日本語\u{1B}テキスト\nあ")
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(text, "\u{1B}[200~日本語テキスト\nあ\u{1B}[201~")
        XCTAssertEqual(text.components(separatedBy: "\u{1B}[200~").count - 1, 1)
        XCTAssertEqual(text.components(separatedBy: "\u{1B}[201~").count - 1, 1)
    }

    // MARK: 修飾キーの数（KeyMods の値は Kotlin の SHIFT・ALT・CTRL・SUPER と同じ）

    func testKeyModsValuesMatchKotlin() {
        XCTAssertEqual(KeyMods.shift.rawValue, 1)
        XCTAssertEqual(KeyMods.alt.rawValue, 2)
        XCTAssertEqual(KeyMods.ctrl.rawValue, 4)
        XCTAssertEqual(KeyMods.meta.rawValue, 8)
        XCTAssertEqual(KeyMods(rawValue: 5), [.shift, .ctrl])
    }
}
