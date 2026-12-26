import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 縦の広さが、帯とキーの段の最小の高さより小さい時（横向きの iPhone で、キーの段とキーボードが両方出ている時）の置き方の試験
@MainActor final class ScreenShortHeightTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var models: ScreenModels!
    private var window: UIWindow!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        _ = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec))
        models = ScreenModels(app: app)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        models = nil
        world = nil
        app = nil
    }

    private func findTextField(_ view: UIView) -> UITextField? {
        if let field = view as? UITextField { return field }
        return view.subviews.lazy.compactMap { self.findTextField($0) }.first
    }

    /// 高さが足りない時は、上がはみ出し、入力欄はその高さの中に残る（中央にそろえると、入力欄がキーボードの後ろへ隠れる）
    func testInputStaysInsideAShortArea() async throws {
        let height: CGFloat = 178   // 横向きの iPhone で、キーボードの上に残る高さ
        let m = models!
        m.keys.open = true
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        window = try mountForTest(VStack(spacing: 0) {
            screen
                .background(TestMark(id: "test.area"))
                .frame(height: height)
            Color.clear
        }.ignoresSafeArea())
        try await waitFor { self.findTextField(self.window) != nil }
        let field = try XCTUnwrap(findTextField(window))
        let shown = await testMarkAppears("test.area", in: window)
        let area = try XCTUnwrap(shown, "置いた場所の目印が出る")
        let areaFrame = area.convert(area.bounds, to: window)
        XCTAssertEqual(areaFrame.height, height, accuracy: 0.5, "画面が、渡された高さより高いと申告している")
        XCTAssertLessThanOrEqual(field.convert(field.bounds, to: window).maxY, areaFrame.maxY, "入力欄が、残りの高さの外（キーボードの後ろ）に出ている")
    }
}
