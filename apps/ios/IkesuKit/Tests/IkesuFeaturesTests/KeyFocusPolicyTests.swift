import XCTest
@testable import IkesuFeatures

/// 外付けキーを PC へ送るかの決まり（KeyFocusPolicy）と、短いシートの選び方（ShortSheet）
final class KeyFocusPolicyTests: XCTestCase {
    func testCaptureOnlyWhenOperableAndNotPresenting() {
        XCTAssertTrue(KeyFocusPolicy.shouldCaptureHardwareKeys(screenOperable: true, presenting: false))
        XCTAssertFalse(KeyFocusPolicy.shouldCaptureHardwareKeys(screenOperable: true, presenting: true), "シートが出ている間は送らない")
        XCTAssertFalse(KeyFocusPolicy.shouldCaptureHardwareKeys(screenOperable: false, presenting: false), "操作できない間は送らない")
        XCTAssertFalse(KeyFocusPolicy.shouldCaptureHardwareKeys(screenOperable: false, presenting: true))
    }

    func testCtrlTabForwardedOnlyFromTerminalInput() {
        XCTAssertTrue(KeyFocusPolicy.forwardsCtrlTab(focus: .terminalInput))
        for f in [KeyFocusPolicy.Focus.none, .comment, .settings, .dialog] {
            XCTAssertFalse(KeyFocusPolicy.forwardsCtrlTab(focus: f), "\(f)")
        }
    }

    func testTerminalShrinksForKeyboardRule() {
        XCTAssertTrue(KeyFocusPolicy.shrinksTerminalForKeyboard(inputFocused: true, commentFocused: false, compactWidth: true))
        XCTAssertTrue(KeyFocusPolicy.shrinksTerminalForKeyboard(inputFocused: true, commentFocused: false, compactWidth: false))
        XCTAssertTrue(KeyFocusPolicy.shrinksTerminalForKeyboard(inputFocused: false, commentFocused: true, compactWidth: false), "広い幅のコメント欄は縮める")
        XCTAssertFalse(KeyFocusPolicy.shrinksTerminalForKeyboard(inputFocused: false, commentFocused: true, compactWidth: true), "狭い幅のコメント欄は縮めない（シートが隠す）")
        XCTAssertFalse(KeyFocusPolicy.shrinksTerminalForKeyboard(inputFocused: false, commentFocused: false, compactWidth: false))
    }

    func testShortSheetPriorityNativeFirst() {
        XCTAssertEqual(ShortSheet.resolve(native: true, longPress: true, paneText: true, machines: true), .native)
    }

    func testShortSheetThenLongPressPaneTextMachines() {
        XCTAssertEqual(ShortSheet.resolve(native: false, longPress: true, paneText: true, machines: true), .longPress)
        XCTAssertEqual(ShortSheet.resolve(native: false, longPress: false, paneText: true, machines: true), .paneText)
        XCTAssertEqual(ShortSheet.resolve(native: false, longPress: false, paneText: false, machines: true), .machines)
    }

    func testShortSheetNilWhenNothingShown() {
        XCTAssertNil(ShortSheet.resolve(native: false, longPress: false, paneText: false, machines: false))
    }
}
