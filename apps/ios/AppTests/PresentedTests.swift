import XCTest
import SwiftUI
@testable import Ikesu

/// 「閉じた」の受け方（設計 6.1）。出している時の「閉じた」だけを、1回にする
@MainActor final class PresentedTests: XCTestCase {
    /// 出している → 外す（false を書く）→ 閉じた 1回
    func testClosingWhileShownCallsClosedOnce() {
        var shown = true
        var closed = 0
        let binding = Binding.presented({ shown }, closed: { closed += 1; shown = false })
        binding.wrappedValue = false
        XCTAssertEqual(closed, 1)
    }

    /// 出していない時に、遅れて来た「閉じた」は、閉じる処理を呼ばない（0回）
    func testLateCloseWhileNotShownCallsNothing() {
        let shown = false
        var closed = 0
        let binding = Binding.presented({ shown }, closed: { closed += 1 })
        binding.wrappedValue = false
        XCTAssertEqual(closed, 0)
        XCTAssertFalse(shown)
    }

    /// true を書いても何もしない（出すのは、自分のコードだけ）
    func testSettingTrueWhileShownCallsNothing() {
        let shown = true
        var closed = 0
        let binding = Binding.presented({ shown }, closed: { closed += 1 })
        binding.wrappedValue = true
        XCTAssertEqual(closed, 0)
    }

    /// 作った後で値が変わったら、古い Binding も今の値を読む（作った時の値を捕まえない）
    func testOldBindingReadsCurrentValue() {
        var shown = false
        var closed = 0
        let binding = Binding.presented({ shown }, closed: { closed += 1; shown = false })
        XCTAssertFalse(binding.wrappedValue)
        shown = true
        XCTAssertTrue(binding.wrappedValue, "今の値を読む")
        binding.wrappedValue = false
        XCTAssertEqual(closed, 1, "出している値で閉じる")
        XCTAssertFalse(shown)
    }
}
