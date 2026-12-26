import IkesuCore
import XCTest

// UnicodeWidth.kt の移し替え（Kotlin に専用の試験は無いので、範囲の境目を直接比べる）。
final class UnicodeWidthTests: XCTestCase {
    func testAsciiAndControls() {
        XCTAssertEqual(UnicodeWidth.width(0x41), 1)      // A
        XCTAssertEqual(UnicodeWidth.width(0x20), 1)      // 空白
        XCTAssertEqual(UnicodeWidth.width(0x00), 0)
        XCTAssertEqual(UnicodeWidth.width(0x1F), 0)      // 制御文字の上限
        XCTAssertEqual(UnicodeWidth.width(0x7F), 0)      // DEL
        XCTAssertEqual(UnicodeWidth.width(0x9F), 0)      // C1 制御の上限
        XCTAssertEqual(UnicodeWidth.width(0xA0), 1)      // NBSP は 1 マス
        XCTAssertEqual(UnicodeWidth.width(0x07), 0)      // BEL
    }

    func testZeroWidthMarksAndFormatCharacters() {
        XCTAssertEqual(UnicodeWidth.width(0x0301), 0)    // 結合文字
        XCTAssertEqual(UnicodeWidth.width(0x200B), 0)    // ZWSP
        XCTAssertEqual(UnicodeWidth.width(0x200F), 0)
        XCTAssertEqual(UnicodeWidth.width(0x202A), 0)
        XCTAssertEqual(UnicodeWidth.width(0x2060), 0)
        XCTAssertEqual(UnicodeWidth.width(0x2065), 0)    // 未割り当てだが、0x2060...0x206F の範囲（Kotlin と同じ）
        XCTAssertEqual(UnicodeWidth.width(0xFEFF), 0)    // BOM
        XCTAssertEqual(UnicodeWidth.width(0xFE0F), 0)    // 絵文字の選択子
        XCTAssertEqual(UnicodeWidth.width(0xE0100), 0)
        XCTAssertEqual(UnicodeWidth.width(0x1160), 0)    // 中性の Hangul 中間字
        XCTAssertEqual(UnicodeWidth.width(0xD7B0), 0)
        XCTAssertEqual(UnicodeWidth.width(0xD800), 0)    // 代理（単独の代理は 0）
    }

    func testWideCharacters() {
        XCTAssertEqual(UnicodeWidth.width(0x6F22), 2)    // 漢
        XCTAssertEqual(UnicodeWidth.width(0x3042), 2)    // あ
        XCTAssertEqual(UnicodeWidth.width(0xFF21), 2)    // 全角 A
        XCTAssertEqual(UnicodeWidth.width(0x1100), 2)    // Hangul 先頭字
        XCTAssertEqual(UnicodeWidth.width(0x1F600), 2)   // 😀
        XCTAssertEqual(UnicodeWidth.width(0x231A), 2)    // ⌚
        XCTAssertEqual(UnicodeWidth.width(0x2614), 2)    // ☔
        XCTAssertEqual(UnicodeWidth.width(0x20000), 2)
    }

    func testNarrowSymbolsAroundWideRanges() {
        XCTAssertEqual(UnicodeWidth.width(0x2615 + 1), 1)   // 2616 は狭い
        XCTAssertEqual(UnicodeWidth.width(0x2010), 1)       // 罫線の外の記号
        XCTAssertEqual(UnicodeWidth.width(0x2500), 1)       // ─ は 1 マス
        XCTAssertEqual(UnicodeWidth.width(0x2502), 1)       // │ は 1 マス
    }
}
