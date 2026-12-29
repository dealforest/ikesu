import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 小さな一覧（PC の帯の長押し）が、画面の配線で閉じる2つの条件を、本物の ScreenView で見る: 端末の知らせ（ビューア）が出た時・幅が変わった時（回転・分割）。
@MainActor final class ScreenPopupCloseTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var models: ScreenModels!
    private var window: UIWindow!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        _ = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec))
        _ = try await addOperable(app, w, machineOf("b"))   // 2台（一覧で替えられる）
        models = ScreenModels(app: app)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        models = nil
        world = nil
        app = nil
    }

    private func mountScreen() throws {
        let m = models!
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        window = try mountForTest(screen.background(DarkChrome()))
    }

    private func layerIsUp() -> Bool { !findMarks("mark.screen.popup.layer", in: window).isEmpty }

    /// 端末の知らせ（ビューア）が出たら、小さな一覧は閉じる
    func testViewerNoticeClosesThePopup() async throws {
        try mountScreen()
        app.openMachinePopup()
        let shown = await waitUntil { self.layerIsUp() }
        XCTAssertTrue(shown, "前提: 小さな一覧が出る")
        models.viewer.linkBlocked()
        let closed = await waitUntil { !self.layerIsUp() }
        XCTAssertTrue(closed, "ビューアの知らせが出ると、小さな一覧は閉じる")
        XCTAssertFalse(app.ui.machinePopupShown)
    }

    /// 幅が変わった（回転・分割）時は、小さな一覧は閉じる（位置を合わせ直さない）
    func testWidthChangeClosesThePopup() async throws {
        try mountScreen()
        app.openMachinePopup()
        let shown = await waitUntil { self.layerIsUp() }
        XCTAssertTrue(shown, "前提: 小さな一覧が出る")
        app.ui.compactWidth.toggle()
        let closed = await waitUntil { !self.layerIsUp() }
        XCTAssertTrue(closed, "幅が変わると、小さな一覧は閉じる")
        XCTAssertFalse(app.ui.machinePopupShown)
    }
}
