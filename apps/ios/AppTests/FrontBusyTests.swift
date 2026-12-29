import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuFeatures

/// 外から開く入口の「前に出ている物」の試験（PR-S1 番号 3: E14・E15・E16）。窓と画面を本物で載せて見る
@MainActor final class FrontBusyTests: XCTestCase {
    private var folder: URL!
    private var windows: [UIWindow] = []

    override func setUp() async throws {
        folder = try makeTempFolder()
    }

    override func tearDown() async throws {
        for w in windows {
            w.rootViewController?.dismiss(animated: false)   // 出しっぱなしのシートを残すと、次の試験の答えが変わる
            w.isHidden = true
        }
        windows = []
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeApp(_ cover: PrivacyCoverWindow) -> AppModel {
        AppModel(makeTestDependencies(cover: cover, secrets: MemorySecrets(),
                                      operateKey: SecureEnclaveOperateKey(secrets: MemorySecrets()),
                                      machinesFile: folder.appendingPathComponent("machines.json"),
                                      mediaRoot: folder))
    }

    /// E14: 📎 を押した直後（まだ選ぶ画面は出ていない）も、前に出ている物として数える。押す前は数えない
    func testE14_attachPressedCountsAsFrontBusy() async throws {
        let cover = PrivacyCoverWindow()
        let app = makeApp(cover)
        let m = ScreenModels(app: app)
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        let window = try mountForTest(screen)
        windows.append(window)
        try await waitFor { m.pickBusy != nil }   // 画面が入れ終わるのを待つ（onAppear）
        XCTAssertFalse(m.frontBusy, "何も出ていない時は、false")
        m.onAttachment?()   // 📎 を押した
        try await waitFor { m.frontBusy }
        XCTAssertTrue(m.frontBusy, "📎 を押した直後は、前に出ている物がある")
    }

    /// E15: 窓に出ている画面は FrontSurface が見つける。閉じる操作の直後は、まだ出ている。閉じ終わったら出ていない
    func testE15_presentingIsSeenUntilTheSheetIsGone() async throws {
        let host = try mountForTest(Color.clear)
        let cover = try mountForTest(Color.clear)
        windows += [host, cover]
        let root = try XCTUnwrap(host.rootViewController)
        // 前の試験が残した出しっぱなしを、片付けてから数える（同じ場面の窓に残っていると、答えが変わる）
        for w in cover.windowScene?.windows ?? [] where w !== cover { w.rootViewController?.dismiss(animated: false) }
        try await waitFor { !FrontSurface.presenting(besides: cover) }
        XCTAssertFalse(FrontSurface.presenting(besides: cover), "何も出ていない時は false")
        root.present(UIViewController(), animated: true)
        try await waitFor { root.presentedViewController != nil }
        XCTAssertTrue(FrontSurface.presenting(besides: cover), "出ている間は true")
        root.dismiss(animated: true)
        XCTAssertTrue(FrontSurface.presenting(besides: cover), "閉じる操作の直後（閉じている途中）も true")
        try await waitFor { root.presentedViewController == nil }
        XCTAssertFalse(FrontSurface.presenting(besides: cover), "閉じ終わった後は false")
    }

    /// E16: 本物の RootView を、PC 1台で載せる。載せる前に外から開いた要求は、前面になった時に開く
    func testE16_requestBeforeMountOpensOnceRootViewIsFront() async throws {
        let cover = PrivacyCoverWindow()
        let app = makeApp(cover)
        try app.addMachine(machineOf("A"))
        let models = ScreenModels(app: app)
        app.requestDecisionsFromOutside()
        XCTAssertFalse(app.ui.showDecisions, "載せる前は、まだ出ない")
        let window = try mountForTest(RootView(app: app, cover: cover, models: models))
        windows.append(window)
        defer { cover.hide() }
        app.captureStateChanged(.inactive)   // 収録の状態が決まり、覆いが外れる
        await app.scenePhaseChanged(.active)
        try await waitFor { app.ui.showDecisions }
        XCTAssertTrue(app.ui.showDecisions, "前面になったら、一覧が出る")
    }
}
