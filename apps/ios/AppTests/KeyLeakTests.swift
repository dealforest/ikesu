import XCTest
import SwiftUI
import UIKit
import PhotosUI
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 上に物が出ている間に、外付けキーが PC の端末へ漏れないかの試験（層2）。
/// 窓に本物の ScreenView を、RootView と同じ OverlayPresenter（置き場所 root）を付けて載せる。PC は2台（A は画面を開いている、B は開いていない）。
/// どの試験も、次の3つを確かめてから、キーを渡した結果（A・B の 0x71）を見る。確かめられない時は失敗にする（0通を合格にしない）。
///   ① 画面が出ている（モデルの値と、窓の出ている物）  ② 窓の第一応答者（無ければ、いちばん前の UIViewController）  ③ 作り物のキー（q = 0x71）を、その相手へ渡した
@MainActor final class KeyLeakTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var terminal: FakeTerminal!
    private var pcA: FakeLink!
    private var pcB: FakeLink!
    private var models: ScreenModels!
    private var window: UIWindow!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        terminal = FakeTerminal(w.rec)
        pcA = try await addOperableWithScreen(app, w, "a", terminal: terminal)
        pcB = try await addOperable(app, w, machineOf("b"))
        models = ScreenModels(app: app)
        let m = models!
        let screen = ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        // 本番の RootView と同じ組み合わせ（ScreenBannerToastTests と同じ形）
        window = try mountForTest(screen.modifier(OverlayPresenter(app: app, viewer: m.viewer, host: .root)))
        window.makeKey()
        // 画面の入口と、外付けキーの部品が載るまで待つ（状態を見て待つ）
        let ready = await testMarkAppears("mark.screen.menu", in: window)
        XCTAssertNotNil(ready, "（前提）画面が窓に出ている")
        try await waitFor { self.hardwareController() != nil }
        // PC A が画面を開いた（screen_open に応える screen_opened）。これで送り先が決まる
        try await waitFor { self.pcA.sent.contains { $0["type"]?.stringValue == "screen_open" } }
        pcA.emit(.message(jmsg("screen_opened", ["screen": .int(1), "terminal_reply": .bool(false)])))
        try await waitFor { self.app.screen.screenId == 1 }
        // 端末を選ぶ（端末を短く押した時と同じ入口）。選んだ後だけ、外付けキーは PC へ送られる
        hardwareController()?.takeKeys()
        try await waitFor { self.models.input.terminalChosen }
        XCTAssertTrue(app.screen.acceptsUserInput, "（前提）画面が操作できる")
        XCTAssertEqual(app.screen.screenId, 1, "（前提）送り先は PC A の画面（PC B を足した後も変わらない）")
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        models = nil
        terminal = nil
        pcA = nil
        pcB = nil
        world = nil
        app = nil
    }

    // MARK: 道具

    /// 窓の中の HardwareKeyController（出ている鎖の中も探す）
    private func hardwareController() -> HardwareKeyController? {
        func find(_ vc: UIViewController?) -> HardwareKeyController? {
            guard let vc else { return nil }
            if let found = vc as? HardwareKeyController { return found }
            for child in vc.children {
                if let found = find(child) { return found }
            }
            return find(vc.presentedViewController)
        }
        return find(window.rootViewController)
    }

    /// 窓の中のすべての UIView と UIViewController（出ている鎖・子も含む）。第一応答者を探すための一覧
    private func everyResponder() -> [UIResponder] {
        var found: [UIResponder] = []
        var views: [UIView] = [window]
        while let view = views.popLast() {
            found.append(view)
            views.append(contentsOf: view.subviews)
        }
        func collect(_ vc: UIViewController) {
            found.append(vc)
            for child in vc.children { collect(child) }
            if let presented = vc.presentedViewController { collect(presented) }
        }
        if let root = window.rootViewController { collect(root) }
        return found
    }

    /// 窓の第一応答者（無ければ nil）
    private func firstResponder() -> UIResponder? {
        everyResponder().first { $0.isFirstResponder }
    }

    /// 第一応答者が無ければ、いちばん前に出ている UIViewController
    private func frontmost() -> UIResponder? {
        var current = window.rootViewController
        while let next = current?.presentedViewController { current = next }
        return current
    }

    /// 写真・ファイルの選ぶ画面が、出ている鎖の中にあるか
    private func pickerIsPresented() -> Bool {
        everyResponder().contains { $0 is PHPickerViewController || $0 is UIDocumentPickerViewController }
    }

    /// 作り物のキー（q = 0x71）の1打を、第一応答者（無ければ、いちばん前の UIViewController）へ渡す。渡した相手を返す。
    /// ScreenKeyRoutingTests.press() と同じ形（pressesBegan・pressesEnded）
    @discardableResult
    private func pressQ() -> UIResponder? {
        guard let target = firstResponder() ?? frontmost() else { return nil }
        let press: Set<UIPress> = [FakeKeyPress(key: fakeKey("q", usage: .keyboardQ))]
        target.pressesBegan(press, with: nil)
        target.pressesEnded(press, with: nil)
        return target
    }

    /// PC へ送られた 0x71 の数（screen_input の中の、バイト 0x71）
    private func qCount(_ link: FakeLink) -> Int {
        link.sent.filter { $0["type"]?.stringValue == "screen_input" }
            .reduce(0) { total, message in
                let data = Data(base64Encoded: message["data"]?.stringValue ?? "") ?? Data()
                return total + data.filter { $0 == 0x71 }.count
            }
    }

    /// ①〜③を確かめてから、0x71 が A・B のどちらにも届いていない事を見る。
    /// ① shown が成り立つまで待つ（成り立たなければ失敗）。② 第一応答者が外付けキーの部品ではない。③ q を渡した後、A・B の 0x71 が 0
    private func assertNoQWhileShown(_ label: String, shown: () -> Bool) async throws {
        try await waitFor(shown)
        // ② 見直し（次の回に行う first responder の取り直し）が済むまで、状態を見て待つ。待っても外付けキーの部品が第一応答者なら、失敗
        _ = try? await waitFor { !(self.firstResponder() is HardwareKeyController) }
        let responder = firstResponder()
        XCTAssertFalse(responder is HardwareKeyController, "\(label): 出ている間、第一応答者は外付けキーの部品ではない（今の第一応答者: \(String(describing: responder.map { type(of: $0) }))）")
        let target = pressQ()
        XCTAssertNotNil(target, "\(label): 作り物のキーを渡す相手がいる")
        await settle()
        XCTAssertEqual(qCount(pcA), 0, "\(label): PC A に 0x71 が届いた（渡した相手: \(String(describing: target.map { type(of: $0) }))）")
        XCTAssertEqual(qCount(pcB), 0, "\(label): PC B に 0x71 が届いた（渡した相手: \(String(describing: target.map { type(of: $0) }))）")
    }

    // MARK: L1 何も出ていない（道の確かめ。最初に通す）

    /// L1: 何も出ていない・端末を選んでいる → 1打で、A に 0x71 が1つ届き、B には無い（キーが届く道）
    func testL1NothingShownSendsOneQToPcAOnly() async throws {
        // ①
        XCTAssertEqual(app.overlayHost, .root, "（①）何も出ていない")
        XCTAssertNil(window.rootViewController?.presentedViewController, "（①）どの物も出ていない")
        // ②: 第一応答者は外付けキーの部品（操作できて、端末を選んでいる間は、部品が取る）
        try await waitFor { self.firstResponder() is HardwareKeyController }
        // ③
        let target = pressQ()
        XCTAssertTrue(target is HardwareKeyController, "（③）キーは外付けキーの部品へ渡る")
        await settle()
        XCTAssertEqual(qCount(pcA), 1, "A に 0x71 が1つ届く")
        XCTAssertEqual(qCount(pcB), 0, "B には届かない")
    }

    // MARK: 上に出ている間は、0x71 が届かない

    /// L2: 設定が出ている → 0 通
    func testL2SettingsGetsNoQ() async throws {
        app.openSettings()
        try await assertNoQWhileShown("L2 設定") {
            self.app.overlayHost == .settings && self.window.rootViewController?.presentedViewController != nil
        }
    }

    /// L4（長押しのメニュー）: 短いシートの中身が出ている → 0 通
    func testL4LongPressMenuGetsNoQ() async throws {
        models.touch.longPress(col: 1, row: 1)
        try await assertNoQWhileShown("L4 長押しのメニュー") {
            self.app.overlayHost == .waiting && self.hasMark("mark.screen.shortSheet")
        }
    }

    /// L4（PC 名の一覧）: 短いシートの中身が出ている → 0 通
    func testL4MachineListGetsNoQ() async throws {
        app.setMachineListShown(true)
        try await assertNoQWhileShown("L4 PC 名の一覧") {
            self.app.overlayHost == .waiting && self.hasMark("mark.screen.shortSheet")
        }
    }

    /// L5: 📎 の選択が出ている → 0 通（📎 の入口は ScreenModels.onAttachment。キーの .pickFile が同じ入口を呼ぶ）
    func testL5AttachSheetGetsNoQ() async throws {
        models.onAttachment?()
        try await assertNoQWhileShown("L5 📎 の選択") {
            self.app.overlayHost == .waiting && self.window.rootViewController?.presentedViewController != nil
        }
    }

    /// L7: 写真を選ぶ画面が出ている → 0 通
    func testL7PickerGetsNoQ() async throws {
        models.touch.onPickPhoto?()
        try await assertNoQWhileShown("L7 写真の選ぶ画面") {
            self.app.overlayHost == .waiting && self.pickerIsPresented()
        }
    }

    /// L6: 長押しのメニューから「写真を送る」を選び、メニューが閉じてから選ぶ画面が出るまで（選ぶ依頼を預かっている間）。
    /// 待つ間に、キーを渡し続ける（1回ごとに、待つ間かを見る）。直す前は、この間に 0x71 が A に届いた（P0a で直した）。
    /// 確かめる4つ: ①待つ間の 0x71 が A・B に無い ②選ぶ画面がちょうど1回出る ③選ぶ画面を閉じた後、待ちが解けてキーが A に届く
    /// ④送り先（SendTarget）が依頼した時のまま（未確認: 写真を実際に選んで送る経路は、ScreenPickerEntryTests と層3で見る）
    func testL6PickWaitGetsNoQWhileMenuCloses() async throws {
        models.touch.longPress(col: 1, row: 1)
        let menuUp = await testMarkAppears("mark.screen.shortSheet", in: window)
        XCTAssertNotNil(menuUp, "（前提）長押しのメニューの中身が出ている")
        models.touch.choose(.sendPhoto)
        // 待つ間 = モデルでは何も出ていない（root・選ぶ画面は出ていない）。その間に渡した数を数える
        var pressesWhileWaiting = 0
        var pickerAppearances = 0
        var pickerWasShown = false
        try await waitFor {
            let shownNow = self.pickerIsPresented()
            if shownNow && !pickerWasShown { pickerAppearances += 1 }
            pickerWasShown = shownNow
            if !shownNow && self.app.overlayHost == .root && !self.app.ui.pickerShown {
                pressesWhileWaiting += 1
                self.pressQ()
            }
            return shownNow
        }
        await settle()
        XCTAssertGreaterThan(pressesWhileWaiting, 0, "（前提）待つ間に、キーを渡せた")
        XCTAssertEqual(qCount(pcA) + qCount(pcB), 0, "① 待つ間の 0x71 が A・B に届いていない（渡した回数 \(pressesWhileWaiting)）")
        XCTAssertEqual(pickerAppearances, 1, "② 選ぶ画面がちょうど1回出る")

        // ③: 選ぶ画面をやめて閉じる。待ちが解けて、次の1打が A に1つ届く
        let before = qCount(pcA)
        window.rootViewController?.presentedViewController?.dismiss(animated: false)
        try await waitFor { !self.pickerIsPresented() && self.firstResponder() is HardwareKeyController }
        pressQ()
        await settle()
        XCTAssertEqual(qCount(pcA), before + 1, "③ 閉じた後の1打が、A に1つ届く")
        XCTAssertEqual(qCount(pcB), 0, "③ B には届かない")
    }

    // MARK: 補助

    private func hasMark(_ id: String) -> Bool {
        var stack: [UIView] = window.subviews
        while let view = stack.popLast() {
            if view.accessibilityIdentifier == id { return true }
            stack.append(contentsOf: view.subviews)
        }
        return false
    }
}
