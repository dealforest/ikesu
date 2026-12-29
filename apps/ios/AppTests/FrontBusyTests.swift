import XCTest
import SwiftUI
import UIKit
import PhotosUI
@testable import Ikesu
import IkesuFeatures

/// 外から開く入口の「前に出ている物」の試験（PR-S1 番号 3: E14・E15・E16）。窓と画面を本物で載せて見る
@MainActor final class FrontBusyTests: XCTestCase {
    private var folder: URL!
    private var windows: [UIWindow] = []

    override func setUp() async throws {
        folder = try makeTempFolder()
    }

    override func tearDown() async throws {
        for w in windows {
            w.rootViewController?.dismiss(animated: false)   // 出しっぱなしのシートを残すと、次の試験の答えが変わる
            w.isHidden = true
        }
        windows = []
        try? FileManager.default.removeItem(at: folder)
    }

    private func makeApp(_ cover: PrivacyCoverWindow) -> AppModel {
        AppModel(makeTestDependencies(cover: cover, secrets: MemorySecrets(),
                                      operateKey: SecureEnclaveOperateKey(secrets: MemorySecrets()),
                                      machinesFile: folder.appendingPathComponent("machines.json"),
                                      mediaRoot: folder))
    }

    /// E14: 📎 を押した直後（まだ選ぶ画面は出ていない）も、前に出ている物として数える。押す前は数えない
    func testE14_attachPressedCountsAsFrontBusy() async throws {
        let cover = PrivacyCoverWindow()
        let app = makeApp(cover)
        let m = ScreenModels(app: app)
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        let window = try mountForTest(screen)
        windows.append(window)
        try await waitFor { m.pickBusy != nil }   // 画面が入れ終わるのを待つ（onAppear）
        XCTAssertFalse(m.frontBusy, "何も出ていない時は、false")
        m.onAttachment?()   // 📎 を押した
        try await waitFor { m.frontBusy }
        XCTAssertTrue(m.frontBusy, "📎 を押した直後は、前に出ている物がある")
    }

    /// E15: 窓に出ている画面は FrontSurface が見つける。閉じる操作の直後は、まだ出ている。閉じ終わったら出ていない
    func testE15_presentingIsSeenUntilTheSheetIsGone() async throws {
        let host = try mountForTest(Color.clear)
        let cover = try mountForTest(Color.clear)
        windows += [host, cover]
        let root = try XCTUnwrap(host.rootViewController)
        // 前の試験が残した出しっぱなしを、片付けてから数える（同じ場面の窓に残っていると、答えが変わる）
        for w in cover.windowScene?.windows ?? [] where w !== cover { w.rootViewController?.dismiss(animated: false) }
        try await waitFor { !FrontSurface.presenting(besides: cover) }
        XCTAssertFalse(FrontSurface.presenting(besides: cover), "何も出ていない時は false")
        var shown = false
        root.present(UIViewController(), animated: true) { shown = true }   // 出し終わるのを待つ（出している途中に閉じない）
        try await waitFor { shown }
        XCTAssertTrue(FrontSurface.presenting(besides: cover), "出ている間は true")
        var closed = false
        root.dismiss(animated: true) { closed = true }
        XCTAssertTrue(FrontSurface.presenting(besides: cover), "閉じる操作の直後（閉じている途中）も true")
        try await waitFor { closed }
        XCTAssertFalse(FrontSurface.presenting(besides: cover), "閉じ終わった後は false")
    }

    /// E15（隠れた窓）: 隠した窓に出しっぱなしで残った画面は、前に出ている物として数えない。同じ画面を見える窓に出すと、数える
    func testE15_presentedScreenOnAHiddenWindowIsNotCountedButCountedWhenVisible() async throws {
        let hidden = try mountForTest(Color.clear)
        let cover = try mountForTest(Color.clear)
        windows += [hidden, cover]
        hidden.isHidden = true
        let root = try XCTUnwrap(hidden.rootViewController)
        root.present(UIViewController(), animated: false)
        try await waitFor { root.presentedViewController != nil }
        XCTAssertFalse(FrontSurface.presenting(besides: cover), "隠した窓に出している画面は、数えない")
        hidden.isHidden = false
        XCTAssertTrue(FrontSurface.presenting(besides: cover), "同じ画面を見える窓に出すと、数える")
        root.dismiss(animated: false)
    }

