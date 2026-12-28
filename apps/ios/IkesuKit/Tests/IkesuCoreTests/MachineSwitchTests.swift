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

    /// 確かめの文は、実際に消える物だけを書く（文字・録音・両方）。何も消えない時は文が無い（確かめは出ない）
    func testMessageNamesOnlyWhatIsLost() {
        XCTAssertEqual(MachineSwitch.confirmMessage(inputText: "打ちかけ", voiceOnScreen: false), "切り替えると、打ちかけの文字が消えます")
        XCTAssertEqual(MachineSwitch.confirmMessage(inputText: "", voiceOnScreen: true), "切り替えると、録音が消えます")
        XCTAssertEqual(MachineSwitch.confirmMessage(inputText: "a", voiceOnScreen: true), "切り替えると、打ちかけの文字と録音が消えます")
        XCTAssertNil(MachineSwitch.confirmMessage(inputText: "", voiceOnScreen: false), "何も消えないなら文は無い")
    }

    /// 文が有る時だけ確かめる（needsConfirm と同じ条件。両方が食い違わない）
    func testMessageExistsExactlyWhenConfirmIsNeeded() {
        for text in ["", "a"] {
            for voice in [false, true] {
                XCTAssertEqual(MachineSwitch.confirmMessage(inputText: text, voiceOnScreen: voice) != nil,
                               MachineSwitch.needsConfirm(inputText: text, voiceOnScreen: voice))
            }
        }
    }
}
