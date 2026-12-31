#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuFeatures
import IkesuProtocol

/// 登録の段階（計画 2.6 の2つの表）。表の行を、モデルの状態のまま渡して、出す段階を見る。
/// 取り消し・肯定が1回・押せる大きさ・準備の間の押せなさは、ボタンを押す UI テスト（S01・S08・S15）が見る。
@MainActor final class PairingStageTests: XCTestCase {
    typealias Stage = AddMachineView.Stage

    private let machine = Machine(id: "machine-one", name: "自宅Mac", relay: "https://relay.example",
                                  room: "", bridge: "", device: "", tag: "", permissions: [])

    // QR の表（PairingModel.Step）
    func testQRTableRowsGiveTheirStage() {
        let rows: [(PairingModel.Step, Stage)] = [
            (.idle, .form),
            (.unavailable("読めません"), .form),
            (.cameraDenied, .form),
            (.scanning, .scanning),
            (.confirmPC(name: "自宅Mac", fingerprint: "ab:cd"), .confirmQR(name: "自宅Mac", fingerprint: "ab:cd")),
            (.connecting, .progress),
            (.confirmSAS("123456"), .progress),
            (.failed("断られました"), .form),
            (.done, .form),
        ]
        for (step, want) in rows {
            XCTAssertEqual(AddMachineView.stage(step: step, paste: .none), want, "QR の行: \(step)")
        }
    }

    // 貼り付けの表（SettingsModel.PasteResult）
    func testPasteTableRowsGiveTheirStage() {
        XCTAssertEqual(AddMachineView.stage(step: .idle, paste: .none), .form, "貼り付け: 何も無い")
        XCTAssertEqual(AddMachineView.stage(step: .idle, paste: .invalid("形が違います")), .form, "貼り付け: 断られた（欄の文字は残る）")
        XCTAssertEqual(AddMachineView.stage(step: .idle, paste: .confirm(machine, fingerprint: "ab:cd")),
                       .confirmPaste(name: "自宅Mac", fingerprint: "ab:cd"), "貼り付け: 照合の面")
    }

    // QR の照合が出ている間は、貼り付けの照合より先に QR の段階
    func testPairingStepWinsOverPaste() {
        XCTAssertEqual(AddMachineView.stage(step: .scanning, paste: .confirm(machine, fingerprint: "ab:cd")), .scanning)
        XCTAssertEqual(AddMachineView.stage(step: .confirmPC(name: "自宅Mac", fingerprint: "ab:cd"), paste: .confirm(machine, fingerprint: "ef:01")),
                       .confirmQR(name: "自宅Mac", fingerprint: "ab:cd"))
    }

    // 照合の面は、肯定のボタンを1つだけ持つ（QR と貼り付けで同じ部品。取り消しは帯の左の1つで、この面には無い）
    func testConfirmFaceHasOneConfirmButton() async throws {
        var confirmed = 0
        let window = try mountForTest(PairingCheck(title: "この PC を登録しますか？", name: "自宅Mac", fingerprint: "ab:cd",
                                                   note: "確かめてください。", confirmTitle: "登録する",
                                                   confirmID: "pairing.confirm", onConfirm: { confirmed += 1 },
                                                   clock: FakeClock()))
        defer { window.isHidden = true }
        let mark = await testMarkAppears("mark.pairing.check.confirm", in: window)
        XCTAssertNotNil(mark, "照合の面に肯定のボタンが出る")
        XCTAssertEqual(findMarks("mark.pairing.check.confirm", in: window).count, 1, "肯定のボタンは1つ")
    }

    /// 指紋を見せ終える（600ms）まで、肯定は押せない。押しても登録されない。時間が来たら、ちょうど1回押せる。
    /// 時計は箱に入れ、試験が進める（本物の時間は待たない）
    func testConfirmIsDisabledUntilTheSettleTimeHasPassed() async throws {
        let clock = FakeClock()
        let taps = TapCount()
        let window = try mountForTest(PairingCheck(title: "この PC を登録しますか？", name: "自宅Mac", fingerprint: "ab:cd",
                                                   note: "確かめてください。", confirmTitle: "登録する",
                                                   confirmID: "pairing.confirm", onConfirm: { taps.count += 1 },
                                                   clock: clock), category: .large)
        defer { window.isHidden = true }
        try await clock.untilWaiting(1)              // 見せ始めの待ちが始まった
        let early = await confirmIsEnabled(in: window)
        XCTAssertEqual(early, false, "見せ終える前に、肯定が押せる")
        _ = await testPress("pairing.confirm", in: window)
        XCTAssertEqual(taps.count, 0, "見せ終える前の1打で登録された")
        clock.advance(by: .milliseconds(599))
        let enabledNow1 = await confirmIsEnabled(in: window)
        XCTAssertEqual(enabledNow1, false, "599ms で押せる")
        clock.advance(by: .milliseconds(1))
        let enabled = await waitUntilEnabled(in: window)
        XCTAssertTrue(enabled, "600ms で押せるようにならない")
        let pressed = await testPress("pairing.confirm", in: window)
        XCTAssertTrue(pressed, "押せるようになった肯定が届かない")
        XCTAssertEqual(taps.count, 1, "押せるようになった1打は、ちょうど1回登録する")
    }

