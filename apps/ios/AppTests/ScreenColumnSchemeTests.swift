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
    /// 窓の根の DarkChrome の外に置く配色の印。窓の見え方が、ここまで伝わったかを見る（伝わる前の値を読まないため）
    private var control: UIHostingController<SchemeMark>!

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
        control = nil
        models = nil
        world = nil
        app = nil
    }

    /// 画面を出す。`dark` は、窓の根の DarkChrome（既定で付く。外すと、列と行の試験が両方落ちる事を見る時だけ false）
    private func mountScreen(dark: Bool = true) throws {
        let m = models!
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        let root = dark ? AnyView(screen.background(DarkChrome())) : AnyView(screen)
        window = try mountForTest(root)
        control = UIHostingController(rootView: SchemeMark(id: "mark.control.scheme"))
        control.view.frame = CGRect(x: 0, y: 0, width: 20, height: 20)
        control.view.backgroundColor = .clear
        window.addSubview(control.view)
    }

    /// 印の配色（id の印を、窓の中から探す）
    private func scheme(id: String, in view: UIView) -> String? {
        if view.accessibilityIdentifier == id { return view.accessibilityLabel }
        for sub in view.subviews {
            if let found = scheme(id: id, in: sub) { return found }
        }
        return nil
    }

    /// 窓の見え方を変え、その変化が「窓の外の印」に伝わるまで待つ。伝わった後、画面の印をもう一度待ってから読む
    private func setWindowStyle(_ style: UIUserInterfaceStyle, named name: String) async {
        window.overrideUserInterfaceStyle = style
        let deadline = ContinuousClock.now + .seconds(3)
        while scheme(id: "mark.control.scheme", in: window) != name, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(scheme(id: "mark.control.scheme", in: window), name, "（前提）窓の見え方 \(name) が、窓の外の印まで伝わった")
        try? await Task.sleep(for: .milliseconds(300))   // 画面の描き直しを待つ（同じ描画の中で替わる）
    }

    /// 印（id）の配色。期待する値になるまで、最大3秒、状態を見て待つ。読めた最後の値を返す
    private func readScheme(id: String, expecting expected: String) async -> String? {
        let deadline = ContinuousClock.now + .seconds(3)
        var last = scheme(id: id, in: window)
        while last != expected, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
            last = scheme(id: id, in: window)
        }
        return last
    }

    /// 押せる知らせの行も、明るい設定でも暗い配色（列の中。窓の根は DarkChrome）
    func testArrivalRowStaysDarkWhetherTheWindowIsLightOrDark() async throws {
        try mountScreen()
        app.sceneAttached(capture: .inactive)   // 覆いを外す（押せる知らせの行は、覆いの外でだけ出る）
        await app.scenePhaseChanged(.active)
        app.showArrival(source: "a", id: "a~x1", count: 1, heading: "題A")
        let row = await testMarkAppears("mark.screen.arrival", in: window)
        XCTAssertNotNil(row, "（前提）押せる知らせの行が出ている")
        await setWindowStyle(.light, named: "light")
        let light = await readScheme(id: "mark.screen.arrival.scheme", expecting: "dark")
        XCTAssertEqual(light, "dark", "明るい設定でも、押せる知らせの行は暗い配色")
        await setWindowStyle(.dark, named: "dark")
        let dark = await readScheme(id: "mark.screen.arrival.scheme", expecting: "dark")
        XCTAssertEqual(dark, "dark", "暗い設定でも、押せる知らせの行は暗い配色")
    }

    func testColumnStaysDarkWhetherTheWindowIsLightOrDark() async throws {
        try mountScreen()
        await setWindowStyle(.light, named: "light")
        let light = await readScheme(id: "mark.screen.column.scheme", expecting: "dark")
        XCTAssertEqual(light, "dark", "明るい設定でも、列は暗い配色")
        await setWindowStyle(.dark, named: "dark")
        let dark = await readScheme(id: "mark.screen.column.scheme", expecting: "dark")
        XCTAssertEqual(dark, "dark", "暗い設定でも、列は暗い配色")
    }
}
