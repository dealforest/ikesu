#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink
import IkesuProtocol

/// 設定の文字の大きさ。端末へ当たるのは、設定を閉じた時だけ（閉じ方は2つ: アプリが閉じる・利用者が引き下げて閉じる）。
/// 注: PC へ出る screen_resize の数は、この試験の道具では確かめられていない（画面を開いた後も、大きさの変化で1通も出ない。原因は未確認）。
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

    /// 画面を窓に載せ、画面を開く。保存の読み戻せる設定を入れる（既定の偽物は値を覚えない）
    private func prepare() async throws {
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
        try await waitFor { self.shownSize == 13 }   // 保存が無ければ 13 pt が付いている
    }

    /// 画面に付いている端末の、今の文字の大きさ（app.terminal）
    private var shownSize: Double? { app.terminal?.fontSize }

    /// 設定を開き、文字を1つ大きくする。設定の中身が出ている事まで見る（シートが出ている）
    private func openSettingsAndGrow() async throws {
        app.openSettings()
        try await waitFor { self.app.ui.showSettings }
        let content = await testMarkAppears("mark.settings.deviceLine", in: window!)
        XCTAssertNotNil(content, "設定の中身が出ている")
        models.settings.stepFont(by: 1)
        XCTAssertEqual(shownSize, 13, "閉じるまでは、端末は前のまま")
    }

    /// 7 と 28 で止まり、保存される（端末へは、まだ当てない）
    func testFontStopsAtSevenAndTwentyEightAndIsSaved() async throws {
        try await prepare()
        models.settings.stepFont(by: 100)
        XCTAssertEqual(models.settings.terminalFontSize, 28, "上は 28 で止まる")
        XCTAssertEqual(app.deps.preferences.double(TerminalInteractionModel.fontKey), 28, "28 が保存される")
        models.settings.stepFont(by: -100)
        XCTAssertEqual(models.settings.terminalFontSize, 7, "下は 7 で止まる")
        XCTAssertEqual(app.deps.preferences.double(TerminalInteractionModel.fontKey), 7, "7 が保存される")
    }

    /// 設定を出したまま、3回大きくしても、端末は前の 13 pt のまま（閉じるまで当てない）
    func testGrowingWhileSettingsShownDoesNotApply() async throws {
        try await prepare()
        app.openSettings()
        let content = await testMarkAppears("mark.settings.deviceLine", in: window!)
        XCTAssertNotNil(content, "設定の中身が出ている")
        models.settings.stepFont(by: 1)
        models.settings.stepFont(by: 1)
        models.settings.stepFont(by: 1)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(shownSize, 13, "設定を出している間は、端末は前の 13 pt のまま")
    }

    /// 設定を出したまま端末を付け直しても、保存の大きさは当てない（当て済みの 13 pt を使う）
    func testReattachWhileSettingsShownKeepsAppliedSize() async throws {
        try await prepare()
        app.openSettings()
        let content = await testMarkAppears("mark.settings.deviceLine", in: window!)
        XCTAssertNotNil(content, "設定の中身が出ている")
        models.settings.stepFont(by: 1)
        models.touch.terminalAttached()   // 端末が付け直された（TerminalContainer が呼ぶ道と同じ）
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(shownSize, 13, "設定の間は、当てた 13 pt を使う")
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
        sheet.dismiss(animated: false)
        try await waitFor { self.shownSize == 14 }
        XCTAssertEqual(shownSize, 14, "利用者が閉じた時も、保存された 14 pt を端末へ当てる")
        XCTAssertFalse(app.ui.showSettings, "閉じた後は、設定は出ていない状態になる")
    }

    /// 次の段（キーの使い方）を出したまま設定を閉じたら、もう一度開いた時は一覧（根）から始まる
    func testReopenedSettingsStartAtRootAfterClosingOnKeyGuide() async throws {
        try await prepare()
        app.openSettings()
        let root = await testMarkAppears("mark.settings.deviceLine", in: window!)
        XCTAssertNotNil(root, "設定の一覧が出ている")
        _ = await scrollToMark("mark.settings.keyGuideLink", in: window!)
        let pressed = await testPress("settings.keyGuideLink", in: window!)
        XCTAssertTrue(pressed, "「キーの使い方」の行を押して、次の段へ進める")
        let page = await testMarkAppears("mark.settings.keyGuide.0", in: window!)
        XCTAssertNotNil(page, "次の段が出ている")
        app.closeSettings()
        let gone = await testMarkDisappears("mark.settings.keyGuide.0", in: window!)
        XCTAssertTrue(gone, "閉じたら、次の段も消える")
        app.openSettings()
        let again = await testMarkAppears("mark.settings.deviceLine", in: window!)
        XCTAssertNotNil(again, "もう一度開いた設定の一覧が出ている")
        let staysAtRoot = await testMarkStaysAbsent("mark.settings.keyGuide.0", for: .milliseconds(300), in: window!)
        XCTAssertTrue(staysAtRoot, "もう一度開いた時は、次の段から始まらない（根から始まる）")
    }
}
#endif
