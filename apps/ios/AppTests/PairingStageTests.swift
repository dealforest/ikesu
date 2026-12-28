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
}
#endif
