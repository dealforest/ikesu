import XCTest
import SwiftUI
import UIKit
import PhotosUI
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// PC の画面から写真・ファイルを選ぶ画面を出す入口の試験。窓に本物の ScreenView を載せ、
/// 写真を送る入口（長押しのメニューの「写真を送る」と同じ閉包）から、選ぶ画面が実際に出ることを見る。
/// 「待つ」は、選ぶ画面が出るまでの、状態を見る待ち（最大1秒）。
@MainActor final class ScreenPickerEntryTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var terminal: FakeTerminal!
    private var link: FakeLink!
    private var models: ScreenModels!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        terminal = FakeTerminal(w.rec)
        link = try await addOperableWithScreen(app, w, "a", terminal: terminal)
        models = ScreenModels(app: app)
    }

    override func tearDown() async throws {
        models = nil
        link = nil
        terminal = nil
        world = nil
        app = nil
    }

    private func screenView() -> ScreenView {
        let m = models!
        return ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                          files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                          touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
    }

    private func mountScreen() throws -> UIWindow {
        try mountForTest(screenView())
    }

    /// 出ている物の鎖（presentedViewController をたどる）に、写真の選ぶ画面があるか
    private func pickerIsPresented(in window: UIWindow) -> Bool {
        var current = window.rootViewController
        while let vc = current {
            if Self.isPicker(vc) { return true }
            for child in vc.children where Self.isPicker(child) { return true }
            current = vc.presentedViewController
        }
        return false
    }

    /// 写真・ファイルを選ぶ画面（PHPicker と、ファイルの UIDocumentPicker）
    private static func isPicker(_ vc: UIViewController) -> Bool {
        vc is PHPickerViewController || vc is UIDocumentPickerViewController
    }

    /// 条件が成り立つまで、最大1秒、20ms ごとに状態を見る（描画の進みを待つ）
    private func until(seconds: Int = 1, _ cond: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !cond() {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    /// 選ぶ画面が出るまで、最大3秒待つ（状態を見て待つ。閉じる動きと開く動きが続くため、1秒では足りない）
    private func waitForPicker(in window: UIWindow) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !pickerIsPresented(in: window) {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    /// 長押しのメニューの「写真を送る」と同じ入口（TerminalInteractionModel.onPickPhoto）から、写真の選ぶ画面が出る
    func testPhotoEntryFromTerminalMenuPresentsPicker() async throws {
        let window = try mountScreen()
        // 画面の入口（onAppear で、端末の押し口が入る）が済むまで待つ。目印が出れば、入口は入っている
        let ready = await testMarkAppears("mark.screen.menu", in: window)
        XCTAssertNotNil(ready)
        models.touch.onPickPhoto?()
        let shown = await waitForPicker(in: window)
        XCTAssertTrue(shown, "写真を送る入口から、選ぶ画面が出る")
        XCTAssertTrue(app.ui.pickerShown, "選ぶ画面が出ている間は、モデルへ知らせる（overlayHost が waiting）")
        XCTAssertEqual(app.overlayHost, .waiting)
    }

    /// 窓の一番上に出ている物（presentedViewController）の中に、写真・ファイルの選ぶ画面があるか（重ねて出ていない）
    private func pickerIsTopPresented(in window: UIWindow) -> Bool {
        guard let top = window.rootViewController?.presentedViewController else { return false }
        func holdsPicker(_ vc: UIViewController, depth: Int) -> Bool {
            if Self.isPicker(vc) { return true }
            guard depth > 0 else { return false }
            return vc.children.contains { holdsPicker($0, depth: depth - 1) }
        }
        return holdsPicker(top, depth: 3)
    }

    /// 結果が出るまで、画面の更新を何回か回す（決まった時間の sleep は使わない。RunLoop を空回しする）
    private func pumpFrames(_ window: UIWindow) {
        for _ in 0..<30 {
            window.layoutIfNeeded()
            RunLoop.main.run(mode: .default, before: Date())
        }
    }

    /// 送り先が無い（認証はあるが表示できない大きさ）時は、選ぶ画面を出さず、送れない理由を知らせる
    func testPickerDoesNotOpenWithoutATarget() async throws {
        let window = try mountScreen()
        _ = await testMarkAppears("mark.screen.menu", in: window)
        app.screen.setDisplayable(false)
        XCTAssertNil(app.screen.currentTarget(), "（前提）送り先が無い")
        models.touch.onPickPhoto?()
        XCTAssertNotNil(app.ui.toast, "送れない理由を知らせる")
        pumpFrames(window)
        XCTAssertFalse(app.ui.pickerShown, "送り先が無ければ、選ぶ画面は出さない（モデルの状態も変わらない）")
        XCTAssertFalse(pickerIsPresented(in: window), "窓にも、選ぶ画面は出ない")
    }

    /// 画面の番号だけが無い（認証と表示は有効）時は、送り先がある。選ぶ画面は出し、画面が開いたら送る
    func testPickerOpensWhenOnlyScreenNumberIsMissing() async throws {
        let window = try mountScreen()
        _ = await testMarkAppears("mark.screen.menu", in: window)
        link.emit(.message(jmsg("screen_closed", ["screen": .int(1)])))
        try await waitFor { link.sent.contains { $0["type"]?.stringValue == "screen_open" } && app.screen.screenId == nil }
        XCTAssertNotNil(app.screen.currentTarget(), "（前提）画面の番号が無くても、送り先はある")
        models.touch.onPickPhoto?()
        let shown = await waitForPicker(in: window)
        XCTAssertTrue(shown, "送り先があれば、選ぶ画面が出る")
    }

    /// 長押しのメニューの「写真を送る」「ファイルを送る」: メニューが閉じ終わってから、選ぶ画面が実際に出る
    func testLongPressPhotoPresentsPickerAfterMenuCloses() async throws {
        try await assertLongPressEntryPresentsPicker(.sendPhoto)
    }

    func testLongPressFilePresentsPickerAfterMenuCloses() async throws {
        try await assertLongPressEntryPresentsPicker(.sendFile)
    }

    private func assertLongPressEntryPresentsPicker(_ item: LongPressItem) async throws {
        let window = try mountScreen()
        _ = await testMarkAppears("mark.screen.menu", in: window)
        models.touch.longPress(col: 1, row: 1)
        let menuUp = await testMarkAppears("mark.screen.shortSheet", in: window)
        XCTAssertNotNil(menuUp, "（前提）長押しのメニューの中身が画面に出ている")
        models.touch.choose(item)
        let shown = await waitForPicker(in: window)
        XCTAssertTrue(shown, "メニューの項目から、選ぶ画面が実際に出る")
        XCTAssertTrue(pickerIsTopPresented(in: window), "選ぶ画面は、閉じ終わったメニューの後に出る（メニューの上に重ねない）")
    }

    /// 写真を選ぶ画面が出ている間は、PC 名の一覧（短いシート）を出さない。選ぶ画面は、そのまま出ている
    func testShortSheetWaitsWhilePickerIsShown() async throws {
        let window = try mountScreen()
        _ = await testMarkAppears("mark.screen.menu", in: window)
        models.touch.onPickPhoto?()
        let pickerUp = await waitForPicker(in: window)
        XCTAssertTrue(pickerUp, "（前提）写真を選ぶ画面が出ている")
        app.setMachineListShown(true)
        let stayedHidden = await testMarkStaysAbsent("mark.screen.shortSheet", for: .seconds(3), in: window)
        XCTAssertTrue(stayedHidden, "選ぶ画面が出ている間は、PC 名の一覧を出さない（3秒、出ないことを見る）")
        XCTAssertTrue(pickerIsTopPresented(in: window), "選ぶ画面は、そのまま出ている")

        // 選ぶ画面を閉じると、待っていた PC 名の一覧が1つだけ出る（永久に出ないままにしない）
        window.rootViewController?.presentedViewController?.dismiss(animated: false)
        let after = await testMarkAppears("mark.screen.shortSheet", in: window)
        XCTAssertNotNil(after, "選ぶ画面を閉じた後、PC 名の一覧が出る")
        XCTAssertFalse(pickerIsPresented(in: window))
        XCTAssertNil(window.rootViewController?.presentedViewController?.presentedViewController, "出ているのは一覧の1つだけ")
    }

    /// 広い幅でパネルを横に出したまま、長押しのメニューから写真を選ぶ。メニューが閉じ切るのを待つ間に幅が狭くなっても、
    /// 出るのは選ぶ画面だけで、パネルは選ぶ画面を閉じた後にシートへ移る
    func testNarrowingWhileThePickWaitsShowsOnlyThePicker() async throws {
        let box = WidthBox()
        let window = try mountForTest(WidthHost(box: box, content: screenView()))
        _ = await testMarkAppears("mark.screen.menu", in: window)
        app.setDecisionsShown(true)
        let wide = await until(seconds: 3) { !app.ui.compactWidth && app.ui.showDecisions }
        XCTAssertTrue(wide, "（前提）広い幅で、パネルを横に出している")
        XCTAssertNil(window.rootViewController?.presentedViewController, "（前提）パネルはシートではない")
        models.touch.longPress(col: 1, row: 1)
        let menuUp = await testMarkAppears("mark.screen.shortSheet", in: window)
        XCTAssertNotNil(menuUp, "（前提）長押しのメニューが出ている")

        models.touch.choose(.sendPhoto)
        box.width = .compact
        let shown = await waitForPicker(in: window)
        XCTAssertTrue(shown, "選ぶ画面が出る")
        XCTAssertTrue(pickerIsTopPresented(in: window), "選ぶ画面は、パネルのシートの上ではなく、画面から出る")
        XCTAssertFalse(app.ui.compactWidth, "選ぶ画面を閉じるまで、幅の変化を知らせない")

        window.rootViewController?.presentedViewController?.dismiss(animated: false)
        let narrow = await until(seconds: 3) {
            app.ui.compactWidth && window.rootViewController?.presentedViewController != nil && !pickerIsPresented(in: window)
        }
        XCTAssertTrue(narrow, "選ぶ画面を閉じた後、パネルがシートで出る")
    }

    /// 広い幅でパネルを横に出したまま、貼り付けた接続情報を照合している途中で、幅が狭くなって戻る（iPad の窓の大きさを変えた時）。
    /// パネルのシートが先に出て、「PC を追加」のシートは一度作り直されるが、照合の段は失われない（失われると、確認が見えないまま残り、一覧を払って閉じる事もできない）
    func testPastedCheckSurvivesTheWidthChange() async throws {
        let box = WidthBox()
        let window = try mountForTest(WidthHost(box: box, content: screenView()))
        defer { window.isHidden = true }
        _ = await testMarkAppears("mark.screen.menu", in: window)
        app.setDecisionsShown(true)
        let wide = await until(seconds: 3) { !app.ui.compactWidth && app.ui.showDecisions }
        XCTAssertTrue(wide, "（前提）広い幅で、パネルを横に出している")
        app.openAddMachine()
        _ = await scrollToMark("mark.settings.manualLink", in: window)
        let pressed = await testPress("settings.manualLink", in: window)
        XCTAssertTrue(pressed, "（前提）「接続情報を貼って追加」へ進める")
        _ = await testMarkAppears("mark.settings.deviceLine", in: window)
        models.settings.pasted("{\"v\":1,\"kind\":\"ikesu-link\",\"relay\":\"wss://relay.example\",\"room\":\"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE\",\"bridge\":\"AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI\",\"device\":\"AwMDAwMDAwMDAwMDAwMDAw\",\"tag\":\"\(String(repeating: "a", count: 64))\",\"name\":\"PC B\"}")
        let checking = await testMarkAppears("mark.pairing.check.confirm", in: window)
        XCTAssertNotNil(checking, "（前提）照合の画面が出ている")

        box.width = .compact
        let swapped = await until(seconds: 5) {
            !findMarks("mark.decisions.panel", in: window).isEmpty && findMarks("mark.screen.shortSheet", in: window).isEmpty
        }
        XCTAssertTrue(swapped, "（前提）パネルのシートが先に出て、「PC を追加」のシートは引っ込んだ")
        box.width = .regular
        let back = await testMarkAppears("mark.pairing.check.confirm", in: window)
        XCTAssertNotNil(back, "幅が戻った後も、照合の画面が出ている")
        XCTAssertTrue(models.settings.confirmsPaste)
        models.settings.cancelPasted()
        let page = await testMarkAppears("mark.settings.deviceLine", in: window)
        XCTAssertNotNil(page, "やめると、「接続情報で追加」に戻る")
    }

    /// メニューが閉じ切るのを待つ間に設定を開いたら、設定だけが出る。設定を閉じた後に、選ぶ画面が急に出ることもない
    func testOpeningSettingsWhileThePickWaitsDropsThePick() async throws {
        let window = try mountScreen()
        _ = await testMarkAppears("mark.screen.menu", in: window)
        models.touch.longPress(col: 1, row: 1)
        let menuUp = await testMarkAppears("mark.screen.shortSheet", in: window)
        XCTAssertNotNil(menuUp, "（前提）長押しのメニューが出ている")
        models.touch.choose(.sendPhoto)
        app.openSettings()
        let settingsUp = await until(seconds: 3) {
            window.rootViewController?.presentedViewController != nil && app.overlayHost == .settings
        }
        XCTAssertTrue(settingsUp, "設定が出る")
        let pickerOverSettings = await until(seconds: 1) { pickerIsPresented(in: window) }
        XCTAssertFalse(pickerOverSettings, "設定の間に、選ぶ画面を出さない")
        app.closeSettings()
        let gone = await until(seconds: 3) { window.rootViewController?.presentedViewController == nil }
        XCTAssertTrue(gone, "設定が閉じる")
        let late = await until(seconds: 1) { pickerIsPresented(in: window) }
        XCTAssertFalse(late, "設定を閉じた後に、前の依頼の選ぶ画面を出さない")
    }

    /// 数えるのは、出ている鎖の中の選ぶ画面の数
    private func pickerCount(in window: UIWindow) -> Int {
        var count = 0
        var current = window.rootViewController
        while let vc = current {
            if Self.isPicker(vc) { count += 1 }
            count += vc.children.filter { Self.isPicker($0) }.count
            current = vc.presentedViewController
        }
        return count
    }

    /// 短いシート（PC の一覧）が出ている間に写真を頼んでも、選ぶ画面は重ねて出さない（出さない時は、何も出ない）
    func testPickerIsNotStackedOnAShortSheet() async throws {
        let window = try mountScreen()
        _ = await testMarkAppears("mark.screen.menu", in: window)
        app.setMachineListShown(true)
        try await waitFor { app.overlayHost == .waiting }
        let sheetUp = await until { window.rootViewController?.presentedViewController != nil }
        XCTAssertTrue(sheetUp, "（土台）短いシートが窓に出ている")
        models.touch.onPickPhoto?()
        let stacked = await until(seconds: 1) { pickerIsPresented(in: window) }
        XCTAssertFalse(stacked, "短いシートが出ている間は、選ぶ画面を重ねない")

        // 一覧を閉じると、待たせていた選ぶ画面が1つだけ出る（依頼を黙って失わない）
        app.setMachineListShown(false)
        let shown = await waitForPicker(in: window)
        XCTAssertTrue(shown, "一覧が閉じた後、選ぶ画面が出る")
        XCTAssertEqual(pickerCount(in: window), 1)
        XCTAssertTrue(pickerIsTopPresented(in: window))
    }
}
