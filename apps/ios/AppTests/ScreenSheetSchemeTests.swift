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
    private var link: FakeLink!
    private var models: ScreenModels!
    private var window: UIWindow!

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
        link = nil
        world = nil
        app = nil
    }

    private func mountScreen(compact: Bool = false) throws {
        let m = models!
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        window = compact ? try mountForTest(screen.environment(\.horizontalSizeClass, .compact).background(DarkChrome()))
            : try mountForTest(screen.background(DarkChrome()))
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

    /// PC から届いたメニュー・長押しのメニュー・📎 も、同じく暗い
    func testMenusAndAttachStayDark() async throws {
        try mountScreen()
        window.overrideUserInterfaceStyle = .light
        try await waitFor { self.link.sent.filter { $0["type"]?.stringValue == "screen_open" }.count >= 2 }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(2)])))
        try await waitFor { self.app.screen.screenId == 2 }
        let row = #"{"label":"閉じる項目","detail":"","separator":false,"disabled":false,"status":""}"#
        let sheets: [(String, () -> Void, () -> Void)] = [
            ("メニュー", { self.signal(#"{"kind":"menu","title":"spaces","sel":0,"filterable":false,"items":[\#(row)]}"#) },
             { self.signal(#"{"kind":"none"}"#) }),
            ("長押し", { self.models.touch.longPress(col: 1, row: 1) }, { self.models.touch.dismissMenu() }),
            ("写真・ファイル", { self.models.onAttachment?() }, {}),
        ]
        for (name, open, close) in sheets {
            open()
            let shown = await value(of: "mark.sheet.scheme", expecting: "dark")
            XCTAssertEqual(shown, "dark", "\(name): 窓が明るくても暗い")
            close()
            guard name != "写真・ファイル" else { break }   // 閉じる口は画面の中のボタンだけ。最後に見て、窓ごと片付ける
            let closed = await gone("mark.sheet.scheme")
            XCTAssertTrue(closed, "\(name): 閉じた")
        }
    }

    /// 判断待ちのパネルのシート（狭い幅）は、OS に従う。前に暗いシートを出した後でも同じ
    func testDecisionsSheetFollowsTheWindow() async throws {
        try mountScreen(compact: true)
        window.overrideUserInterfaceStyle = .light
        try await waitFor { self.app.ui.compactWidth }
        app.setMachineListShown(true)
        let list = await value(of: "mark.sheet.scheme", expecting: "dark")
        XCTAssertEqual(list, "dark", "前提: PC の一覧は暗い")
        app.setMachineListShown(false)
        let closed = await gone("mark.sheet.scheme")
        XCTAssertTrue(closed)
        for style in [UIUserInterfaceStyle.light, .dark] {
            window.overrideUserInterfaceStyle = style
            app.setDecisionsShown(true, byUser: true)
            let found = await testMarkAppears("mark.decisions.panel", in: window)
            let panel = try XCTUnwrap(found, "前提: パネルのシートが出る")
            try await waitFor { panel.traitCollection.userInterfaceStyle == style }
            XCTAssertEqual(panel.traitCollection.userInterfaceStyle, style, "パネルの見え方が OS（窓）に従わない")
            app.setDecisionsShown(false)
            let gonePanel = await gone("mark.decisions.panel")
            XCTAssertTrue(gonePanel, "閉じた")
        }
    }

    /// 暗いシートが閉じきる前に判断待ちのパネルを出しても、OS に従う（SwiftUI は、入れ物の画面を使い回す）
    func testDecisionsSheetOpenedWhileADarkSheetIsClosingFollowsTheWindow() async throws {
        try mountScreen(compact: true)
        window.overrideUserInterfaceStyle = .light
        try await waitFor { self.app.ui.compactWidth }
        app.setMachineListShown(true)
        let list = await value(of: "mark.sheet.scheme", expecting: "dark")
        XCTAssertEqual(list, "dark", "前提: PC の一覧は暗い")
        let sheet = try XCTUnwrap(window.rootViewController?.presentedViewController)
        try await waitFor { !sheet.isBeingPresented }
        app.setMachineListShown(false)
        try await waitFor { sheet.isBeingDismissed }
        app.setDecisionsShown(true, byUser: true)
        let found = await testMarkAppears("mark.decisions.panel", in: window)
        let panel = try XCTUnwrap(found, "前提: パネルのシートが出る")
        let light = await settle { panel.traitCollection.userInterfaceStyle == .light }
        XCTAssertTrue(light, "パネルに、前のシートの暗い指定が残っている")
    }

    /// PC の合図（画面の番号 2 の、ikesu-ui の OSC）
    private func signal(_ json: String) {
        let bytes = Data([0x1B]) + Data("]7767;ikesu-ui;".utf8) + Data(Data(json.utf8).base64EncodedString().utf8) + Data([0x07])
        link.emit(.message(jmsg("screen_data", ["screen": .int(2), "data": .string(bytes.base64EncodedString())])))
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
