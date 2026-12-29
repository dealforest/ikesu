import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 窓の根の画面は、OS の見え方に関係なく暗い。その上の設定シートは窓の見え方（OS の代わり）に従い、途中で替えると替わる。本物の ScreenView で見る。
@MainActor final class ScreenSheetSchemeTests: XCTestCase {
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

    private func mountScreen() throws {
        let m = models!
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        window = try mountForTest(screen.background(DarkChrome()))
    }

    private func mark(_ id: String, in view: UIView) -> String? {
        if view.accessibilityIdentifier == id { return view.accessibilityLabel }
        for sub in view.subviews {
            if let found = mark(id, in: sub) { return found }
        }
        return nil
    }

    /// 印が期待する値になるまで、状態を見て待つ（最大3秒）。読めた最後の値を返す
    private func value(of id: String, expecting expected: String) async -> String? {
        let deadline = ContinuousClock.now + .seconds(3)
        var last = mark(id, in: window)
        while last != expected, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
            last = mark(id, in: window)
        }
        return last
    }

    /// 印が消えるまで待つ（最大3秒）。消えたら true
    private func gone(_ id: String) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while mark(id, in: window) != nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return mark(id, in: window) == nil
    }

    func testRootStaysDarkAndTheSettingsSheetFollowsTheWindow() async throws {
        try mountScreen()
        window.overrideUserInterfaceStyle = .light
        app.openSettings()
        let sheetLight = await value(of: "mark.sheet.scheme", expecting: "light")
        XCTAssertEqual(sheetLight, "light", "窓が明るい時、設定シートは明るい")
        XCTAssertEqual(window.traitCollection.userInterfaceStyle, .light, "窓の実効値も明るい")
        XCTAssertEqual(mark("mark.screen.column.scheme", in: window), "dark", "窓が明るくても、PC の画面の列は暗い")

        window.overrideUserInterfaceStyle = .dark
        let sheetDark = await value(of: "mark.sheet.scheme", expecting: "dark")
        XCTAssertEqual(sheetDark, "dark", "開いたまま窓の見え方が替わると、設定シートも替わる")
        XCTAssertEqual(window.traitCollection.userInterfaceStyle, .dark, "窓の実効値も暗い")
        XCTAssertEqual(mark("mark.screen.column.scheme", in: window), "dark", "シートが替わっても、PC の画面の列は暗いまま")

        window.overrideUserInterfaceStyle = .light
        let sheetLightAgain = await value(of: "mark.sheet.scheme", expecting: "light")
        XCTAssertEqual(sheetLightAgain, "light", "明るい方へ戻しても、シートが追従する")
        XCTAssertEqual(mark("mark.screen.column.scheme", in: window), "dark", "明へ戻した後も、列は暗い")

        app.closeSettings()
        let closed = await gone("mark.sheet.scheme")
        XCTAssertTrue(closed, "設定シートの印が消えた（閉じた）")
        let columnAfterClose = await value(of: "mark.screen.column.scheme", expecting: "dark")
        XCTAssertEqual(columnAfterClose, "dark", "設定を閉じた後も、列は暗い")
    }
}
