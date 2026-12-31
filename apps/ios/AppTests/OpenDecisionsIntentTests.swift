import XCTest
import AppIntents
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 「判断待ちを開く」の近道（計画 5.5 の I2）。近道は、通知と同じ口（OutsideEntry → requestDecisionsFromOutside）を使い、
/// 一覧を開く事だけをする。認証を始めず、署名役を頼まず、PC へ何も送らない。上に何か出ている時は開かない（FrontSurface）。
@MainActor final class OpenDecisionsIntentTests: XCTestCase {
    /// 試験の間に差し替える口を、終わりに元へ戻す（ほかの試験へ残さない）
    private var savedEntry: (open: (@MainActor () -> Void)?, snooze: (@MainActor () async -> Void)?, fired: (@MainActor () -> Void)?)!
    private var windows: [UIWindow] = []

    override func setUp() async throws {
        savedEntry = (OutsideEntry.openDecisions, OutsideEntry.snooze, OutsideEntry.fired)
    }

    override func tearDown() async throws {
        OutsideEntry.openDecisions = savedEntry.open
        OutsideEntry.snooze = savedEntry.snooze
        OutsideEntry.fired = savedEntry.fired
        windows.forEach { $0.isHidden = true }
        windows = []
    }

    /// 起動して前面にいる、本物の配線（IkesuApp.wireFront。入口と、前に出ている物の見方を、起動と同じ関数でつなぐ）。
    /// PC は1台・握手済み・鍵あり。自動の認証は握手の前に止める（握手の後に始まった認証は、止めても間に合わない）
    private func readyApp() async throws -> (AppModel, World, FakeLink, PrivacyCoverWindow) {
        let (app, w) = startedApp()
        try app.addMachine(machineOf("A"))
        try await waitFor { w.links.made.count > 0 }
        app.connections.suppressAutoUnlock(source: "A")
        let link = w.links.made[0]
        link.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertEqual(w.key.signerAskCount, 0, "（前提）握手の時に、認証（署名役）を頼んでいない")
        app.sceneAttached(capture: .inactive)
        await app.scenePhaseChanged(.active)
        let cover = PrivacyCoverWindow()   // 場面に取り付けた本物の覆い（FrontSurface は、この窓を数えない）
        cover.attach(to: try testWindowScene())
        IkesuApp.wireFront(app, models: ScreenModels(app: app), cover: cover)
        return (app, w, link, cover)
    }

    /// I2a: 近道は、一覧を開く。認証を始めず（署名役を頼まず）、PC へ通も出さない
    func testI2aShortcutOpensTheListAndSignsNothingAndSendsNothing() async throws {
        let (app, w, link, _) = try await readyApp()
        let signs = w.key.signing.calls, sent = link.sent.count, asks = w.key.signerAskCount
        _ = try await OpenDecisionsIntent().perform()
        try await waitFor { app.ui.showDecisions }
        XCTAssertEqual(w.key.signerAskCount, asks, "認証を始めない（署名役を頼まない）")
        XCTAssertEqual(w.key.signing.calls, signs, "署名の数は増えない")
        XCTAssertEqual(link.sent.count, sent, "PC へ出た通の数は増えない")
    }

    /// 押せる知らせが出ている時に近道で一覧が開くと、知らせも消える（入口は通知と同じ OutsideEntry.openDecisions。一覧を開く時に知らせを消す）
    func testShortcutWhileAnArrivalIsShownOpensTheListAndDropsTheArrival() async throws {
        let (app, _, _, _) = try await readyApp()
        app.showArrival(source: "A", id: "A~x1", count: 1, heading: "題A")
        XCTAssertNotNil(app.ui.arrival, "（前提）押せる知らせが出ている")
        OutsideEntry.openDecisions?()
        try await waitFor { app.ui.showDecisions }
        XCTAssertNil(app.ui.arrival, "一覧が開いたら、押せる知らせも消える（描く・読む・押すの条件に入る）")
    }

    /// I2a の対照（別の試験）: 同じ状態で、アプリの中から一覧を開くと、署名役を頼み、署名も1回する。近道の試験が何も見ていないのではない事を見る
    func testI2aControlOpeningTheListInsideTheAppAsksForTheSigner() async throws {
        let (app, w, _, _) = try await readyApp()
        let asks = w.key.signerAskCount, signs = w.key.signing.calls
        app.setDecisionsShown(true)
        XCTAssertEqual(w.key.signerAskCount, asks + 1, "同期に、署名役を1回頼む")
        try await waitFor { w.key.signing.calls == signs + 1 }   // 本当の署名も1回（頼んだだけで止まっていない）
    }

