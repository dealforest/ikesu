import XCTest
import SwiftUI
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// PC の画面の上の帯（≡・PC 名・スペース名・ベル）の試験。窓に本物の ScreenView を載せ、目印が窓の中に出ることを見る。
/// 「待つ」は、目印が出るまでの、状態を見る待ち（testMarkAppears。最大1秒）。
@MainActor final class ScreenBarTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var terminal: FakeTerminal!
    private var link: FakeLink!
    private var models: ScreenModels!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        terminal = FakeTerminal(w.rec)
        link = try await addOperableWithScreen(app, w, "a", terminal: terminal)
        models = ScreenModels(app: app)
    }

    override func tearDown() async throws {
        models = nil
        link = nil
        terminal = nil
        world = nil
        app = nil
    }

    /// 本物の ScreenView を、窓に載せる（models の入れ物は、この試験の間ずっと持つ）
    private func mountScreen() throws -> UIWindow {
        let m = models!
        return try mountForTest(ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                           files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                           touch: m.touch, settings: m.settings, pairing: m.pairing, models: m))
    }

    /// 帯の4つの目印が、窓の中に出て、左右とも窓の幅の中に収まる（長い名前が ≡ やベルを外へ押し出さない）
    func testBarMarksAreInsideTheWindow() async throws {
        let window = try mountScreen()
        for id in ["mark.screen.menu", "mark.screen.machine", "mark.screen.space", "mark.screen.bell"] {
            let found = await testMarkAppears(id, in: window)
            XCTAssertNotNil(found, "\(id) が出る")
            guard let view = found else { continue }
            let frame = view.convert(view.bounds, to: window)
            XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(id) は窓の左の外へ出ない")
            XCTAssertLessThanOrEqual(frame.maxX, window.bounds.width + 0.5, "\(id) は窓の右の外へ出ない")
        }
    }

    /// ≡・PC 名・ベルは、名前や件数が短くても、指で押せる広さを持つ
    func testBarButtonsAreLargeEnoughToTap() async throws {
        let window = try mountScreen()
        for id in ["mark.screen.menu", "mark.screen.machine", "mark.screen.bell"] {
            let found = await testMarkAppears(id, in: window)
            let size = try XCTUnwrap(found, "\(id) が出る").bounds.size
            XCTAssertGreaterThanOrEqual(size.height, 36, "\(id) の高さ")
            XCTAssertGreaterThanOrEqual(size.width, 36, "\(id) の幅")
        }
    }
}
