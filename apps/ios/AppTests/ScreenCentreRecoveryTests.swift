import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink
import IkesuProtocol

/// 文字を大きくしすぎて「表示するには画面が小さすぎます」が出た時に、つまんで文字を縮めて元に戻せること
@MainActor final class ScreenCentreRecoveryTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var link: FakeLink!
    private var models: ScreenModels!

    /// 窓の座標での、目印の枠（出ていなければ nil）
    private func frame(_ id: String, in window: UIWindow) async -> CGRect? {
        guard let view = await testMarkAppears(id, in: window) else { return nil }
        return view.convert(view.bounds, to: window)
    }

    private func mountScreen(width: CGFloat, height: CGFloat) throws -> UIWindow {
        let m = models!
        let view = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                              files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                              touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        // 大きさを先に決めてから載せる（載せた後に縮めると、端末が前の大きさで測られたままになる）
        let window = UIWindow(windowScene: try testWindowScene())
        window.frame = CGRect(x: 0, y: 0, width: width, height: height)
        window.rootViewController = UIHostingController(rootView: view.environment(\.scenePhase, .active))
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    /// 文字を大きくすると小さすぎる状態になり、つまんで縮めると地が消えて、表示できる状態に戻る
    func testPinchShrinksTheTextBackOutOfTheTooSmallState() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        link = try await addOperableWithScreen(a, w, "a", terminal: FakeTerminal(w.rec))
        models = ScreenModels(app: a)
        let window = try mountScreen(width: 200, height: 300)
        defer { window.isHidden = true }
        try await waitFor { self.link.sent.filter { $0["type"]?.stringValue == "screen_open" }.count >= 2 }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(2)])))
        try await waitFor { a.screen.screenId == 2 }
        try await waitFor { a.screen.displayable }

        // 大きくつまむ（ピンチの閉包が呼ぶのと同じ道）。小さすぎる状態になる
        models.touch.pinchChanged(scale: 2.0)
        models.touch.pinchEnded()
        try await waitFor { !a.screen.displayable && self.models.screen.status?.place == .center }
        let backdrop = await frame("mark.screen.centerBackdrop", in: window)
        XCTAssertNotNil(backdrop, "小さすぎる状態の地が出ていない")

        // 縮める（ピンチの閉包が呼ぶのと同じ道）。地が消えて、表示できる状態に戻る
        models.touch.pinchChanged(scale: 0.5)
        models.touch.pinchEnded()
        try await waitFor { a.screen.displayable }
        window.layoutIfNeeded()
        let after = await frame("mark.screen.centerBackdrop", in: window)
        XCTAssertNil(after, "縮めたのに、地が消えない")
    }
}