    /// E16: 本物の RootView を、PC 1台で載せる。載せる前に外から開いた要求は、前面になった時に開く
    func testE16_requestBeforeMountOpensOnceRootViewIsFront() async throws {
        let cover = PrivacyCoverWindow()
        let app = makeApp(cover)
        try app.addMachine(machineOf("A"))
        let models = ScreenModels(app: app)
        app.requestDecisionsFromOutside()
        XCTAssertFalse(app.ui.showDecisions, "載せる前は、まだ出ない")
        let window = try mountForTest(RootView(app: app, cover: cover, models: models))
        windows.append(window)
        defer { cover.hide() }
        app.captureStateChanged(.inactive)   // 収録の状態が決まり、覆いが外れる
        await app.scenePhaseChanged(.active)
        try await waitFor { app.ui.showDecisions }
        XCTAssertTrue(app.ui.showDecisions, "前面になったら、一覧が出る")
    }

    /// 条件が成り立つまで、最大3秒、20ms ごとに状態を見る（画面の出し入れは、時間がかかる。決まった時間の sleep は使わない）
    private func untilTrue(_ cond: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !cond() {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    private func screenView(_ app: AppModel, _ m: ScreenModels) -> ScreenView {
        ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                   files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                   touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
    }

    /// E14（続き）: 写真を選ぶ画面（長押しのメニューの「写真を送る」と同じ入口）は、出ている間・前に出ている物として数える。閉じると数えない
    func testE14_pickerPresentedCountsUntilItIsDismissed() async throws {
        let (kit, w) = startedApp()
        _ = try await addOperableWithScreen(kit, w, "a", terminal: FakeTerminal(w.rec))
        let m = ScreenModels(app: kit)
        let window = try mountForTest(screenView(kit, m))
        windows.append(window)
        let coverWindow = try mountForTest(Color.clear)
        windows.append(coverWindow)
        let mark = await testMarkAppears("mark.screen.menu", in: window)   // 画面の入口が済むまで待つ
        XCTAssertNotNil(mark)
        XCTAssertFalse(m.frontBusy, "何も出ていない時は、false")
        m.touch.onPickPhoto?()   // 写真を送る
        let shown = await untilTrue { m.frontBusy }
        XCTAssertTrue(shown, "写真を送る入口から、前に出ている物になる")
        let presented = await untilTrue { self.presentedPicker(in: window) != nil }   // 写真の画面が実際に出るまで待つ
        XCTAssertTrue(presented, "写真の選ぶ画面が出る")
        XCTAssertTrue(FrontSurface.presenting(besides: coverWindow), "選ぶ画面が出ている間は、前に出ている物")
        // 取り消す: 写真の画面の「キャンセル」は、選んだ物が空で、デリゲートに返る（ふつうの取り消し）
        let picker = try XCTUnwrap(presentedPicker(in: window))
        picker.delegate?.picker(picker, didFinishPicking: [])
        let gone = await untilTrue { !m.frontBusy }
        XCTAssertTrue(gone, "取り消したら、数えない")
        let surfaceGone = await untilTrue { !FrontSurface.presenting(besides: coverWindow) }   // 閉じ終わるまで待つ
        XCTAssertTrue(surfaceGone, "閉じ終わったら、窓に出ている物も無い")
    }

    /// 場面の窓ごとの出ている物の鎖（presentedViewController と子）から、写真の選ぶ画面を探す
    private func presentedPicker(in window: UIWindow) -> PHPickerViewController? {
        for w in window.windowScene?.windows ?? [] {
            var current = w.rootViewController
            while let vc = current {
                if let picker = vc as? PHPickerViewController { return picker }
                for child in vc.children { if let picker = child as? PHPickerViewController { return picker } }
                current = vc.presentedViewController
            }
        }
        return nil
    }

    /// E14（続き）: ペインの文字の画面は、出ている間は前に出ている物。閉じると数えない
    func testE14_paneTextCountsUntilClosed() async throws {
        let (kit, w) = startedApp()
        let terminal = FakeTerminal(w.rec)
        terminal.text = "ペインの文字"
        _ = try await addOperableWithScreen(kit, w, "a", terminal: terminal)
        let m = ScreenModels(app: kit)
        let window = try mountForTest(screenView(kit, m))
        windows.append(window)
        let mark = await testMarkAppears("mark.screen.menu", in: window)   // 画面の入口が済むまで待つ
        XCTAssertNotNil(mark)
        m.touch.longPress(col: 0, row: 0)   // 長押しのメニューを出し、「ペインの文字をコピー」を選ぶ
        XCTAssertTrue(m.frontBusy, "（メニューが出ている）")
        m.touch.choose(.paneText)
        XCTAssertNotNil(m.touch.paneText, "ペインの文字の画面が出る")
        XCTAssertTrue(m.frontBusy, "ペインの文字が出ている間は、前に出ている物")
        m.touch.closePaneText()
        XCTAssertFalse(m.frontBusy, "閉じたら、数えない")
    }

    /// E14（続き）: PC のメニュー・長押しのメニューは、前に出ている物として数える。閉じると数えない
    func testE14_menusCountAsFrontBusy() async throws {
        let cover = PrivacyCoverWindow()
        let app = makeApp(cover)
        let m = ScreenModels(app: app)
        windows.append(try mountForTest(screenView(app, m)))
        try await waitFor { m.pickBusy != nil }
        XCTAssertFalse(m.frontBusy, "何も出ていない時は、false")
        m.touch.secondaryTap(col: 0, row: 0)   // PC のメニュー
        XCTAssertTrue(m.frontBusy, "PC のメニューが出ている間は、前に出ている物")
        m.touch.dismissMenu()
        XCTAssertFalse(m.frontBusy, "閉じたら、数えない")
        m.touch.longPress(col: 0, row: 0)   // 長押しのメニュー
        XCTAssertTrue(m.frontBusy, "長押しのメニューが出ている間は、前に出ている物")
        m.touch.dismissMenu()
    }

    /// E15（続き）: 設定のシート。出す → 閉じる途中（まだ出ている）→ 閉じ終わり（出ていない）
    func testE15_settingsSheetCountsUntilItIsGone() async throws {
        let cover = PrivacyCoverWindow()
        let app = makeApp(cover)
        let m = ScreenModels(app: app)
        app.start()                          // 起動（外から開く要求は、起動の後でないと受けない）
        try app.addMachine(machineOf("A"))   // 一覧を開ける（PC が0台では、外から開く要求は捨てられる）
        app.captureStateChanged(.inactive)
        await app.scenePhaseChanged(.active)
        let window = try mountForTest(screenView(app, m))
        windows.append(window)
        let coverWindow = try mountForTest(Color.clear)
        windows.append(coverWindow)
        app.frontBusy = { FrontSurface.presenting(besides: coverWindow) }   // 本番（wireFront）と同じく、窓に出ている物で前に出ている物を数える
        try await waitFor { m.pickBusy != nil }
        XCTAssertFalse(FrontSurface.presenting(besides: coverWindow), "何も出ていない時は false")
        app.ui.showSettings = true   // 設定を出す
        try await waitFor { window.rootViewController?.presentedViewController != nil }
        try await waitFor { window.rootViewController?.presentedViewController?.transitionCoordinator == nil }   // 出し終わるのを待つ（出している途中に閉じない）
        XCTAssertTrue(FrontSurface.presenting(besides: coverWindow), "設定のシートが出ている間は true")
        app.closeSettings()
        XCTAssertTrue(FrontSurface.presenting(besides: coverWindow), "閉じる途中（まだ出ている）も true")
        app.requestDecisionsFromOutside()   // 閉じかけに来た外から開く要求
        try await waitFor { window.rootViewController?.presentedViewController == nil }
        XCTAssertFalse(FrontSurface.presenting(besides: coverWindow), "閉じ終わった後は false")
        for _ in 0..<200 { await Task.yield() }
        XCTAssertFalse(app.ui.showDecisions, "閉じかけに来た要求は、閉じ終わった後に一覧を出さない")
        app.requestDecisionsFromOutside()   // 対照: 閉じ終わった後の要求は、一覧を出す（これが出ないなら、上の「出ない」は何も確かめていない）
        await app.scenePhaseChanged(.active)   // 前面へ戻る道（Lifecycle が要求を消費する）
        await settle()
        XCTAssertTrue(app.ui.showDecisions, "対照: 閉じ終わった後の要求は、一覧を出す（canOpen \(app.canOpenDecisionsFromOutside)・covered \(app.covered)・host \(app.overlayHost)・settings \(app.ui.showSettings)）")
    }

    /// E16（続き）: 幅で変わる。狭い幅（iPhone）は一覧がシートで出て、前に出ている物になる。広い幅（iPad）は一覧が画面の中に出て、シートは出ない。
    /// どちらの幅が来るかは、端末の幅で決まる（iPhone の試験では狭い幅を、iPad の試験では広い幅を見る）
    func testE16_requestOpensAsSheetOnlyWhenNarrow() async throws {
        let cover = PrivacyCoverWindow()
        let app = makeApp(cover)
        try app.addMachine(machineOf("A"))
        let models = ScreenModels(app: app)
        let window = try mountForTest(RootView(app: app, cover: cover, models: models))
        windows.append(window)
        let coverWindow = try mountForTest(Color.clear)
        windows.append(coverWindow)
        defer { cover.hide() }
        let narrow = window.traitCollection.horizontalSizeClass == .compact
        try await waitFor { app.ui.compactWidth == narrow }   // 幅が決まるのを待つ（画面が入れる）
        app.captureStateChanged(.inactive)
        await app.scenePhaseChanged(.active)
        app.requestDecisionsFromOutside()
        try await waitFor { app.ui.showDecisions }
        if narrow {
            try await waitFor { FrontSurface.presenting(besides: coverWindow) }
            XCTAssertTrue(FrontSurface.presenting(besides: coverWindow), "狭い幅: 一覧はシートで出て、前に出ている物")
        } else {
            for _ in 0..<200 { await Task.yield() }
            XCTAssertFalse(FrontSurface.presenting(besides: coverWindow), "広い幅: 一覧は画面の中に出て、シートは出ない")
        }
    }

    /// E17: 起動の配線（IkesuApp.wireFront）を呼ぶ前は、入口が無い。呼んだ後は、3つの入口と frontBusy がつながる。設定を出すと frontBusy は true
    func testE17_wireFrontConnectsTheEntryAndFrontBusy() async throws {
        let saved = (OutsideEntry.openDecisions, OutsideEntry.snooze, OutsideEntry.fired)
        defer { (OutsideEntry.openDecisions, OutsideEntry.snooze, OutsideEntry.fired) = saved }   // 3つの口は、元の値へ戻す
        OutsideEntry.openDecisions = nil
        OutsideEntry.snooze = nil
        OutsideEntry.fired = nil
        let cover = PrivacyCoverWindow()
        cover.attach(to: try testWindowScene())
        defer { cover.hide() }
        let app = makeApp(cover)
        let m = ScreenModels(app: app)
        XCTAssertNil(app.frontBusy, "配線の前は、frontBusy が無い")
        XCTAssertNil(OutsideEntry.openDecisions, "配線の前は、入口が無い")
        IkesuApp.wireFront(app, models: m, cover: cover)
        XCTAssertNotNil(app.frontBusy)
        XCTAssertNotNil(OutsideEntry.openDecisions)
        XCTAssertNotNil(OutsideEntry.snooze)
        XCTAssertNotNil(OutsideEntry.fired)
        let window = try mountForTest(screenView(app, m))
        windows.append(window)
        try await waitFor { m.pickBusy != nil }
        // 前の試験が残した出しっぱなしを片付けてから数える（同じ場面の窓に残っていると、答えが変わる）
        for w in cover.window?.windowScene?.windows ?? [] where w !== cover.window { w.rootViewController?.dismiss(animated: false) }
        try await waitFor { app.frontBusy?() == false }
        XCTAssertEqual(app.frontBusy?(), false, "何も出ていない時は false")
        app.ui.showSettings = true
        try await waitFor { window.rootViewController?.presentedViewController != nil }
        XCTAssertEqual(app.frontBusy?(), true, "設定を出すと true")
    }
}
