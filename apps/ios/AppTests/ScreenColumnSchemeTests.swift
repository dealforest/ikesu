import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// PC の画面の列（上の帯・端末・キー・入力欄）は、明るい設定でも暗い配色のまま、というのを、本物の ScreenView で見る。
/// 窓の見え方（明・暗）を変えて、列の中の印（mark.screen.column.scheme）が、どちらでも dark を指すこと。
@MainActor final class ScreenColumnSchemeTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var models: ScreenModels!
    private var window: UIWindow!
    private var link: FakeLink!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        link = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec))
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

    private func schemeMark(in view: UIView) -> String? {
        if view.accessibilityIdentifier == "mark.screen.column.scheme" { return view.accessibilityLabel }
        for sub in view.subviews {
            if let found = schemeMark(in: sub) { return found }
        }
        return nil
    }

    /// 印が、期待する値になるまで、状態を見て待つ（最大3秒）。読めた最後の値を返す
    private func columnScheme(expecting expected: String) async -> String? {
        let deadline = ContinuousClock.now + .seconds(3)
        var last = schemeMark(in: window)
        while last != expected, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
            last = schemeMark(in: window)
        }
        return last
    }

    func testColumnStaysDarkWhetherTheWindowIsLightOrDark() async throws {
        try mountScreen()
        window.overrideUserInterfaceStyle = .light
        let light = await columnScheme(expecting: "dark")
        XCTAssertEqual(light, "dark", "明るい設定でも、列は暗い配色")
        window.overrideUserInterfaceStyle = .dark
        let dark = await columnScheme(expecting: "dark")
        XCTAssertEqual(dark, "dark", "暗い設定でも、列は暗い配色")
    }
}
