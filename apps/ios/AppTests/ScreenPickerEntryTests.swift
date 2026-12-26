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

    private func mountScreen() throws -> UIWindow {
        let m = models!
        return try mountForTest(ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                           files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                           touch: m.touch, settings: m.settings, pairing: m.pairing, models: m))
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
        let appeared = await markWithin3Seconds("mark.screen.shortSheet", in: window)
        XCTAssertNil(appeared, "選ぶ画面が出ている間は、PC 名の一覧を出さない（3秒、出ないことを見る）")
        XCTAssertTrue(pickerIsTopPresented(in: window), "選ぶ画面は、そのまま出ている")
    }

    /// 目印が出るまで、最大3秒、状態を見て待つ（出なければ nil）
    private func markWithin3Seconds(_ id: String, in window: UIWindow) async -> UIView? {
        for _ in 0..<3 {
            if let view = await testMarkAppears(id, in: window) { return view }
        }
        return nil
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
    }
}
