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
    typealias Stage = SettingsView.Stage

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
            XCTAssertEqual(SettingsView.stage(step: step, paste: .none), want, "QR の行: \(step)")
        }
    }

    // 貼り付けの表（SettingsModel.PasteResult）
    func testPasteTableRowsGiveTheirStage() {
        XCTAssertEqual(SettingsView.stage(step: .idle, paste: .none), .form, "貼り付け: 何も無い")
        XCTAssertEqual(SettingsView.stage(step: .idle, paste: .invalid("形が違います")), .form, "貼り付け: 断られた（欄の文字は残る）")
        XCTAssertEqual(SettingsView.stage(step: .idle, paste: .confirm(machine, fingerprint: "ab:cd")),
                       .confirmPaste(name: "自宅Mac", fingerprint: "ab:cd"), "貼り付け: 照合の面")
    }

    // QR の照合が出ている間は、貼り付けの照合より先に QR の段階
    func testPairingStepWinsOverPaste() {
        XCTAssertEqual(SettingsView.stage(step: .scanning, paste: .confirm(machine, fingerprint: "ab:cd")), .scanning)
        XCTAssertEqual(SettingsView.stage(step: .confirmPC(name: "自宅Mac", fingerprint: "ab:cd"), paste: .confirm(machine, fingerprint: "ef:01")),
                       .confirmQR(name: "自宅Mac", fingerprint: "ab:cd"))
    }

    // 照合の面は、肯定のボタンを1つだけ持つ（QR と貼り付けで同じ部品。取り消しは帯の左の1つで、この面には無い）
    func testConfirmFaceHasOneConfirmButton() async throws {
        var confirmed = 0
        let window = try mountForTest(PairingCheck(title: "この PC を登録しますか？", name: "自宅Mac", fingerprint: "ab:cd",
                                                   note: "確かめてください。", confirmTitle: "登録する",
                                                   confirmID: "pairing.confirm", onConfirm: { confirmed += 1 }))
        defer { window.isHidden = true }
        let mark = await testMarkAppears("mark.pairing.check.confirm", in: window)
        XCTAssertNotNil(mark, "照合の面に肯定のボタンが出る")
        XCTAssertEqual(findMarks("mark.pairing.check.confirm", in: window).count, 1, "肯定のボタンは1つ")
    }

    /// 照合の面は、出てから 600ms の間は肯定を受けない（連打の2打目が、出たばかりの肯定に当たらない）。その後の1打は受ける
    func testConfirmIsRefusedRightAfterTheFaceAppears() {
        let shown = ContinuousClock.now
        XCTAssertFalse(PairingCheck.mayConfirm(shownAt: nil, now: shown), "面が出ていない時は受けない")
        XCTAssertFalse(PairingCheck.mayConfirm(shownAt: shown, now: shown), "出た直後（0ms）は受けない")
        XCTAssertFalse(PairingCheck.mayConfirm(shownAt: shown, now: shown + .milliseconds(599)), "599ms では受けない")
        XCTAssertTrue(PairingCheck.mayConfirm(shownAt: shown, now: shown + .milliseconds(600)), "600ms の後は受ける")
    }
    /// 押す道は読み上げと同じ（testPress）。出た直後・599ms の1打は登録しない。600ms の1打は、ちょうど1回登録する（時計は箱に入れ、試験が進める）
    func testConfirmUsesTheInjectedClockForTheWindow() async throws {
        let clock = PairingTestClock()
        let taps = TapCount()
        let window = try mountForTest(PairingCheck(title: "この PC を登録しますか？", name: "自宅Mac", fingerprint: "ab:cd",
                                                   note: "確かめてください。", confirmTitle: "登録する",
                                                   confirmID: "pairing.confirm", onConfirm: { taps.count += 1 },
                                                   now: { clock.instant }), category: .large)
        defer { window.isHidden = true }
        // 面が出た時刻（onAppear が時計を読む）は、時計が 0 の今。読まれるまで待ってから動かす
        let shown = await waitUntilShown(clock)
        XCTAssertTrue(shown, "前提: 面が出て、時刻を読んだ")
        let early = await testPress("pairing.confirm", in: window)
        XCTAssertTrue(early, "押す道で肯定の部品に届かない")
        XCTAssertEqual(taps.count, 0, "面が出た直後の1打で登録された")
        clock.offset = .milliseconds(599)
        _ = await testPress("pairing.confirm", in: window)
        XCTAssertEqual(taps.count, 0, "599ms の1打で登録された")
        clock.offset = .milliseconds(600)
        let at600 = await testPress("pairing.confirm", in: window)
        XCTAssertTrue(at600, "600ms の1打が届かない")
        XCTAssertEqual(taps.count, 1, "600ms の1打は、ちょうど1回登録する")
    }

    /// 指紋が替わったら、面は計り直す。替わった時刻から 600ms の間は、替わった後の1打も登録しない
    func testChangedFingerprintRestartsTheWindowOnTheInjectedClock() async throws {
        let clock = PairingTestClock()
        let taps = TapCount()
        let source = FingerprintSource()
        let window = try mountForTest(FingerprintHost(source: source, taps: taps, clock: clock), category: .large)
        defer { window.isHidden = true }
        // 最初の面が出た時刻は、時計が 0 の今。読まれるまで待ってから、1000ms 進めて最初の窓は過ぎさせる
        let shown = await waitUntilShown(clock)
        XCTAssertTrue(shown, "前提: 最初の面が出て、時刻を読んだ")
        clock.offset = .milliseconds(1000)
        source.fingerprint = "ef:01"
        let shownChange = await waitForFingerprintText("ef:01", in: window)
        XCTAssertTrue(shownChange, "替わった指紋が画面に出ない")
        let early = await testPress("pairing.confirm", in: window)
        XCTAssertTrue(early, "押す道で肯定の部品に届かない")
        XCTAssertEqual(taps.count, 0, "指紋が替わった直後の1打で登録された（計り直していない）")
        clock.offset = .milliseconds(1599)              // 替わった時刻（1000ms）から 599ms
        _ = await testPress("pairing.confirm", in: window)
        XCTAssertEqual(taps.count, 0, "替わった後の599ms の1打で登録された")
        clock.offset = .milliseconds(1600)              // 替わった時刻から 600ms
        _ = await testPress("pairing.confirm", in: window)
        XCTAssertEqual(taps.count, 1, "計り直した後の600ms の1打は、ちょうど1回登録する")
    }

    /// 面が出て、照合の時刻を読むまで待つ（出る前に動かすと、出た時刻を取り違える）。状態を見て待つ
    private func waitUntilShown(_ clock: PairingTestClock) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while clock.reads == 0 {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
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

/// 箱に入れた時計（基準の時刻に、試験が進めた分を足す）
@MainActor private final class PairingTestClock {
    let base = ContinuousClock.now
    var offset: Duration = .zero
    /// 照合の面が時刻を読んだ回数（出た時刻の判定に使われたかを、試験が状態で見る）
    var reads = 0
    var instant: ContinuousClock.Instant {
        reads += 1
        return base + offset
    }
}

@Observable @MainActor private final class FingerprintSource {
    var fingerprint = "ab:cd"
}

/// 指紋だけが替わる照合の面（指紋の変化で窓を計り直すかを見る）
@MainActor private struct FingerprintHost: View {
    let source: FingerprintSource
    let taps: TapCount
    let clock: PairingTestClock
    var body: some View {
        PairingCheck(title: "この PC を登録しますか？", name: "自宅Mac", fingerprint: source.fingerprint,
                     note: "確かめてください。", confirmTitle: "登録する", confirmID: "pairing.confirm",
                     onConfirm: { taps.count += 1 }, now: { clock.instant })
    }
}
#endif
