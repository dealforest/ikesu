import XCTest
import IkesuCore

// VoiceText の試験。期待値は Android の VoiceInputTest.kt（append）と ScreenActivity.kt:1065 の置換（forTyping）に合わせる。
final class VoiceTextTests: XCTestCase {
    // append: 入力欄の今の文に、声の文字を続ける（VoiceInput.kt:110-116）
    func testAppendPutsTextOnEmptyField() {
        XCTAssertEqual(VoiceText.append(existing: "", spoken: "進めて"), "進めて")
    }

    func testAppendStartsNewLineAfterTypedText() {
        XCTAssertEqual(VoiceText.append(existing: "メモ", spoken: "進めて"), "メモ\n進めて")
    }

    func testAppendDoesNotDoubleNewLine() {
        XCTAssertEqual(VoiceText.append(existing: "メモ\n", spoken: "進めて"), "メモ\n進めて")
    }

    func testAppendKeepsExistingWhenSpokenIsEmpty() {
        XCTAssertEqual(VoiceText.append(existing: "メモ", spoken: ""), "メモ")
    }

    func testAppendAddsNoNewLineAfterSpace() {
        XCTAssertEqual(VoiceText.append(existing: "メモ ", spoken: "進めて"), "メモ 進めて")
    }

    func testAppendTreatsBlankExistingAsEmpty() {
        XCTAssertEqual(VoiceText.append(existing: " \n\t", spoken: "進めて"), "進めて")
    }

    func testAppendTreatsNoBreakSpaceAsBlankLikeKotlin() {
        // Kotlin の isBlank は、改行しない空白（U+00A0）と U+001C も空白に数える
        XCTAssertEqual(VoiceText.append(existing: "\u{A0}\u{1C}", spoken: "進めて"), "進めて")
        XCTAssertEqual(VoiceText.append(existing: "\u{85}", spoken: "進めて"), "\u{85}\n進めて")
    }

    func testAppendHandlesCRLFEnding() {
        // Swift の文字列では \r\n が1文字なので、末尾は文字の列で見る（Android の endsWith("\n") と同じ結果）
        XCTAssertEqual(VoiceText.append(existing: "メモ\r\n", spoken: "進めて"), "メモ\r\n進めて")
    }

    // forTyping: 改行・タブの並びは空白1つに替え、ほかの制御文字を除く（ScreenActivity.kt:1065）
    func testForTypingReplacesLineBreakWithSpace() {
        XCTAssertEqual(VoiceText.forTyping("hello\nworld"), "hello world")
    }

    func testForTypingCollapsesRunOfTabAndLineBreakToOneSpace() {
        XCTAssertEqual(VoiceText.forTyping("a\t\n b"), "a  b")
    }

    func testForTypingCollapsesCRLFToOneSpace() {
        XCTAssertEqual(VoiceText.forTyping("a\r\n\r\nb"), "a b")
    }

    func testForTypingReplacesEachRunSeparately() {
        XCTAssertEqual(VoiceText.forTyping("a\tb\nc\rd"), "a b c d")
        // 間にほかの制御文字があれば、別の並びとして数える（並びを替えてから、制御文字を除くため）
        XCTAssertEqual(VoiceText.forTyping("a\n\u{01}\nb"), "a  b")
    }

    func testForTypingRemovesOtherControlCharacters() {
        XCTAssertEqual(VoiceText.forTyping("a\u{01}b\u{1B}c\u{7F}d"), "abcd")
    }

    func testForTypingKeepsPlainTextAsIs() {
        XCTAssertEqual(VoiceText.forTyping("進めて OK?"), "進めて OK?")
    }

    func testForTypingReturnsEmptyForOnlyControlCharacters() {
        XCTAssertEqual(VoiceText.forTyping("\u{01}\u{02}"), "")
    }

    func testForTypingKeepsEmptyText() {
        XCTAssertEqual(VoiceText.forTyping(""), "")
    }
}
