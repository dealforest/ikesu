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
/// PC へ出る screen_resize は、送りの待ち（200ms・時計の上）を進めて数える。0 の試験が空振りでない事は、直に当てて1通出る試験で見る。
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
        await flushSends()
    }

    /// 画面に付いている端末の、今の文字の大きさ（app.terminal）
    private var shownSize: Double? { app.terminal?.fontSize }

    /// 画面に付いている端末の、今の行・列
    private var shownGrid: (cols: Int64, rows: Int64)? {
        guard let g = app.terminal?.gridSize else { return nil }
        return (Int64(g.cols), Int64(g.rows))
    }

    /// PC へ出た screen_resize の（列・行）を、出た順に
    private var resizes: [(cols: Int64, rows: Int64)] {
        world.links.made.flatMap { $0.sent }.compactMap { m -> (cols: Int64, rows: Int64)? in
            guard m["type"]?.stringValue == "screen_resize", let c = m["cols"]?.intValue, let r = m["rows"]?.intValue else { return nil }
            return (c, r)
        }
    }

    /// 大きさの変化を、画面に反映させ、送りの待ち（200ms）を時計で越えて、落ち着かせる
    private func flushSends() async {
        window?.layoutIfNeeded()
        world.clock.advance(by: .milliseconds(250))
        await world.clock.settle()
    }

    /// 送りの待ちが、いつ時計に登録されても出るように、少しずつ時計を進めて、1通増えるのを待つ。その後さらに進めて、2通目が出ない事も見られるようにする
    private func flushScheduledSend(from before: Int) async throws {
        try await waitFor {
            self.window?.layoutIfNeeded()
            self.world.clock.advance(by: .milliseconds(50))
            return self.resizes.count > before
        }
        await flushSends()
        await flushSends()
    }

    /// 設定を開き、文字を1つ大きくする。設定の中身が出ている事まで見る（シートが出ている）
    private func openSettingsAndGrow() async throws {
        app.openSettings()
        try await waitFor { self.app.ui.showSettings }
        let content = await testMarkAppears("mark.settings.fontValue", in: window!)
        XCTAssertNotNil(content, "設定の中身が出ている")
        models.settings.stepFont(by: 1)
        XCTAssertEqual(shownSize, 13, "閉じるまでは、端末は前のまま")
    }

    /// 送りの仕組みが動く証拠: 直に大きさを当てると、PC へ1通出て、その行・列は端末の今の値と同じ
    func testControlDirectFontChangeSendsOneResize() async throws {
        try await prepare()
        let before = resizes.count
        app.terminal?.fontSize = 16
        try await flushScheduledSend(from: before)
        XCTAssertEqual(resizes.count, before + 1, "直に当てると、PC へ screen_resize が1通出る")
        XCTAssertEqual(resizes.last?.cols, shownGrid?.cols, "送った列は、端末の今の列")
        XCTAssertEqual(resizes.last?.rows, shownGrid?.rows, "送った行は、端末の今の行")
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

    /// 設定を出したまま、3回大きくしても、端末は 13 pt のままで、PC へ screen_resize は出ない
    func testGrowingWhileSettingsShownSendsNoResize() async throws {
        try await prepare()
        let before = resizes.count
        app.openSettings()
        let content = await testMarkAppears("mark.settings.fontValue", in: window!)
        XCTAssertNotNil(content, "設定の中身が出ている")
        models.settings.stepFont(by: 1)
        models.settings.stepFont(by: 1)
        models.settings.stepFont(by: 1)
        await flushSends()
        XCTAssertEqual(shownSize, 13, "設定を出している間は、端末は前の 13 pt のまま")
        XCTAssertEqual(resizes.count, before, "設定を出したまま大きくしても、PC へ screen_resize が出ない")
    }

    /// 設定を出したまま端末を別のものに付け替えても、新しい端末へは当てた 13 pt を入れる（保存の 14 は使わない）。PC へ screen_resize も出ない
    func testReattachWhileSettingsShownSendsNoResize() async throws {
        try await prepare()
        let before = resizes.count
        app.openSettings()
        let content = await testMarkAppears("mark.settings.fontValue", in: window!)
        XCTAssertNotNil(content, "設定の中身が出ている")
        models.settings.stepFont(by: 1)   // 保存は 14。端末へはまだ当てない
        let other = FakeTerminal(world.rec)
        app.attachTerminal(other)         // 端末が別のものに付け替わった（TerminalContainer が新しい端末を付ける道）
        models.touch.terminalAttached()
        await flushSends()
        XCTAssertEqual(other.fontSize, 13, "設定の間は、当てた 13 pt を新しい端末にも使う")
        XCTAssertEqual(resizes.count, before, "付け替えても、PC へ screen_resize が出ない")
    }

    /// ピンチで 26 pt にして、同じ画面のまま設定を開くと、設定は 26 を出し、「＋」で 27 になり、閉じると端末が 27 になる（モデルを作り直さない）
    func testPinchedSizeIsShownInSettingsAndGrowsFromIt() async throws {
        try await prepare()
        models.touch.pinchChanged(scale: 2)
        models.touch.pinchEnded()
        try await waitFor { self.shownSize == 26 }
        app.openSettings()
        let content = await testMarkAppears("mark.settings.fontValue", in: window!)
        XCTAssertNotNil(content, "設定の中身が出ている")
        let value = await scrollToMark("mark.settings.fontValue", in: window!)
        XCTAssertEqual(value?.accessibilityLabel, "26 pt", "設定は、ピンチで変えた 26 を出す")
        let pressed = await testPress("settings.fontLarger", in: window!)
        XCTAssertTrue(pressed, "「＋」を押せる")
        let grown = await settle { self.models.settings.terminalFontSize == 27 }
        XCTAssertTrue(grown, "「＋」で 27")
        app.closeSettings()
        try await waitFor { self.shownSize == 27 }
        XCTAssertEqual(shownSize, 27, "閉じると、保存の 27 を端末へ当てる")
    }

    /// 設定の「×」で閉じても、保存の大きさが当たり、PC へ screen_resize が1回出る（閉じ方の1つ）
    func testCloseButtonAppliesSavedSizeAndSendsOneResize() async throws {
        try await prepare()
        let before = resizes.count
        try await openSettingsAndGrow()
        let pressed = pressClose(in: window!)   // 読み上げの名前「閉じる」で、一番奥の画面（設定のシート）の中から押す
        XCTAssertTrue(pressed, "「×」を押せる")
        try await waitFor { self.shownSize == 14 }
        XCTAssertEqual(shownSize, 14, "「×」で閉じた時も、保存された 14 pt を端末へ当てる")
        XCTAssertFalse(app.ui.showSettings, "閉じた後は、設定は出ていない")
        try await flushScheduledSend(from: before)
        XCTAssertEqual(resizes.count, before + 1, "「×」で閉じた時も、PC へ screen_resize が1回出る")
        XCTAssertEqual(resizes.last?.cols, shownGrid?.cols, "送った列は、端末の今の列")
        XCTAssertEqual(resizes.last?.rows, shownGrid?.rows, "送った行は、端末の今の行")
    }

    /// 設定で「＋」して 14 pt にし、アプリが閉じると、端末が 14 pt になり、PC へ screen_resize が1回出て、端末の行・列と同じ
    func testClosingFromAppSendsOneResizeMatchingTheGrid() async throws {
        try await prepare()
        let before = resizes.count
        try await openSettingsAndGrow()
        app.closeSettings()
        try await waitFor { self.shownSize == 14 }
        XCTAssertEqual(shownSize, 14, "閉じた時に、保存された 14 pt を端末へ当てる")
        try await flushScheduledSend(from: before)
        XCTAssertEqual(resizes.count, before + 1, "閉じた時に、PC へ screen_resize が1回出る")
        XCTAssertEqual(resizes.last?.cols, shownGrid?.cols, "送った列は、端末の今の列")
        XCTAssertEqual(resizes.last?.rows, shownGrid?.rows, "送った行は、端末の今の行")
    }

    /// 利用者が設定を引き下げて閉じた時も、同じく保存値が当たり、PC へ screen_resize が1回出る（シートを UIKit から閉じる）
    func testDismissingByUserSendsOneResizeMatchingTheGrid() async throws {
        try await prepare()
        let before = resizes.count
        try await openSettingsAndGrow()
        // SwiftUI は、窓の根より奥の画面から出す。一番奥に出ている画面（設定のシート）を、利用者の引き下げと同じく閉じる
        var top = window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        let sheet = try XCTUnwrap(top, "設定のシートが出ていない")
        sheet.dismiss(animated: false)
        try await waitFor { self.shownSize == 14 }
        XCTAssertEqual(shownSize, 14, "利用者が閉じた時も、保存された 14 pt を端末へ当てる")
        XCTAssertFalse(app.ui.showSettings, "閉じた後は、設定は出ていない状態になる")
        try await flushScheduledSend(from: before)
        XCTAssertEqual(resizes.count, before + 1, "利用者が閉じた時も、PC へ screen_resize が1回出る")
        XCTAssertEqual(resizes.last?.cols, shownGrid?.cols, "送った列は、端末の今の列")
        XCTAssertEqual(resizes.last?.rows, shownGrid?.rows, "送った行は、端末の今の行")
    }

    /// 次の段（キーの使い方）を出したまま設定を閉じたら、もう一度開いた時は一覧（根）から始まる
    func testReopenedSettingsStartAtRootAfterClosingOnKeyGuide() async throws {
        try await prepare()
        app.openSettings()
        let root = await testMarkAppears("mark.settings.fontValue", in: window!)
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
        let again = await testMarkAppears("mark.settings.fontValue", in: window!)
        XCTAssertNotNil(again, "もう一度開いた設定の一覧が出ている")
        let staysAtRoot = await testMarkStaysAbsent("mark.settings.keyGuide.0", for: .milliseconds(300), in: window!)
        XCTAssertTrue(staysAtRoot, "もう一度開いた時は、次の段から始まらない（根から始まる）")
    }

    /// 「接続情報を貼って追加」を出している間に、QR の登録が始まったら、次の段は消え、登録の画面（やめる）が見える。やめると「PC を追加」へ戻る
    func testRegistrationStartedWhileOnManualPageShowsItInAddMachine() async throws {
        try await prepare()
        app.openAddMachine()
        let root = await testMarkAppears("mark.settings.scanQR", in: window!)
        XCTAssertNotNil(root, "「PC を追加」が出ている")
        _ = await scrollToMark("mark.settings.manualLink", in: window!)
        let pressed = await testPress("settings.manualLink", in: window!)
        XCTAssertTrue(pressed, "「接続情報を貼って追加」の行を押して、次の段へ進める")
        let page = await testMarkAppears("mark.settings.deviceLine", in: window!)
        XCTAssertNotNil(page, "次の段が出ている")
        models.pairing.begin()
        let cancel = await testElementAppears("pairing.cancel", in: window!)
        XCTAssertNotNil(cancel, "登録の画面（やめる）が出ている")
        let gone = await testMarkDisappears("mark.settings.deviceLine", in: window!)
        XCTAssertTrue(gone, "登録が始まったら、次の段は消える")
        models.pairing.cancel()
        let back = await testMarkAppears("mark.settings.scanQR", in: window!)
        XCTAssertNotNil(back, "やめると、「PC を追加」へ戻る")
        XCTAssertTrue(app.ui.addingMachine, "シートは開いたまま")
    }
}

/// 設定の「×」（閉じる）を、識別子で探して押す。読み上げと同じ道（accessibilityActivate）で押せなければ、その部品の主な操作を送る
@MainActor private func pressClose(in window: UIWindow) -> Bool {
    var stack: [UIView] = [window]
    var buttons: [UIView] = []
    while let view = stack.popLast() {
        if view.accessibilityIdentifier == "settings.close" { buttons.append(view) }
        stack.append(contentsOf: view.subviews)
    }
    guard let button = buttons.first(where: { !$0.isHidden }) ?? buttons.first else { return false }
    if button.accessibilityActivate() { return true }
    guard let control = button as? UIControl else { return false }
    control.sendActions(for: .primaryActionTriggered)
    return true
}
#endif
