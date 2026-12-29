#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink
import IkesuProtocol

/// 設定を閉じた時に、保存された文字の大きさが端末へ当たる。閉じ方は2つ（アプリが閉じる・利用者が引き下げて閉じる）
@MainActor final class SettingsFontSheetTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var term: FakeTerminal!
    private var link: FakeLink!
    private var models: ScreenModels!
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        models = nil
        link = nil
        term = nil
        world = nil
        app = nil
    }

    /// 画面を窓に載せ、画面を開き、設定を開ける所まで作る
    private func prepare() async throws {
        // startedApp と同じ組み立てだが、保存の大きさが読み戻せる設定（既定の偽物は値を覚えない）を入れる
        let w = World()
        var d = w.deps()
        d.preferences = MemoryPreferences()
        let a = AppModel(d)
        try? w.key.reset()
        w.key.signing.setOutcome(.signed(Data([1])))
        a.start()
        app = a
        world = w
        term = FakeTerminal(w.rec)
        link = try await addOperableWithScreen(app, w, "a", terminal: term, name: "a")
        let m = ScreenModels(app: app)
        models = m
        window = try mountForTest(ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                             files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                             touch: m.touch, settings: m.settings, pairing: m.pairing, models: m))
        // 画面を開く（端末の囲みは、画面が開いてから作られる。作られた時に保存の大きさが当たる）
        try await waitFor { self.link.sent.filter { $0["type"]?.stringValue == "screen_open" }.count >= 2 }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(2)])))
        try await waitFor { self.app.screen.screenId == 2 }
    }

    /// 画面に付いている端末の、今の文字の大きさ（app.terminal）
    private var shownSize: Double? { app.terminal?.fontSize }

    /// 設定を開き、文字を1つ大きくする。設定の中身が出ている事まで見る（シートが出ている）
    private func openSettingsAndGrow() async throws {
        try await waitFor { self.shownSize == 13 }   // 保存が無ければ 13 pt が付いている
        app.openSettings()
        try await waitFor { self.app.ui.showSettings }
        let content = await testMarkAppears("mark.settings.deviceLine", in: window!)
        XCTAssertNotNil(content, "設定の中身が出ている")
        models.settings.stepFont(by: 1)
        XCTAssertEqual(shownSize, 13, "閉じるまでは、端末は前のまま")
    }

    /// 設定で「＋」して 14 pt にし、アプリが閉じると、端末が 14 pt になる
    func testClosingFromAppAppliesSavedSize() async throws {
        try await prepare()
        try await openSettingsAndGrow()
        app.closeSettings()
        try await waitFor { self.shownSize == 14 }
        XCTAssertEqual(shownSize, 14, "閉じた時に、保存された 14 pt を端末へ当てる")
    }

    /// 利用者が設定を引き下げて閉じた時も、同じく保存値が当たる（シートを UIKit から閉じる）
    func testDismissingByUserAppliesSavedSize() async throws {
        try await prepare()
        try await openSettingsAndGrow()
        // SwiftUI は、窓の根より奥の画面から出す。一番奥に出ている画面（設定のシート）を、利用者の引き下げと同じく閉じる
        var top = window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        let sheet = try XCTUnwrap(top, "設定のシートが出ていない")
        XCTAssertNotNil(sheet.presentedViewController ?? window?.rootViewController?.presentedViewController, "設定のシートが出ている")
        sheet.dismiss(animated: false)
        try await waitFor { self.shownSize == 14 }
        XCTAssertEqual(shownSize, 14, "利用者が閉じた時も、保存された 14 pt を端末へ当てる")
        XCTAssertFalse(app.ui.showSettings, "閉じた後は、設定は出ていない状態になる")
    }
}
#endif
