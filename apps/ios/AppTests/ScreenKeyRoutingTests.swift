import XCTest
import SwiftUI
import PhotosUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 本物の PC の画面（ScreenView）の中の外付けキーボードの出し分けの試験。
/// 短いシート・設定・写真の選ぶ画面が出ている間は、キーを PC へ送らず、閉じると送る。
/// 窓の中の HardwareKeyController を探し、偽のキーを pressesBegan に直接渡す。「待つ」は、状態を見る待ち（waitFor）。
/// 追加のキーの押し続けも、シートが出たら ScreenView が止める（指の動きそのものは AppTests からは作れないので、モデルの押しの口から始める）。
@MainActor final class ScreenKeyRoutingTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var link: FakeLink!
    private var models: ScreenModels!
    private var window: UIWindow!
    private var controller: HardwareKeyController!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        link = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec))
        models = ScreenModels(app: app)
        let m = models!
        window = try mountForTest(ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                             files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                             touch: m.touch, settings: m.settings, pairing: m.pairing, models: m))
        // 画面の入口（onAppear）と、外付けキーボードの部品が載るまで待つ（状態を見て待つ）
        _ = await testMarkAppears("mark.screen.menu", in: window)
        try await waitFor { self.findController(self.window.rootViewController) != nil }
        controller = findController(window.rootViewController)
        XCTAssertNotNil(controller)
        // PC が画面を開いた（screen_open に応える screen_opened）。これで画面の番号が決まり、キーを送れる
        try await waitFor { link.sent.contains { $0["type"]?.stringValue == "screen_open" } }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(1), "terminal_reply": .bool(false)])))
        try await waitFor { app.screen.screenId == 1 }
        // 端末を選ぶ（端末を短く押した時と同じ入口）。選んだ後だけ、外付けキーは PC へ送られる
        controller.takeKeys()
        try await waitFor { self.models.input.terminalChosen }
        XCTAssertTrue(app.screen.acceptsUserInput, "画面が操作できる（土台の確認）")
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        controller = nil
        models = nil
        link = nil
        world = nil
        app = nil
    }

    /// 載っている HardwareKeyController を、子の画面と、出ている画面の鎖から探す
    private func findController(_ vc: UIViewController?) -> HardwareKeyController? {
        guard let vc else { return nil }
        if let found = vc as? HardwareKeyController { return found }
        for child in vc.children {
            if let found = findController(child) { return found }
        }
        return findController(vc.presentedViewController)
    }

    /// 偽の接続へ送られた screen_input の数
    private func sentInputs() -> Int {
        link.sent.filter { $0["type"]?.stringValue == "screen_input" }.count
    }

    private func findTextField(_ view: UIView) -> UITextField? {
        if let field = view as? UITextField { return field }
        return view.subviews.lazy.compactMap { self.findTextField($0) }.first
    }

    /// 追加のキーを押し続けたまま PC 名の一覧が出たら、押し続けを止める（隠れたキーには、指を離した知らせが来ないことがある）。
    /// 入力欄にカーソルがある間も同じ（外付けキーの部品は、その間はキーを送っていないので、止める知らせを出さない）
    func testSheetStopsTheHeldExtraKey() async throws {
        let key = try XCTUnwrap(ExtraKeys.rows.joined().first { KeyRepeat.repeats($0) })
        let field = try XCTUnwrap(findTextField(window))
        window.makeKey()
        for focused in [false, true] {
            if focused {
                XCTAssertTrue(field.becomeFirstResponder(), "前提: 入力欄にカーソルが入る")
                try await waitFor { !self.models.input.terminalChosen }
            }
            let before = sentInputs()
            models.keys.touchDown(key, y: 0)
            XCTAssertEqual(sentInputs(), before + 1, "前提: 押した時に1打")
            // 押し続けが動いていることを見る（1回くり返すまで進める）
            try await waitFor { self.world.clock.advance(by: .milliseconds(50)); return self.sentInputs() >= before + 2 }
            app.setMachineListShown(true)
            try await waitFor { self.window.rootViewController?.presentedViewController != nil }
            for _ in 0..<200 { await Task.yield() }
            let stopped = sentInputs()
            for _ in 0..<10 {
                world.clock.advance(by: .milliseconds(100))
                for _ in 0..<200 { await Task.yield() }
            }
            XCTAssertEqual(sentInputs(), stopped, "一覧が出た後も、押し続けが送られた（入力欄 \(focused)）")
            app.setMachineListShown(false)
            try await waitFor { self.window.rootViewController?.presentedViewController == nil }
        }
    }

    /// 1打（押して、離す）。送るかどうかは、部品が pressesBegan で決める
    private func press() {
        let set: Set<UIPress> = [FakeKeyPress(key: fakeKey("a", usage: .keyboardA))]
        controller.pressesBegan(set, with: nil)
        controller.pressesEnded(set, with: nil)
    }

    /// 写真の選ぶ画面が、出ている鎖の中にあるか
    private func pickerIsPresented() -> Bool {
        var current = window.rootViewController
        while let vc = current {
            if vc is PHPickerViewController { return true }
            for child in vc.children where child is PHPickerViewController { return true }
            current = vc.presentedViewController
        }
        return false
    }

    /// 何も出ていない時は、外付けキーを PC へ送る（以降の試験の基準）
    func testHardwareKeySendsWhenNothingIsShown() async throws {
        let before = sentInputs()
        press()
        XCTAssertEqual(sentInputs(), before + 1, "何も出ていない画面では、1通送る")
    }

    /// PC 名の一覧（短いシート）が出ている間は送らず、閉じると送る
    func testShortSheetStopsHardwareKeysUntilClosed() async throws {
        app.setMachineListShown(true)
        try await waitFor { app.overlayHost == .waiting }
        await settle()
        let shown = sentInputs()
        press()
        XCTAssertEqual(sentInputs(), shown, "短いシートが出ている間は、PC へ送らない")

        app.setMachineListShown(false)
        try await waitFor { app.overlayHost == .root }
        controller.takeKeys()
        try await waitFor { self.models.input.terminalChosen }
        await settle()
        let closed = sentInputs()
        press()
        XCTAssertEqual(sentInputs(), closed + 1, "閉じたら、また送る")
    }

    /// 設定が出ている間は送らず、閉じると送る
    func testSettingsStopHardwareKeysUntilClosed() async throws {
        app.openSettings()
        try await waitFor { app.overlayHost == .settings }
        await settle()
        let shown = sentInputs()
        press()
        XCTAssertEqual(sentInputs(), shown, "設定が出ている間は、PC へ送らない")

        app.closeSettings()
        try await waitFor { app.overlayHost == .root }
        controller.takeKeys()
        try await waitFor { self.models.input.terminalChosen }
        await settle()
        let closed = sentInputs()
        press()
        XCTAssertEqual(sentInputs(), closed + 1, "設定を閉じたら、また送る")
    }

    /// 写真の選ぶ画面が出ている間は送らない（写真を送る入口と同じ道で出す）
    func testPickerStopsHardwareKeysWhilePresented() async throws {
        models.touch.onPickPhoto?()
        try await waitFor { app.overlayHost == .waiting }
        try await waitFor { self.pickerIsPresented() }
        await settle()
        let shown = sentInputs()
        press()
        XCTAssertEqual(sentInputs(), shown, "選ぶ画面が出ている間は、PC へ送らない")
    }

    /// 画面に何も出ていなくても、送り先が無い（画面が閉じている）時は送らない（操作できない）
    func testNothingIsSentWhenNoScreenIsOpen() async throws {
        link.emit(.message(jmsg("screen_closed", ["screen": .int(1)])))
        try await waitFor { link.sent.contains { $0["type"]?.stringValue == "screen_open" } && app.screen.screenId == nil }
        await settle()
        let before = sentInputs()
        press()
        XCTAssertEqual(sentInputs(), before, "画面が開いていない間は、外付けキーを送らない")
    }
}