    /// 指紋が替わったら、すぐ押せなくなる。替わった指紋の分（600ms）だけ見せてから押せる（前の指紋の分は数えない）
    func testChangedFingerprintIsDisabledUntilItsOwnSettleTime() async throws {
        let clock = FakeClock()
        let taps = TapCount()
        let source = FingerprintSource()
        let window = try mountForTest(FingerprintHost(source: source, taps: taps, clock: clock), category: .large)
        defer { window.isHidden = true }
        try await clock.untilWaiting(1)
        clock.advance(by: .milliseconds(600))
        let firstEnabled = await waitUntilEnabled(in: window)
        XCTAssertTrue(firstEnabled, "最初の指紋が押せるようにならない")
        source.fingerprint = "ef:01"
        let shownChange = await waitForFingerprintText("ef:01", in: window)
        XCTAssertTrue(shownChange, "替わった指紋が画面に出ない")
        let enabledNow2 = await confirmIsEnabled(in: window)
        XCTAssertEqual(enabledNow2, false, "指紋が替わった直後に、押せる（古い指紋の分を数えている）")
        _ = await testPress("pairing.confirm", in: window)
        XCTAssertEqual(taps.count, 0, "指紋が替わった直後の1打で登録された")
        try await clock.untilWaiting(1)              // 替わった指紋の待ちが始まった
        clock.advance(by: .milliseconds(599))
        let enabledNow3 = await confirmIsEnabled(in: window)
        XCTAssertEqual(enabledNow3, false, "替わった指紋の599ms で押せる")
        clock.advance(by: .milliseconds(1))
        let secondEnabled = await waitUntilEnabled(in: window)
        XCTAssertTrue(secondEnabled, "替わった指紋の600ms で押せるようにならない")
        _ = await testPress("pairing.confirm", in: window)
        XCTAssertEqual(taps.count, 1, "替わった指紋の分を見せた後の1打は、ちょうど1回登録する")
    }

    /// 肯定の部品が押せるか（押せない時は、読み上げの木に notEnabled が付く）。部品が無ければ nil
    private func confirmIsEnabled(in window: UIWindow) async -> Bool? {
        guard let element = await testElementAppears("pairing.confirm", in: window) else { return nil }
        return !element.accessibilityTraits.contains(.notEnabled)
    }

    /// 押せるようになるまで、状態を見て待つ（固定の時間では待たない）
    private func waitUntilEnabled(in window: UIWindow) async -> Bool {
        for _ in 0..<2000 {
            if await confirmIsEnabled(in: window) == true { return true }
            await Task.yield()
        }
        return false
    }

    /// 画面の指紋の文字が替わるまで待つ（固定の時間では待たない）
    private func waitForFingerprintText(_ text: String, in window: UIWindow) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let element = await testElementAppears("pairing.check.fingerprint", in: window),
               element.accessibilityLabel == text { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}

/// 肯定の回数（試験の中で、閉じ込めずに数える箱）
@MainActor private final class TapCount {
    var count = 0
}

@Observable @MainActor private final class FingerprintSource {
    var fingerprint = "ab:cd"
}

/// 指紋だけが替わる照合の面（指紋が替わった時に、押せない時間が計り直されるかを見る）
@MainActor private struct FingerprintHost: View {
    let source: FingerprintSource
    let taps: TapCount
    let clock: FakeClock
    var body: some View {
        PairingCheck(title: "この PC を登録しますか？", name: "自宅Mac", fingerprint: source.fingerprint,
                     note: "確かめてください。", confirmTitle: "登録する", confirmID: "pairing.confirm",
                     onConfirm: { taps.count += 1 }, clock: clock)
    }
}
#endif
