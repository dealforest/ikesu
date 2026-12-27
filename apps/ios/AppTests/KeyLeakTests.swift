import XCTest
import SwiftUI
import UIKit
import PhotosUI
import CryptoKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink

/// 上に物が出ている間に、外付けキーが PC の端末へ漏れないかの試験（層2）。
/// 窓に本物の ScreenView を、RootView と同じ OverlayPresenter（置き場所 root）を付けて載せる。PC は2台（A は画面を開いている、B は開いていない）。
/// どの試験も、次の3つを確かめてから、キーを渡した結果（A・B の 0x71）を見る。確かめられない時は失敗にする（0通を合格にしない）。
///   ① 画面が出ている（窓に出ている物を見る。モデルの値では見ない）  ② 窓の第一応答者（無ければ、いちばん前の UIViewController）  ③ 作り物のキー（q = 0x71）を、その相手へ渡した
@MainActor final class KeyLeakTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var terminal: FakeTerminal!
    private var pcA: FakeLink!
    private var pcB: FakeLink!
    private var models: ScreenModels!
    private var window: UIWindow!
    /// 窓の幅（regular = 広い・compact = 狭い）。ScreenPickerEntryTests の WidthHost と同じ仕掛け
    private let widthBox = WidthBox()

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
        window = try mountForTest(WidthHost(box: widthBox, content: screen.modifier(OverlayPresenter(app: app, viewer: m.viewer, host: .root))))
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
        // 出た直後に1打（まだ外付けキーの部品が第一応答者の短い間の漏れを見る）
        let early = pressQ()
        // ② 見直しが済むまで状態を見て待つ。待ちが成り立ったかを結果に取り、②の判定に使う（待ちの失敗を消さない）
        let settled = (try? await waitFor { !(self.firstResponder() is HardwareKeyController) }) != nil
        XCTAssertTrue(settled, "\(label): ② 出ている間、第一応答者が外付けキーの部品から外れる（今の第一応答者: \(String(describing: firstResponder().map { type(of: $0) }))）")
        // 落ち着いた後に、もう1打
        let late = pressQ()
        await settle()
        XCTAssertNotNil(early, "\(label): 出た直後の1打の相手がいる")
        XCTAssertNotNil(late, "\(label): 落ち着いた後の1打の相手がいる")
        XCTAssertEqual(qCount(pcA), 0, "\(label): PC A に 0x71 が届いた（出た直後の相手: \(String(describing: early.map { type(of: $0) }))、後の相手: \(String(describing: late.map { type(of: $0) }))）")
        XCTAssertEqual(qCount(pcB), 0, "\(label): PC B に 0x71 が届いた")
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
            self.window.rootViewController?.presentedViewController != nil
        }
    }

    /// L4（長押しのメニュー）: 短いシートの中身が出ている → 0 通
    func testL4LongPressMenuGetsNoQ() async throws {
        models.touch.longPress(col: 1, row: 1)
        try await assertNoQWhileShown("L4 長押しのメニュー") {
            self.hasMark("mark.screen.shortSheet")
        }
    }

    /// L4（PC 名の一覧）: 短いシートの中身が出ている → 0 通
    func testL4MachineListGetsNoQ() async throws {
        app.setMachineListShown(true)
        try await assertNoQWhileShown("L4 PC 名の一覧") {
            self.hasMark("mark.screen.shortSheet")
        }
    }

    /// L5: 📎 の選択が出ている → 0 通（📎 の入口は ScreenModels.onAttachment。キーの .pickFile が同じ入口を呼ぶ）
    func testL5AttachSheetGetsNoQ() async throws {
        models.onAttachment?()
        try await assertNoQWhileShown("L5 📎 の選択") {
            self.window.rootViewController?.presentedViewController != nil
        }
    }

    /// L7: 写真を選ぶ画面が出ている → 0 通
    func testL7PickerGetsNoQ() async throws {
        models.touch.onPickPhoto?()
        try await assertNoQWhileShown("L7 写真の選ぶ画面") {
            self.pickerIsPresented()
        }
    }

    /// L6: 長押しのメニューから「写真を送る」を選び、メニューが閉じてから選ぶ画面が出るまで（選ぶ依頼を預かっている間）。
    /// 待つ間に、キーを渡し続ける（1回ごとに、待つ間かを見る）。直す前は、この間に 0x71 が A に届いた（P0a で直した）。
    /// 確かめる4つ: ①待つ間の 0x71 が A・B に無い ②選ぶ画面がちょうど1回出る ③選ぶ画面を閉じた後、待ちが解けてキーが A に届く
    /// ④送り先（SendTarget）が依頼した時のまま: この試験では見ない。同じ事は、TerminalInteractionModelTests.testPhotoItemNeedsTheSameTarget（送り先が同じ時だけ写真の項目）、FileSendModelTests（選んだ物を依頼した送り先へ送る）、ScreenPickerEntryTests.testPickerDoesNotOpenWithoutATarget（送り先が無ければ選ぶ画面を出さない）が見る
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

    /// L3: 狭い幅のパネルが出ている（シート）→ 0 通
    func testL3NarrowPanelGetsNoQ() async throws {
        widthBox.width = .compact
        app.setDecisionsShown(true)
        try await assertNoQWhileShown("L3 狭い幅のパネル") {
            self.window.rootViewController?.presentedViewController != nil
        }
    }

    /// L4（ikesu のメニュー）: PC が出した一覧（メニュー）→ 0 通。
    /// ScreenSession.input は、進めている最中（メニュー）は .held を返す（PC へ送らない）。画面の止める値（上に出ている）と、この二重の守り（進めている最中は .held）の両方で止まる。
    func testL4NativeMenuGetsNoQ() async throws {
        emitSignal(menuJSON(["a", "b"]))
        try await assertNoQWhileShown("L4 ikesu のメニュー") {
            self.window.rootViewController?.presentedViewController != nil
        }
    }

    /// L4（ikesu のダイアログ）: PC が出したダイアログ → 0 通。ScreenSession.input が .held を返す二重の守り（上と同じ）
    func testL4NativeDialogGetsNoQ() async throws {
        emitSignal(dialogJSON())
        try await assertNoQWhileShown("L4 ikesu のダイアログ") {
            self.window.rootViewController?.presentedViewController != nil
        }
    }

    /// L4（ペインの文字）: 長押しのメニューから「ペインの文字」を選んだ → 0 通
    func testL4PaneTextGetsNoQ() async throws {
        models.touch.longPress(col: 1, row: 1)
        _ = await testMarkAppears("mark.screen.shortSheet", in: window)
        models.touch.choose(.paneText)
        try await assertNoQWhileShown("L4 ペインの文字") {
            self.window.rootViewController?.presentedViewController != nil
        }
    }

    // MARK: L9・L10（替える・閉じる途中）

    /// 途中の記録: 渡した回数・届いた通数（上に物が出ていた間と、出ていなくなった後）・部品が第一応答者だった回数・
    /// 最初に届いた後に届かなかった回数
    private struct Transit {
        var presses = 0
        var controllerFirst = 0
        var arrivedWhileVisible = 0
        var arrivedAfter = 0
        var droppedAfterFirst = 0
    }

    /// 替える・閉じる途中を、done が成り立つまで毎回渡す（10ms ごと。上限は3秒の、状態を見る待ち）。
    /// 1回ごとに、その時に上の物が窓に出ていたか・届いた通数・第一応答者の型を記録する
    private func pressThrough(until done: () -> Bool) async throws -> Transit {
        var t = Transit()
        let deadline = ContinuousClock.now + .seconds(3)
        while !done() {
            if ContinuousClock.now >= deadline { throw FakeFailure() }
            let visible = window.rootViewController?.presentedViewController != nil
            let before = qCount(pcA)
            if firstResponder() is HardwareKeyController { t.controllerFirst += 1 }
            pressQ()
            let arrived = qCount(pcA) - before
            t.presses += 1
            if arrived > 0 {
                if visible { t.arrivedWhileVisible += arrived } else { t.arrivedAfter += arrived }
            } else if t.arrivedWhileVisible + t.arrivedAfter > 0 {
                t.droppedAfterFirst += 1
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return t
    }

    /// 閉じ始めた後の打鍵の決まり（DESIGN.md の外付けキーボードの節）: 閉じる操作の後、画面が動き終わる前から、打った字は A へ届く。
    /// 1打以上届き、最初に届いた後は1打も落ちず、B へは届かず、閉じた後の1打も A に1つ届く
    private func assertKeysReachPcWhileClosing(_ label: String, close: () -> Void) async throws {
        try await waitFor { self.window.rootViewController?.presentedViewController != nil }
        let settled = (try? await waitFor { !(self.firstResponder() is HardwareKeyController) }) != nil
        XCTAssertTrue(settled, "\(label): ② 出ている間、第一応答者は外付けキーの部品ではない")
        close()
        let t = try await pressThrough { self.window.rootViewController?.presentedViewController == nil }
        await settle()
        XCTAssertGreaterThan(t.presses, 0, "\(label): 閉じ途中に1打も渡せなかった")
        XCTAssertGreaterThanOrEqual(t.arrivedWhileVisible + t.arrivedAfter, 1, "\(label): 閉じ始めた後の打鍵が A に1つも届かない")
        XCTAssertEqual(t.droppedAfterFirst, 0, "\(label): 最初に届いた後に、届かなかった打鍵がある")
        XCTAssertEqual(qCount(pcB), 0, "\(label): 閉じ始めた後の打鍵が B に届いた")
        // 閉じ切った後、待ちが解けて1打が A に1つ届く
        try await waitFor { self.firstResponder() is HardwareKeyController }
        let before = qCount(pcA)
        pressQ()
        await settle()
        XCTAssertEqual(qCount(pcA), before + 1, "\(label): 閉じた後の1打が A に1つ届く")
    }

    /// 閉じ始めた後の打鍵: 設定（入口は app.closeSettings）
    func testL10SettingsClosingSendsKeysToPc() async throws {
        app.openSettings()
        try await assertKeysReachPcWhileClosing("L10 設定") { self.app.closeSettings() }
    }

    /// 閉じ始めた後の打鍵: 狭い幅のパネル（入口は app.setDecisionsShown(false)）
    func testL10NarrowPanelClosingSendsKeysToPc() async throws {
        widthBox.width = .compact
        app.setDecisionsShown(true)
        try await assertKeysReachPcWhileClosing("L10 狭い幅のパネル") { self.app.setDecisionsShown(false) }
    }

    /// 閉じ始めた後の打鍵: 短いシート（PC 名の一覧。入口は app.setMachineListShown(false)）
    func testL10PcListClosingSendsKeysToPc() async throws {
        app.setMachineListShown(true)
        try await assertKeysReachPcWhileClosing("L10 PC 名の一覧") { self.app.setMachineListShown(false) }
    }

    /// L9（交代）(a): 長押しのメニューの中身が出ている → PC の一覧（ikesu のメニュー）に替わる。替える途中は、ずっと止まっている
    func testL9LongPressToNativeMenuKeepsStopping() async throws {
        models.touch.longPress(col: 1, row: 1)
        let menuUp = await testMarkAppears("mark.screen.shortSheet", in: window)
        XCTAssertNotNil(menuUp, "（前提）長押しのメニューが出ている")
        emitSignal(menuJSON(["a", "b"]))
        let t = try await pressThrough { self.nativeMarkID() != nil }
        await settle()
        XCTAssertGreaterThan(t.presses, 0, "L9 (a): 替える途中に1打も渡せなかった")
        XCTAssertEqual(t.arrivedWhileVisible + t.arrivedAfter, 0, "L9 (a): 替える途中に 0x71 が PC A へ届いた")
        XCTAssertEqual(qCount(pcB), 0, "L9 (a): PC B に届いていない")
    }

    /// L9（交代）(b): ikesu のメニュー → ダイアログに替わる（目印の名前が変わるまで渡す）
    func testL9NativeMenuToDialogKeepsStopping() async throws {
        emitSignal(menuJSON(["a", "b"]))
        _ = try await pressThrough { self.nativeMarkID() != nil }
        let menuMark = nativeMarkID()
        emitSignal(dialogJSON())
        let t = try await pressThrough { self.nativeMarkID() != nil && self.nativeMarkID() != menuMark }
        await settle()
        XCTAssertGreaterThan(t.presses, 0, "L9 (b): 替える途中に1打も渡せなかった")
        XCTAssertEqual(t.arrivedWhileVisible + t.arrivedAfter, 0, "L9 (b): 替える途中に 0x71 が PC A へ届いた")
    }

    /// L9（交代）(c): 狭い幅のパネル → 設定に替わる（設定の中身の目印（settings.deviceLine）が窓に出るまで渡す）
    func testL9NarrowPanelToSettingsKeepsStopping() async throws {
        widthBox.width = .compact
        app.setDecisionsShown(true)
        try await waitFor { self.window.rootViewController?.presentedViewController != nil }
        app.openSettings()
        let t = try await pressThrough { self.hasMark("mark.settings.deviceLine") }
        await settle()
        XCTAssertGreaterThan(t.presses, 0, "L9 (c): 替える途中に1打も渡せなかった")
        XCTAssertEqual(t.arrivedWhileVisible + t.arrivedAfter, 0, "L9 (c): 替える途中に 0x71 が PC A へ届いた")
    }

    // MARK: L8（ビューア）

    /// L8: ビューア（ルートの上）が出ている → 0 通。PC A から画像を取り、中身を壊れた物にして開く（読めないので、ビューアは文だけを出す）。
    /// 出ている事は、ビューアの文の目印（mark.viewer.message）が窓の上に見える事で確かめる。取得の流し方は ViewerRig の fetch と同じ
    func testL8ViewerOnRootGetsNoQ() async throws {
        let broken = Data("this is not a png".utf8)
        guard app.media.open(source: "a", locator: .path("/i"), kind: .image, name: "bad.png", decisionId: nil) else {
            throw FakeFailure()
        }
        guard let sent = pcA.sent.last(where: { $0["type"]?.stringValue == "media_fetch" }),
              let rid = sent["request_id"]?.stringValue else { throw FakeFailure() }
        pcA.emit(.message(jmsg("media_meta", ["request_id": .string(rid), "kind": .string("image"), "size": .int(Int64(broken.count)),
                                              "mime": .string("image/png"), "name": .string("bad.png")])))
        pcA.emit(.message(jmsg("media_chunk", ["request_id": .string(rid), "index": .int(0), "data": .string(broken.base64EncodedString())])))
        let sha = SHA256.hash(data: broken).map { String(format: "%02x", $0) }.joined()
        pcA.emit(.message(jmsg("media_end", ["request_id": .string(rid), "sha256": .string(sha)])))
        try await waitFor { self.models.viewer.hasContent }
        try await waitFor { self.hasMark("mark.viewer.message") }
        try await assertNoQWhileShown("L8 ビューア（ルート）") {
            self.window.rootViewController?.presentedViewController != nil && self.hasMark("mark.viewer.message")
        }
    }

    // MARK: L12・L14（幅）

    /// L12: 広い幅でパネルが横に並ぶ（シートは無い。右の列が出ている）→ 端末を選んでいれば、1打が A に1つ届く
    func testL12WidePanelBesideSendsOneQ() async throws {
        widthBox.width = .regular
        app.setDecisionsShown(true)
        try await waitFor { self.app.ui.showDecisions && !self.app.ui.compactWidth && self.window.rootViewController?.presentedViewController == nil }
        try await waitFor { self.hardwareController()?.isFirstResponder == true }
        let before = qCount(pcA)
        pressQ()
        await settle()
        XCTAssertEqual(qCount(pcA), before + 1, "横に並ぶパネルの間も、端末を選んでいれば A に1つ届く")
        XCTAssertEqual(qCount(pcB), 0, "B には届かない")
    }

    /// L14: 狭い幅のパネル（シート）→ 広い幅へ戻す。狭い間は届かず、戻った後に端末を選ぶと届く
    func testL14NarrowToWideSendsAfterChoosing() async throws {
        widthBox.width = .compact
        app.setDecisionsShown(true)
        try await waitFor { self.window.rootViewController?.presentedViewController != nil }
        let narrowBefore = qCount(pcA)
        pressQ()
        await settle()
        XCTAssertEqual(qCount(pcA), narrowBefore, "狭い幅のパネルの間は届かない")

        widthBox.width = .regular
        try await waitFor { !self.app.ui.compactWidth && self.window.rootViewController?.presentedViewController == nil }
        // 端末を押した時と同じ入口で、端末を選び直す
        hardwareController()?.takeKeys()
        try await waitFor { self.hardwareController()?.isFirstResponder == true }
        let before = qCount(pcA)
        pressQ()
        await settle()
        XCTAssertEqual(qCount(pcA), before + 1, "広い幅へ戻った後、端末を選ぶと A に1つ届く")
    }

    // MARK: L15（入力欄の3つの道）

    private func findTextField(_ view: UIView) -> UITextField? {
        if let field = view as? UITextField { return field }
        for sub in view.subviews {
            if let found = findTextField(sub) { return found }
        }
        return nil
    }

    /// L15: 入力欄にカーソルがある間に、設定・短いシートを出す。欄が第一応答者のままかを記録し、
    /// 外付けキーの部品へ Return・Ctrl+Tab・CTRL+a を渡す。PC A の 0x0D・0x09・0x01 はどれも0であること（作り物の打鍵。実機の道は E2E で見る）
    /// 注: 欄の中の Return・Ctrl+Tab・CTRL の処理（InputLineView）は、作り物のキーでは通せない（欄へ直接渡すと落ちる）。ここで見るのは、部品が PC へ送らない事まで。欄の3つの道は層3。
    func testL15HardwareKeyPartSendsNothingWhileFieldEdits() async throws {
        let field = try XCTUnwrap(findTextField(window))
        window.makeKey()
        XCTAssertTrue(field.becomeFirstResponder(), "（前提）入力欄にカーソルが入る")
        try await waitFor { !self.models.input.terminalChosen }
        func deliverThreeWays(_ label: String) async {
            // 外付けキーの部品へ渡す（欄が第一応答者の間は、UIKit は部品へ渡さない。ここでは、部品の中の止める決まりを見る）。欄へ直接渡すと、試験の中で UIKit が無限に転送して落ちる（確かめた）
            let target: UIResponder? = self.hardwareController()
            let before = self.countBytes(self.pcA, [0x0D, 0x09, 0x01, 0x71])
            let keys: [FakeKey] = [
                fakeKey("\r", usage: .keyboardReturnOrEnter),
                fakeKey("\t", usage: .keyboardTab, modifiers: .control),
                fakeKey("a", usage: .keyboardA, modifiers: .control),
            ]
            for key in keys {
                let press: Set<UIPress> = [FakeKeyPress(key: key)]
                target?.pressesBegan(press, with: nil)
                target?.pressesEnded(press, with: nil)
            }
            await settle()
            print("KeyLeakTests L15 \(label): 欄が第一応答者=\(field.isFirstResponder) 渡した相手=\(String(describing: target.map { type(of: $0) })) PC A への届き=\(self.countBytes(self.pcA, [0x0D, 0x09, 0x01, 0x71]) - before)")
            XCTAssertEqual(self.countBytes(self.pcA, [0x0D, 0x09, 0x01, 0x71]), before, "\(label): 欄にカーソルがある間、Return・Ctrl+Tab・CTRL+a を PC へ送らない")
        }
        // 欄にカーソルがあるまま、何も出ていない
        await deliverThreeWays("何も出ていない")
        // 欄にカーソルがあるまま、設定を出す
        app.openSettings()
        try await waitFor { self.window.rootViewController?.presentedViewController != nil }
        await deliverThreeWays("設定")
        app.closeSettings()
        try await waitFor { self.window.rootViewController?.presentedViewController == nil }
        // 欄にカーソルがあるまま、PC 名の一覧（短いシート）を出す
        app.setMachineListShown(true)
        try await waitFor { self.window.rootViewController?.presentedViewController != nil }
        await deliverThreeWays("PC 名の一覧")
    }

    /// 通数の数: PC の画面へ送った物のうち、指定したバイトの数
    private func countBytes(_ link: FakeLink, _ values: Set<UInt8>) -> Int {
        link.sent.filter { $0["type"]?.stringValue == "screen_input" }
            .reduce(0) { total, message in
                let data = Data(base64Encoded: message["data"]?.stringValue ?? "") ?? Data()
                return total + data.filter { values.contains($0) }.count
            }
    }

    // MARK: 補助 2（画面の信号を作る）

    /// PC が画面に出す合図（ESC ] 7767;ikesu-ui; と base64 の JSON と BEL）を、画面の番号 1 のバイトとして届ける
    private func emitSignal(_ json: String) {
        let bytes = Data([0x1B]) + Data("]7767;ikesu-ui;".utf8) + Data(Data(json.utf8).base64EncodedString().utf8) + Data([0x07])
        pcA.emit(.message(jmsg("screen_data", ["screen": .int(1), "data": .string(bytes.base64EncodedString())])))
    }

    private func jsonText(_ o: [String: Any]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
    }

    /// 一覧の合図（ikesu のメニュー）
    private func menuJSON(_ labels: [String]) -> String {
        jsonText(["kind": "menu", "title": "pick", "sel": 0, "filterable": false,
                  "items": labels.map { ["label": $0, "detail": "", "separator": false, "disabled": false, "status": ""] as [String: Any] }])
    }

    /// ダイアログの合図（閉じる・決めるボタンだけ）
    private func dialogJSON() -> String {
        jsonText(["kind": "dialog", "title": "t", "detail": "d", "lines": [], "confirm": "ok", "cancel": "no",
                  "no_buttons": false, "continue_only": false])
    }

    // MARK: 補助

    /// 窓と、上に出ている物（シート・ビューア）の中の目印の識別子を全部集める
    private func markIDs() -> [String] {
        var ids: [String] = []
        var stack: [UIView] = window.subviews
        if let presented = window.rootViewController?.presentedViewController?.view { stack.append(presented) }
        while let view = stack.popLast() {
            if let id = view.accessibilityIdentifier, id.hasPrefix("mark.") { ids.append(id) }
            stack.append(contentsOf: view.subviews)
        }
        return ids
    }

    private func hasMark(_ id: String) -> Bool { markIDs().contains(id) }

    /// ikesu のメニュー・ダイアログの目印（名前は mark.native.<種類>。種類が変わると、目印の名前も変わる）
    private func nativeMarkID() -> String? { markIDs().first { $0.hasPrefix("mark.native.") } }
}
