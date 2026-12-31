import IkesuCore
import XCTest

/// 一覧で PC を替える前の確かめ（U10）。打ちかけの文字、または端末への声が画面に残っていれば、確かめる。
/// 確かめるかどうかは、確かめの文が有るかで決まる（文が無い時は確かめない）。
final class MachineSwitchTests: XCTestCase {
    func testNothingOnScreenHasNoMessageSoNoConfirm() {
        XCTAssertNil(MachineSwitch.confirmMessage(inputText: "", voiceOnScreen: false))
    }

    func testTypedTextOnlyAsksAboutTheText() {
        XCTAssertEqual(MachineSwitch.confirmMessage(inputText: "打ちかけ", voiceOnScreen: false), "切り替えると、打ちかけの文字が消えます")
    }

    func testTerminalVoiceOnlyAsksAboutTheRecording() {
        XCTAssertEqual(MachineSwitch.confirmMessage(inputText: "", voiceOnScreen: true), "切り替えると、録音が消えます", "準備中・録音中・文字にしている間は、呼び出し側がこの値を true にする")
    }

    func testBothAskOnceAboutBoth() {
        XCTAssertEqual(MachineSwitch.confirmMessage(inputText: "a", voiceOnScreen: true), "切り替えると、打ちかけの文字と録音が消えます")
    }

    /// 確かめの文は、実際に消える物だけを書く（文字・録音・両方）。何も消えない時は文が無い（確かめは出ない）
    func testMessageNamesOnlyWhatIsLost() {
        XCTAssertEqual(MachineSwitch.confirmMessage(inputText: "打ちかけ", voiceOnScreen: false), "切り替えると、打ちかけの文字が消えます")
        XCTAssertEqual(MachineSwitch.confirmMessage(inputText: "", voiceOnScreen: true), "切り替えると、録音が消えます")
        XCTAssertEqual(MachineSwitch.confirmMessage(inputText: "a", voiceOnScreen: true), "切り替えると、打ちかけの文字と録音が消えます")
        XCTAssertNil(MachineSwitch.confirmMessage(inputText: "", voiceOnScreen: false), "何も消えないなら文は無い")
    }

    /// 4通り（文字の有無 × 声の有無）のそれぞれで、確かめの文が有るか（有る時だけ確かめる）
    func testFourCombinationsAskExactlyWhenSomethingIsLost() {
        XCTAssertNil(MachineSwitch.confirmMessage(inputText: "", voiceOnScreen: false), "何も無い → 文が無い（確かめない）")
        XCTAssertNotNil(MachineSwitch.confirmMessage(inputText: "打ちかけ", voiceOnScreen: false), "文字だけ → 文が有る（確かめる）")
        XCTAssertNotNil(MachineSwitch.confirmMessage(inputText: "", voiceOnScreen: true), "声だけ → 文が有る（確かめる）")
        XCTAssertNotNil(MachineSwitch.confirmMessage(inputText: "打ちかけ", voiceOnScreen: true), "両方 → 文が有る（確かめる）")
    }
}
