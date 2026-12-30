import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 窓の根の画面も、PC の画面から出すシートも、OS の見え方に関係なく暗い。窓そのものの見え方は変えない（判断待ちのパネルのシートとビューアは OS に従うため）。本物の ScreenView で見る。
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

    /// 窓（OS の代わり）が明るくても、PC の画面から出すシートは暗い。窓と、PC の画面の列には影響しない
    func testSheetsStayDarkWhateverTheWindowIs() async throws {
        try mountScreen()
        window.overrideUserInterfaceStyle = .light
        let sheets: [(String, () -> Void, () -> Void)] = [
            ("設定", { self.app.openSettings() }, { self.app.closeSettings() }),
            ("PC の一覧", { self.app.setMachineListShown(true) }, { self.app.setMachineListShown(false) }),
            ("PC を追加", { self.app.openAddMachine() }, { self.app.setMachineListShown(false) }),
        ]
        for (name, open, close) in sheets {
            open()
            let shown = await value(of: "mark.sheet.scheme", expecting: "dark")
            XCTAssertEqual(shown, "dark", "\(name): 窓が明るくても暗い")
            XCTAssertEqual(window.traitCollection.userInterfaceStyle, .light, "\(name): 窓の見え方は変えない")
            XCTAssertEqual(mark("mark.screen.column.scheme", in: window), "dark", "\(name): PC の画面の列は暗いまま")
            close()
            let closed = await gone("mark.sheet.scheme")
            XCTAssertTrue(closed, "\(name): 閉じた")
            XCTAssertEqual(window.traitCollection.userInterfaceStyle, .light, "\(name): 閉じた後も、窓の見え方は変わらない")
            let column = await value(of: "mark.screen.column.scheme", expecting: "dark")
            XCTAssertEqual(column, "dark", "\(name): 閉じた後も、列は暗い")
        }
    }

    /// 開いたまま OS の明暗が替わっても、シートは暗いまま
    func testOpenSheetIgnoresTheWindowChange() async throws {
        try mountScreen()
        window.overrideUserInterfaceStyle = .dark
        app.openSettings()
        let first = await value(of: "mark.sheet.scheme", expecting: "dark")
        XCTAssertEqual(first, "dark")
        window.overrideUserInterfaceStyle = .light
        await settle()
        try await Task.sleep(for: .milliseconds(300))   // 替わるなら、この間に替わる
        XCTAssertEqual(mark("mark.sheet.scheme", in: window), "dark", "開いたまま窓が明るくなっても、シートは暗い")
        XCTAssertEqual(window.traitCollection.userInterfaceStyle, .light)
    }
}
