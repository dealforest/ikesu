import IkesuCore
import XCTest

/// 一覧で PC を替える前の確かめ（U10）。打ちかけの文字、または端末への声が画面に残っていれば、確かめる
final class MachineSwitchTests: XCTestCase {
    func testNothingOnScreenNeedsNoConfirm() {
        XCTAssertFalse(MachineSwitch.needsConfirm(inputText: "", voiceOnScreen: false))
    }

    func testTypedTextNeedsConfirm() {
        XCTAssertTrue(MachineSwitch.needsConfirm(inputText: "打ちかけ", voiceOnScreen: false))
    }

    func testTerminalVoiceOnScreenNeedsConfirm() {
        XCTAssertTrue(MachineSwitch.needsConfirm(inputText: "", voiceOnScreen: true), "準備中・録音中・文字にしている間は、呼び出し側がこの値を true にする")
    }

    func testBothNeedConfirmOnce() {
        XCTAssertTrue(MachineSwitch.needsConfirm(inputText: "a", voiceOnScreen: true))
    }
}
