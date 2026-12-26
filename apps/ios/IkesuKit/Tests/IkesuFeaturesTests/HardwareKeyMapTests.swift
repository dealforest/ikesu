import XCTest
@testable import IkesuFeatures
import IkesuCore

/// 外付けキーの表（HID の使い方の番号 → PC へ送るバイト）と、くり返すかの決まり
final class HardwareKeyMapTests: XCTestCase {
    private func bytes(_ usage: Int, _ chars: String = "", _ ignoring: String = "", _ mods: KeyMods = [], cursorApp: Bool = false) -> Data? {
        HardwareKeyMap.bytes(usage: usage, characters: chars, charactersIgnoringModifiers: ignoring, mods: mods, cursorApp: cursorApp)
    }

    func testArrowKeysNormalMode() {
        XCTAssertEqual(bytes(82), Data([0x1B, 0x5B, 0x41]), "上")
        XCTAssertEqual(bytes(81), Data([0x1B, 0x5B, 0x42]), "下")
        XCTAssertEqual(bytes(79), Data([0x1B, 0x5B, 0x43]), "右")
        XCTAssertEqual(bytes(80), Data([0x1B, 0x5B, 0x44]), "左")
    }

    func testArrowKeysApplicationMode() {
        XCTAssertEqual(bytes(82, cursorApp: true), Data([0x1B, 0x4F, 0x41]), "上（アプリ用の並び）")
    }

    func testNavigationKeys() {
        XCTAssertNotNil(bytes(74), "Home")
        XCTAssertNotNil(bytes(77), "End")
        XCTAssertNotNil(bytes(75), "PageUp")
        XCTAssertNotNil(bytes(78), "PageDown")
        XCTAssertNotNil(bytes(73), "Insert")
    }

    func testEscapeTabEnterBackspaceDelete() {
        XCTAssertEqual(bytes(41), Data([0x1B]), "Esc")
        XCTAssertEqual(bytes(43), Data([0x09]), "Tab")
        XCTAssertEqual(bytes(40), Data([0x0D]), "Enter")
        XCTAssertEqual(bytes(88), Data([0x0D]), "テンキーの Enter")
        XCTAssertEqual(bytes(42), Data([0x7F]), "Backspace")
        XCTAssertNotNil(bytes(76), "Delete")
    }

    func testFunctionKeysMapByNumber() {
        XCTAssertNotNil(bytes(58), "F1")
        XCTAssertNotNil(bytes(69), "F12")
        XCTAssertNotEqual(bytes(58), bytes(59), "F1 と F2 は違う")
    }

    func testModifierOnlyUsageGivesNothing() {
        for usage in 224...231 {
            XCTAssertNil(bytes(usage, "", ""), "usage \(usage)")
        }
    }

    func testCtrlWithLetterSendsControlByte() {
        XCTAssertEqual(bytes(4, "\u{01}", "a", .ctrl), Data([0x01]), "Ctrl+A")
    }

    func testMetaWithLetterSendsTextWithMods() {
        // Command は PC へ送らないキー（repeats でも false）。文字は charactersIgnoringModifiers から
        XCTAssertEqual(bytes(4, "a", "a", .meta), KeyBytes.text("a", mods: .meta))
    }

    func testAltPrefixedControlCharacter() {
        XCTAssertEqual(bytes(4, "\u{01}", "a", [.ctrl, .alt]), Data([0x1B, 0x01]), "Alt は ESC を前につける")
    }

    func testPrintableCharacterSendsCharacters() {
        XCTAssertEqual(bytes(4, "あ", "あ", []), Data("あ".utf8))
        XCTAssertEqual(bytes(4, "A", "a", .shift), Data("A".utf8), "Shift は、文字（characters）をそのまま送る")
    }

    func testEmptyOrPrivateCharactersGiveNothing() {
        XCTAssertNil(bytes(4, "", "a", []), "文字が空")
        XCTAssertNil(bytes(4, "UIKeyInputUp", "a", []), "UIKeyInput で始まる（Esc 以外）")
        XCTAssertEqual(bytes(4, "UIKeyInputEscape", "a", []), Data([0x1B]), "Esc の印は ESC")
        XCTAssertNil(bytes(4, "\u{7F}", "a", []), "制御の1文字")
    }

    func testRepeatsOnlyForRepeatableKeys() {
        XCTAssertTrue(HardwareKeyMap.repeats(usage: 82, mods: []), "矢印はくり返す")
        XCTAssertTrue(HardwareKeyMap.repeats(usage: 4, mods: []), "文字はくり返す")
        XCTAssertFalse(HardwareKeyMap.repeats(usage: 4, mods: .meta), "Command はくり返さない")
        XCTAssertFalse(HardwareKeyMap.repeats(usage: 224, mods: []), "修飾キーはくり返さない")
        XCTAssertFalse(HardwareKeyMap.repeats(usage: 231, mods: []), "修飾キーはくり返さない（右 Command）")
    }

    func testModifierUsagesWithCharactersGiveNothing() {
        for usage in 224...231 {
            XCTAssertNil(bytes(usage, "a", "a", []), "修飾キーは、文字があっても送らない（usage \(usage)）")
        }
    }
}