    /// I2b: 設定や全画面の画面が前に出ている時は、近道で一覧を出さない。閉じた後も、保留した要求で開かない
    func testI2bShortcutDoesNotOpenTheListOverSettingsOrAFullScreen() async throws {
        let (app, _, _, _) = try await readyApp()
        app.ui.showSettings = true
        _ = try await OpenDecisionsIntent().perform()
        XCTAssertFalse(app.ui.showDecisions, "設定の上に、一覧は出ない")
        XCTAssertTrue(app.ui.showSettings, "設定はそのまま")
        app.ui.showSettings = false
        await app.scenePhaseChanged(.inactive)
        await app.scenePhaseChanged(.active)
        XCTAssertFalse(app.ui.showDecisions, "設定を閉じた後も、保留した要求で一覧は開かない")
        // 添付の全画面（写真）の画面の上でも、開かない。本物の全画面は作らず、窓に全画面で出した画面で代える（I2e と同じ判定の道）
        let other = try mountForTest(Color.clear)
        windows.append(other)
        let root = try XCTUnwrap(other.rootViewController)
        let fullScreen = UIViewController()
        fullScreen.modalPresentationStyle = .fullScreen
        root.present(fullScreen, animated: false)
        try await waitFor { root.presentedViewController != nil }
        _ = try await OpenDecisionsIntent().perform()
        XCTAssertFalse(app.ui.showDecisions, "全画面の画面の上に、一覧は出ない")
        root.dismiss(animated: false)
        try await waitFor { root.presentedViewController == nil }
        await app.scenePhaseChanged(.inactive)
        await app.scenePhaseChanged(.active)
        XCTAssertFalse(app.ui.showDecisions, "全画面を閉じた後も、保留した要求で一覧は開かない")
    }

    /// I2c: 口が外された後（起動に失敗した・終わりに戻した）は、近道は投げず、一覧も出さない
    func testI2cShortcutWithoutTheEntryDoesNothing() async throws {
        let (app, _, _, _) = try await readyApp()
        OutsideEntry.openDecisions = nil
        _ = try await OpenDecisionsIntent().perform()
        XCTAssertFalse(app.ui.showDecisions, "口が無ければ、一覧は出ない")
    }

    /// I2d: 近道の決まり（実行の仕方・認証・割り当て）が、計画どおり
    func testI2dShortcutDeclaresTheAgreedModesAndOneShortcut() {
        if case .foreground(.immediate) = OpenDecisionsIntent.supportedModes {} else { XCTFail("supportedModes は foreground(.immediate)") }
        if case .main = OpenDecisionsIntent.allowedExecutionTargets {} else { XCTFail("allowedExecutionTargets は main") }
        if case .requiresLocalDeviceAuthentication = OpenDecisionsIntent.authenticationPolicy {} else { XCTFail("authenticationPolicy は requiresLocalDeviceAuthentication") }
        XCTAssertEqual(IkesuShortcuts.appShortcuts.count, 1, "近道は1つ")
    }

    /// I2e（FrontSurface）: 上に画面が出ている窓がある時（添付の全画面・写真を選ぶ画面と同じく、窓に画面が出ている）は、近道で一覧を開かない。
    /// 覆いは場面に取り付けた本物（wireFront の物）。本物の全画面・写真の画面は、ここでは作らず、窓の画面（present）で代える
    func testI2eShortcutDoesNotOpenTheListOverAPresentedScreen() async throws {
        let (app, _, _, _) = try await readyApp()
        let other = try mountForTest(Color.clear)   // 画面を出す窓（覆いの窓以外の窓に出ている物を、FrontSurface が数える）
        windows.append(other)
        let root = try XCTUnwrap(other.rootViewController)
        root.present(UIViewController(), animated: false)
        try await waitFor { root.presentedViewController != nil }
        _ = try await OpenDecisionsIntent().perform()
        XCTAssertFalse(app.ui.showDecisions, "前に出ている画面がある間は、近道で一覧を開かない")
        root.dismiss(animated: false)
        try await waitFor { root.presentedViewController == nil }
        await app.scenePhaseChanged(.inactive)
        await app.scenePhaseChanged(.active)
        XCTAssertFalse(app.ui.showDecisions, "閉じた後、前の要求で一覧は開かない")
        _ = try await OpenDecisionsIntent().perform()   // 対照: 閉じた後の近道は開く
        try await waitFor { app.ui.showDecisions }
    }
}
