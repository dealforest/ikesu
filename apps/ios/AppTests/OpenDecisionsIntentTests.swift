import XCTest
import AppIntents
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 「判断待ちを開く」の近道（計画 5.5 の I2）。近道は、通知と同じ口（OutsideEntry → requestDecisionsFromOutside）を使い、
/// 一覧を開く事だけをする。認証の印を立てず、署名せず、PC へ何も送らない。上に何か出ている時は開かない（FrontSurface）。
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

    /// 起動して前面にいる本物の配線（IkesuApp と同じ OutsideEntry.wire）。握手済み・鍵あり・自動の認証を止めた PC が1台
    private func readyApp() async throws -> (AppModel, World, FakeLink) {
        let (app, w) = startedApp()
        let link = try await addHandshaken(app, w, machineOf("A"))
        app.connections.suppressAutoUnlock(source: "A")   // 自動の認証を止めた PC
        app.sceneAttached(capture: .inactive)
        await app.scenePhaseChanged(.active)
        OutsideEntry.wire(app)
        return (app, w, link)
    }

    /// I2a: 近道は、一覧を開く。署名せず、PC へ通も出さない
    func testI2aShortcutOpensTheListAndSignsNothingAndSendsNothing() async throws {
        let (app, w, link) = try await readyApp()
        let signs = w.key.signing.calls, sent = link.sent.count
        _ = try await OpenDecisionsIntent().perform()
        try await waitFor { app.ui.showDecisions }
        try await Task.sleep(for: .milliseconds(300))   // 署名は一覧が出た後に遅れて始まり得るので、少し待ってから数える
        XCTAssertEqual(w.key.signing.calls, signs, "認証を始めない（署名の数は増えない）")
        XCTAssertEqual(link.sent.count, sent, "PC へ出た通の数は増えない")
    }

    /// I2a の対照（別の試験）: 同じ状態で、アプリの中から一覧を開くと、署名が1回。近道の試験が何も見ていないのではない事を見る
    func testI2aControlOpeningTheListInsideTheAppSignsOnce() async throws {
        let (app, w, _) = try await readyApp()
        let signs = w.key.signing.calls
        app.setDecisionsShown(true)
        try await waitFor { w.key.signing.calls == signs + 1 }
    }

    /// I2b: 設定が出ている時は、近道で一覧を出さない。設定はそのまま
    func testI2bShortcutDoesNotOpenTheListOverSettings() async throws {
        let (app, _, _) = try await readyApp()
        app.ui.showSettings = true
        _ = try await OpenDecisionsIntent().perform()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(app.ui.showDecisions, "設定の上に、一覧は出ない")
        XCTAssertTrue(app.ui.showSettings, "設定はそのまま")
        // 添付の全画面（写真）の画面の上でも、開かない。本物の全画面は作らず、全画面で出した窓の画面で代える（I2e と同じ判定の道）
        app.ui.showSettings = false
        let cover = try mountForTest(Color.clear)
        let other = try mountForTest(Color.clear)
        windows += [cover, other]
        app.frontBusy = { FrontSurface.presenting(besides: cover) }
        let fullScreen = UIViewController()
        fullScreen.modalPresentationStyle = .fullScreen
        let root = try XCTUnwrap(other.rootViewController)
        root.present(fullScreen, animated: false)
        try await waitFor { root.presentedViewController != nil }
        _ = try await OpenDecisionsIntent().perform()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(app.ui.showDecisions, "全画面の画面の上に、一覧は出ない")
    }

    /// I2c: 口が外された後（起動に失敗した・終わりに戻した）は、近道は投げず、一覧も出さない
    func testI2cShortcutWithoutTheEntryDoesNothing() async throws {
        let (app, _, _) = try await readyApp()
        OutsideEntry.openDecisions = nil
        _ = try await OpenDecisionsIntent().perform()
        try await Task.sleep(for: .milliseconds(200))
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
    /// 本物の全画面・写真の画面は、ここでは作らず、窓の画面（present）で代えて、同じ判定の道（frontBusy → FrontSurface）を通す
    func testI2eShortcutDoesNotOpenTheListOverAPresentedScreen() async throws {
        let (app, _, _) = try await readyApp()
        let cover = try mountForTest(Color.clear)   // 覆いの窓（数えない）
        let other = try mountForTest(Color.clear)   // 画面を出す窓（FrontSurface は、覆いの窓以外の窓に出ている物を数える）
        windows += [cover, other]
        app.frontBusy = { FrontSurface.presenting(besides: cover) }
        let root = try XCTUnwrap(other.rootViewController)
        let shown = UIViewController()
        root.present(shown, animated: false)
        try await waitFor { root.presentedViewController != nil }
        _ = try await OpenDecisionsIntent().perform()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(app.ui.showDecisions, "前に出ている画面がある間は、近道で一覧を開かない")
        root.dismiss(animated: false)
        try await waitFor { root.presentedViewController == nil }
        _ = try await OpenDecisionsIntent().perform()   // 対照: 閉じた後は開く
        try await waitFor { app.ui.showDecisions }
    }
}
