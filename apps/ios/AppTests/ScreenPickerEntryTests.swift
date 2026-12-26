import XCTest
import SwiftUI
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
            if vc is PHPickerViewController { return true }
            for child in vc.children where child is PHPickerViewController { return true }
            current = vc.presentedViewController
        }
        return false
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

    /// 選ぶ画面が出るまで、最大1秒待つ（状態を見て待つ）
    private func waitForPicker(in window: UIWindow) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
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

    /// 送り先が無い（画面が開いていない）時は、選ぶ画面を出さない
    func testPickerDoesNotOpenWithoutATarget() async throws {
        let window = try mountScreen()
        _ = await testMarkAppears("mark.screen.menu", in: window)
        link.emit(.message(jmsg("screen_closed", ["screen": .int(1)])))
        try await waitFor { link.sent.contains { $0["type"]?.stringValue == "screen_open" } && app.screen.screenId == nil }
        // 入口は同期で戻る（送り先が無いと、ここで何もせずに戻る）。出るなら、この直後の状態に出ている
        models.touch.onPickPhoto?()
        XCTAssertFalse(app.ui.pickerShown, "送り先が無ければ、選ぶ画面は出さない（モデルの状態も変わらない）")
        XCTAssertFalse(pickerIsPresented(in: window), "窓にも、選ぶ画面は出ない")
    }

    /// 数えるのは、出ている鎖の中の選ぶ画面の数
    private func pickerCount(in window: UIWindow) -> Int {
        var count = 0
        var current = window.rootViewController
        while let vc = current {
            if vc is PHPickerViewController { count += 1 }
            count += vc.children.filter { $0 is PHPickerViewController }.count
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
