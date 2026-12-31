import XCTest
import SwiftUI
import UIKit
import PhotosUI
import CryptoKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink
import IkesuProtocol

/// 上に物が出ている間に、外付けキーが PC の端末へ漏れないかの試験（窓の中の部品）。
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
        // 隠した窓に出しっぱなしで残った画面（前の試験の選ぶ画面・ビューア）は、次の試験の「窓に出ているか」に入らないように外す
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for hidden in scene.windows where hidden.isHidden { hidden.rootViewController?.dismiss(animated: false) }
        }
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
        // 入力欄にカーソルがある時は、本物のキーボードと同じく文字として入れる（作り物の UIPress を渡すと、UIKit のキーボードの中で呼び合いが終わらず、アプリごと落ちる）
        if let field = target as? UITextField { field.insertText("q"); return field }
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

    /// 押せる知らせの行が出ている間も、端末を選んだまま打った q は、今と同じく PC A へ1つ届く（行はフォーカスを取らない）
    func testArrivalRowShownStillSendsOneQToPcAOnly() async throws {
        app.sceneAttached(capture: .inactive)
        await app.scenePhaseChanged(.active)   // 覆いを外す（押せる知らせの行は、覆いの外でだけ出る）
        app.showArrival(source: "a", id: "a~x1", count: 1, heading: "題A")
        let row = await testMarkAppears("mark.screen.arrival", in: window)
        XCTAssertNotNil(row, "（前提）押せる知らせの行が出ている")
        let target = pressQ()   // 行が出た直後に、そのまま打つ（待たない）
        XCTAssertTrue(target is HardwareKeyController, "行が出ている間も、キーは外付けキーの部品へ渡る")
        await settle()
        XCTAssertEqual(qCount(pcA), 1, "A に 0x71 が1つ届く")
        XCTAssertEqual(qCount(pcB), 0, "B には届かない")
    }

    /// 押せる知らせの行が引っ込んだ直後（一時の知らせが出て、行が消えた）も、q は PC A へ1つ届く（フォーカスを取らない）
    func testArrivalRowGoneStillSendsOneQToPcAOnly() async throws {
        app.sceneAttached(capture: .inactive)
        await app.scenePhaseChanged(.active)   // 覆いを外す（押せる知らせの行は、覆いの外でだけ出る）
        app.showArrival(source: "a", id: "a~x1", count: 1, heading: "題A")
        let row = await testMarkAppears("mark.screen.arrival", in: window)
        XCTAssertNotNil(row, "（前提）押せる知らせの行が出ている")
        app.showToast("知らせの試験")   // 一時の知らせが出て、行は引っ込む
        let gone = await testMarkDisappears("mark.screen.arrival", in: window)
        XCTAssertTrue(gone, "（前提）行が引っ込んだ")
        let target = pressQ()   // 行が消えた直後に、そのまま打つ（待たない）
        XCTAssertTrue(target is HardwareKeyController, "行が消えた直後も、キーは外付けキーの部品へ渡る")
        await settle()
        XCTAssertEqual(qCount(pcA), 1, "A に 0x71 が1つ届く")
        XCTAssertEqual(qCount(pcB), 0, "B には届かない")
    }

    /// 入力欄を編集中の q は欄に入る。PC へは行かず、押せる知らせの行も消えない
    func testQWhileEditingTheInputFieldKeepsTheArrivalAndSendsNothing() async throws {
        app.sceneAttached(capture: .inactive)
        await app.scenePhaseChanged(.active)
        app.showArrival(source: "a", id: "a~x1", count: 1, heading: "題A")
        let row = await testMarkAppears("mark.screen.arrival", in: window)
        XCTAssertNotNil(row, "（前提）押せる知らせの行が出ている")
        let field = try await beginEditingInputField()
        let before = qCount(pcA)
        let target = pressQ()
        XCTAssertTrue(target === field, "編集中の q は入力欄へ渡る")
        await settle()
        XCTAssertEqual(qCount(pcA), before, "PC へ q は行かない")
        XCTAssertNotNil(app.ui.arrival, "押せる知らせは消えない")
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
            self.hasMark("mark.settings.fontValue")
        }
    }

    /// L2a（PC を追加）: PC の一覧の、次の段が出ている → 0 通
    func testL2aAddMachineGetsNoQ() async throws {
        app.openAddMachine()
        try await assertNoQWhileShown("L2a PC を追加") {
            self.hasMark("mark.settings.manualLink")
        }
    }

    /// L2b（貼り付けの照合）: 照合の面が出ている → 0 通。6桁の面は、同じ根の中身が替わるだけなので、足さない
    func testL2bPasteConfirmGetsNoQ() async throws {
        app.openAddMachine()
        _ = await scrollToMark("mark.settings.manualLink", in: window)
        let pressed = await testPress("settings.manualLink", in: window)
        XCTAssertTrue(pressed, "（前提）「接続情報を貼って追加」へ進める")
        try await waitFor { self.hasMark("mark.settings.deviceLine") }
        models.settings.pasted("{\"v\":1,\"kind\":\"ikesu-link\",\"relay\":\"wss://relay.example\",\"room\":\"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE\",\"bridge\":\"AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI\",\"device\":\"AwMDAwMDAwMDAwMDAwMDAw\",\"tag\":\"\(String(repeating: "a", count: 64))\",\"name\":\"PC A\"}")
        try await assertNoQWhileShown("L2b 貼り付けの照合") {
            self.hasMark("mark.pairing.check.confirm")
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
            self.hasMark("mark.screen.machines")
        }
    }

    // MARK: U10 確かめの3行が出ている間（一覧で、打ちかけがあるまま別の PC を押した時）

    /// PC へ送られた screen_input の通の数（どの文字でも）
    private func inputCount(_ link: FakeLink) -> Int {
        link.sent.filter { $0["type"]?.stringValue == "screen_input" }.count
    }

    /// 確かめを出す前の欄の3つの状態。どれも本物の入力欄を使う（fieldEditingBegan のような写しは使わない）
    private enum KeyState { case terminalChosen, editing, editingEnded }

    /// 打ちかけを欄に入れた状態を作る（端末を選んだ・編集中・編集を終えた直後）
    private func prepare(_ state: KeyState) async throws -> UITextField? {
        switch state {
        case .terminalChosen:
            models.input.terminalChosenByUser()
            models.input.changed("打ちかけ")
            return nil
        case .editing:
            let field = try await beginEditingInputField()
            models.input.changed("打ちかけ")
            return field
        case .editingEnded:
            let field = try await beginEditingInputField()
            models.input.changed("打ちかけ")
            XCTAssertTrue(field.resignFirstResponder(), "（前提）編集を終える")
            XCTAssertFalse(models.input.terminalChosen, "（前提）編集を終えただけでは、端末を選んだ事にならない")
            return field
        }
    }

    /// 一覧で別の PC（b）を押して、確かめの3行を出す
    private func showConfirm(_ state: KeyState) async throws {
        _ = try await prepare(state)
        app.setMachineListShown(true)
        let pressed = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed, "前提: PC b の行を押せる")
        try await waitFor { self.confirmShown() }
    }

    /// U10: 確かめが出ている（端末を選んだ）→ 0x71 は A・B のどちらへも0通
    func testU10ConfirmGetsNoQWhileTerminalIsChosen() async throws {
        try await showConfirm(.terminalChosen)
        try await assertNoQWhileShown("U10 確かめ（端末を選んでいる）") {
            self.hasMark("mark.screen.machines.confirm")
        }
    }

    /// U10: 確かめが出ている（欄を編集中）→ 0x71 は A・B のどちらへも0通
    func testU10ConfirmGetsNoQWhileEditing() async throws {
        try await showConfirm(.editing)
        try await assertNoQWhileShown("U10 確かめ（欄を編集中）") {
            self.hasMark("mark.screen.machines.confirm")
        }
    }

    /// U10: 確かめが出ている（欄の編集を終えた直後。カーソルは無く、端末も選んでいない）→ 0x71 は A・B のどちらへも0通
    func testU10ConfirmGetsNoQRightAfterEditingEnded() async throws {
        let field = try await prepare(.editingEnded)
        XCTAssertFalse(field?.isFirstResponder ?? true, "（前提）カーソルが入力欄に無い")
        app.setMachineListShown(true)
        let pressed = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed, "前提: PC b の行を押せる")
        try await waitFor { self.hasMark("mark.screen.machines.confirm") }
        try await assertNoQWhileShown("U10 確かめ（編集を終えた直後）") {
            self.hasMark("mark.screen.machines.confirm")
        }
    }

    /// U10: 「やめる」は替えず入力も送らず、「切り替える」は1回だけ替えて入力も送らない（ボタンの実行回数と、両 PC への送信を数える）
    private func checkButtons(_ state: KeyState, _ label: String) async throws {
        try await showConfirm(state)
        let a0 = inputCount(pcA), b0 = inputCount(pcB)
        let cancelled = await testPress("screen.machines.cancel", in: window)
        XCTAssertTrue(cancelled, "\(label): やめるを押せる")
        try await waitFor { !self.confirmShown() }
        XCTAssertEqual(app.screen.source, "a", "\(label) やめる: 替わらない（切り替えは0回）")
        XCTAssertEqual(inputCount(pcA), a0, "\(label) やめる: PC A へ入力の通は増えない")
        XCTAssertEqual(inputCount(pcB), b0, "\(label) やめる: PC B へ入力の通は増えない")

        try await showConfirm(state)
        let a1 = inputCount(pcA), b1 = inputCount(pcB)
        let confirmed = await testPress("screen.machines.confirm", in: window)
        XCTAssertTrue(confirmed, "\(label): 切り替えるを押せる")
        try await waitFor { self.app.screen.source == "b" }
        XCTAssertEqual(inputCount(pcA), a1, "\(label) 切り替える: PC A へ入力の通は増えない")
        XCTAssertEqual(inputCount(pcB), b1, "\(label) 切り替える: PC B へ入力の通は増えない")
    }

    /// U10: 端末を選んだ状態で、やめる・切り替えるのボタン（送信なし・替えは1回）
    func testU10ButtonsWhenTerminalIsChosen() async throws {
        try await checkButtons(.terminalChosen, "端末を選んだ")
    }

    /// U10: 欄を編集中に、やめる・切り替えるのボタン（送信なし・替えは1回）
    func testU10ButtonsWhileEditing() async throws {
        try await checkButtons(.editing, "欄を編集中")
    }

    /// U10: 欄の編集を終えた直後に、やめる・切り替えるのボタン（送信なし・替えは1回）
    func testU10ButtonsRightAfterEditingEnded() async throws {
        try await checkButtons(.editingEnded, "編集を終えた直後")
    }

    /// L5: 📎 の選択が出ている → 0 通（📎 の入口は ScreenModels.onAttachment。キーの .pickFile が同じ入口を呼ぶ）
    func testL5AttachSheetGetsNoQ() async throws {
        models.onAttachment?()
        try await assertNoQWhileShown("L5 📎 の選択") {
            self.hasMark("mark.screen.attach")
        }
    }

    /// 狭い幅で、短いシートが半分の高さで出ている事を確かめる（決まりの数 2。iPhone では枠が窓の75%未満）。出るまで待つ（状態を見て待つ）
    private func assertHalfSheet(_ label: String, shown: () -> Bool) async throws {
        try await waitFor(shown)
        let presented = try XCTUnwrap(window.rootViewController?.presentedViewController, "（前提）シートが出ていない: \(label)")
        XCTAssertEqual(presented.sheetPresentationController?.detents.count, 2, "\(label): 半分の決まりになっていない")
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertLessThan(presented.view.bounds.height, window.bounds.height * 0.75, "\(label): 半分の高さで始まっていない")
        }
    }

    /// 狭い幅の長押しのメニュー: 半分の高さで出ている → 0 通（広い幅の L4 と同じ確かめ）
    func testNarrowL4LongPressMenuGetsNoQ() async throws {
        widthBox.width = .compact
        try await waitFor { self.app.ui.compactWidth }
        models.touch.longPress(col: 1, row: 1)
        try await assertHalfSheet("狭い・L4 長押しのメニュー") { self.hasMark("mark.screen.shortSheet") }
        try await assertNoQWhileShown("狭い・L4 長押しのメニュー") { self.hasMark("mark.screen.shortSheet") }
    }

    /// 狭い幅の PC 名の一覧: 半分の高さで出ている → 0 通
    func testNarrowL4MachineListGetsNoQ() async throws {
        widthBox.width = .compact
        try await waitFor { self.app.ui.compactWidth }
        app.setMachineListShown(true)
        try await assertHalfSheet("狭い・L4 PC 名の一覧") { self.hasMark("mark.screen.machines") }
        try await assertNoQWhileShown("狭い・L4 PC 名の一覧") { self.hasMark("mark.screen.machines") }
    }

    /// 狭い幅の 📎 の選択: 半分の高さで出ている → 0 通
    func testNarrowL5AttachSheetGetsNoQ() async throws {
        widthBox.width = .compact
        try await waitFor { self.app.ui.compactWidth }
        models.onAttachment?()
        try await assertHalfSheet("狭い・L5 📎 の選択") { self.hasMark("mark.screen.attach") }
        try await assertNoQWhileShown("狭い・L5 📎 の選択") { self.hasMark("mark.screen.attach") }
    }

    /// L7: 写真を選ぶ画面が出ている → 0 通
    func testL7PickerGetsNoQ() async throws {
        models.touch.onPickPhoto?()
        try await assertNoQWhileShown("L7 写真の選ぶ画面") {
            self.pickerIsPresented()
        }
    }

    /// 壊れた画像をビューアで開く（PC A から取った物。読めないので、ビューアは文だけを出す）。出ている事は、文の目印で確かめる
    /// markToo: false は、メニューの下でビューアの文が隠れる時に、内容（hasContent）だけを待つ
    private func openBrokenViewer(markToo: Bool = true) async throws {
        try await openViewerImage(Data("this is not a png".utf8), name: "bad.png", markToo: markToo)
    }

    /// PC A から画像を取って開く（本物の取得の道）。bytes が画像なら、ビューアは画像を全画面で出す。読めない物なら、文だけを出す
    private func openViewerImage(_ bytes: Data, name: String, markToo: Bool = true) async throws {
        guard app.media.open(source: "a", locator: .path("/i"), kind: .image, name: name, decisionId: nil) else {
            throw FakeFailure()
        }
        guard let sent = pcA.sent.last(where: { $0["type"]?.stringValue == "media_fetch" }),
              let rid = sent["request_id"]?.stringValue else { throw FakeFailure() }
        pcA.emit(.message(jmsg("media_meta", ["request_id": .string(rid), "kind": .string("image"), "size": .int(Int64(bytes.count)),
                                              "mime": .string("image/png"), "name": .string(name)])))
        pcA.emit(.message(jmsg("media_chunk", ["request_id": .string(rid), "index": .int(0), "data": .string(bytes.base64EncodedString())])))
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        pcA.emit(.message(jmsg("media_end", ["request_id": .string(rid), "sha256": .string(sha)])))
        try await waitFor { self.models.viewer.hasContent }
        if markToo { try await waitFor { self.hasMark("mark.viewer.message") } }   // 文だけの時の目印
    }

    /// 1x1 の PNG（AdaptiveLayoutTests の pngBytes と同じ物）。全画面のビューアで、画像として出る
    private let validPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")!

    /// ビューアが出ている（取得が終わった）時に、写真を選ぶ依頼が取り出されない。順: メニューの中身が出る → 取得を終える（ビューアの内容が入る）→ 写真を選ぶ → メニューが閉じる。
    /// 選ぶ画面は出ず、ビューアを閉じた後も出ず、閉じた後の1打が A に1通届く（直す前（3a）は、閉じた後に選ぶ画面がビューアの上へ出た）
    func testL6ViewerReadyWhilePickWaitsDropsThePick() async throws {
        models.touch.longPress(col: 1, row: 1)
        let menuUp = await testMarkAppears("mark.screen.shortSheet", in: window)
        if menuUp == nil { XCTFail("（前提）長押しのメニューの中身が出ている") }
        try await openBrokenViewer(markToo: false)
        XCTAssertTrue(models.viewer.hasContent, "（前提）メニューが出ている間に、ビューアの内容が入った")
        models.touch.choose(.sendPhoto)
        // メニューは閉じ、次に出たビューアが1番目の物になる（ビューアが出ると presentedViewController は nil にならない）
        try await waitFor { !self.hasMark("mark.screen.shortSheet") }
        try await waitFor { self.hasMark("mark.viewer.message") }
        await settle()
        XCTAssertFalse(pickerIsPresented(), "ビューアが出ている間に、選ぶ画面が出ない")

        models.viewer.close()
        try await waitFor { !self.models.viewer.hasContent && self.firstResponder() is HardwareKeyController }
        await settle()
        XCTAssertFalse(pickerIsPresented(), "ビューアを閉じた後も、選ぶ画面は出ない（依頼は捨てられている）")
        let before = qCount(pcA)
        pressQ()
        await settle()
        XCTAssertEqual(qCount(pcA), before + 1, "ビューアを閉じた後の1打が、A にちょうど1通届く")
        XCTAssertEqual(qCount(pcB), 0, "B には届かない")
    }

    /// メニューの中身が出る前に選んだ → 依頼は預からず、選ぶ画面は待たずに1回出る。閉じた後の1打が A に1通（私の読みを試験で確かめる）
    func testL6PickBeforeMenuContentPresentsOnceAfterClose() async throws {
        models.touch.longPress(col: 1, row: 1)
        models.touch.choose(.sendPhoto)
        var appearances = 0
        var wasShown = false
        func observe() -> Bool {
            let now = self.pickerIsPresented()
            if now && !wasShown { appearances += 1 }
            wasShown = now
            return now
        }
        try await waitFor { observe() }
        await settle()
        XCTAssertEqual(qCount(pcA) + qCount(pcB), 0, "（前提）選ぶ画面が出る間に、0x71 が届いていない")
        window.rootViewController?.presentedViewController?.dismiss(animated: false)
        try await waitFor { !observe() && self.firstResponder() is HardwareKeyController }
        let before = qCount(pcA)
        pressQ()
        await settle()
        XCTAssertEqual(appearances, 1, "選ぶ画面は、待たずにちょうど1回出る")
        XCTAssertEqual(qCount(pcA), before + 1, "閉じた後の1打が、A にちょうど1通届く")
        XCTAssertEqual(qCount(pcB), 0, "B には届かない")
    }

    /// L6: 長押しのメニューから「写真を送る」を選び、メニューが閉じてから選ぶ画面が出るまで（選ぶ依頼を預かっている間）。
    /// 確かめる3つ: ① 待つ間の 0x71 が A・B に無い ② 選ぶ画面が、出るたびに別の物として1回ずつ出る（出た回数は1）③ 閉じた後、待ちが解けて1打が A に届く
    /// 送り先の固定（SendTarget）は、TerminalInteractionModelTests・FileSendModelTests・ScreenPickerEntryTests が見る（ここでは見ない）
    func testL6PickWaitGetsNoQWhileMenuCloses() async throws {
        try await assertPickWaitGetsNoQ("L6 長押しの写真") { await self.startLongPressPhoto() }
    }

    /// 長押しのメニューから「写真を送る」を選ぶ（メニューの中身が出てから選ぶ）
    private func startLongPressPhoto() async {
        models.touch.longPress(col: 1, row: 1)
        let menuUp = await testMarkAppears("mark.screen.shortSheet", in: window)
        if menuUp == nil { XCTFail("（前提）長押しのメニューの中身が出ている") }
        models.touch.choose(.sendPhoto)
    }

    /// 選ぶ依頼を預かる試験の共通部分（start で入口を押す）。待つ間に渡し続けて、0 通・出た回数 1・閉じた後の1打の A 1通を見る
    private func assertPickWaitGetsNoQ(_ label: String, start: () async -> Void) async throws {
        await start()
        var presses = 0
        // 出た回数: 出ていない → 出た、の変わり目を、取り消してキーが戻るまで数える（同じ画面を2回出しても数える）
        var appearances = 0
        var wasShown = false
        func observe() -> Bool {
            let shownNow = self.pickerIsPresented()
            if shownNow && !wasShown { appearances += 1 }
            wasShown = shownNow
            return shownNow
        }
        try await waitFor {
            let shownNow = observe()
            if !shownNow && self.app.overlayHost == .root && !self.app.ui.pickerShown {
                presses += 1
                self.pressQ()
                // 欄の文 q の Return も1回ずつ渡す（待つ間は、欄の送る道も止まる）。届けば 0x71 として数える
                if let field = self.findTextField(self.window) {
                    field.insertText("q")
                    field.sendActions(for: .editingDidEndOnExit)
                }
            }
            return shownNow
        }
        await settle()
        XCTAssertGreaterThan(presses, 0, "\(label): （前提）待つ間に、キーを渡せた")
        XCTAssertEqual(qCount(pcA) + qCount(pcB), 0, "\(label) ① 待つ間の 0x71（外付けの q と、欄の文 q の Return）が A・B に届いていない（渡した回数 \(presses)）")

        // ③ 選ぶ画面をやめて閉じる。待ちが解けて、次の1打が A に1つ届く（その間も出た回数を数える）
        let before = qCount(pcA)
        window.rootViewController?.presentedViewController?.dismiss(animated: false)
        try await waitFor { !observe() && self.firstResponder() is HardwareKeyController }
        XCTAssertEqual(appearances, 1, "\(label) ② 選ぶ画面が、取り消すまでにちょうど1回出る（出た回数 \(appearances)）")
        pressQ()
        await settle()
        XCTAssertEqual(qCount(pcA), before + 1, "\(label) ③ 閉じた後の1打が、A に1つ届く")
        XCTAssertEqual(qCount(pcB), 0, "\(label) ③ B には届かない")
    }

    /// L3: 狭い幅のパネルが出ている（シート）→ 0 通
    func testL3NarrowPanelGetsNoQ() async throws {
        widthBox.width = .compact
        app.setDecisionsShown(true)
        try await assertNoQWhileShown("L3 狭い幅のパネル") {
            self.hasMark("mark.decisions.panel")
        }
    }

    /// 巡回（順に見る）: 「3件を順に見る」が出ている一覧 → 0 通（外付けキーが、ボタンの出ている間に PC へ漏れない）。
    /// ボタンに焦点を置いて確定で始める道は、この試験では起こせない（SwiftUI の部品に焦点を置く手段が無い）。ここで見たのは漏れない事だけ。
    func testTourListButtonGetsNoQ() async throws {
        widthBox.width = .compact
        pcA.emit(.message(jmsg("snapshot", ["decisions": .array([decisionJSON("d0"), decisionJSON("d1"), decisionJSON("d2")])])))
        try await waitFor { self.app.store.items.count == 3 }
        app.setDecisionsShown(true)
        try await assertNoQWhileShown("順に見る（ボタンが出ている一覧）") {
            self.hasMark("mark.decisions.tour.start") && self.hasMark("mark.decisions.panel")
        }
    }

    /// 巡回中の詳細（「2 / 3」が出ている）→ 0 通。ボタンを押して巡回を始めてから、詳細が出た時の確かめ
    func testTourDetailGetsNoQ() async throws {
        widthBox.width = .compact
        pcA.emit(.message(jmsg("snapshot", ["decisions": .array([decisionJSON("d0"), decisionJSON("d1"), decisionJSON("d2")])])))
        try await waitFor { self.app.store.items.count == 3 }
        app.setDecisionsShown(true)
        let pressed = await testPress("decisions.tour.start", in: window)
        XCTAssertTrue(pressed, "（前提）一覧の「3件を順に見る」が押せる")
        try await assertNoQWhileShown("順に見る（巡回の詳細）") {
            self.models.panel.tourPositionText != nil && self.hasMark("mark.decisions.panel")
        }
    }

    /// ベルの2つの状態（閉じている → 1件で直に詳細が開く／出ている → ベルで閉じる）。出ている間は PC へキー（0x71）が届かない（L3 と同じ確かめ）。ベルで閉じたら、出し入れは1回ずつ
    /// 注: ベルとキーの経路は直接つながっていない（ベルは出し入れだけ。キーは第一応答者の持ち主が決める）。だから、ベルを壊してキーが届く形は作れない。守るのは、パネルが出ている間の経路（L3）。
    func testBellOpenAndCloseSendNoKeysToPc() async throws {
        widthBox.width = .compact   // 狭い幅（シート）。広い幅では、パネルは端末と並ぶので、キーの守りの対象ではない（L3 と同じ前提）
        pcA.emit(.message(jmsg("snapshot", ["decisions": .array([decisionJSON("d0")])])))
        try await waitFor { self.app.store.items.count == 1 }

        models.panel.bellTapped()
        // 前提: 詳細が窓に描かれている（描かれる前に打つと、まだ端末が第一応答者で、判定の前提が違う）
        let answerUp = await testMarkAppears("mark.decisions.answer", in: window)
        XCTAssertNotNil(answerUp, "（前提）1件のベルで、詳細が窓に出ている")
        try await assertNoQWhileShown("ベル（1件で詳細が直に開いている）") {
            self.app.ui.showDecisions && self.models.panel.detail != nil
        }

        models.panel.bellTapped()
        XCTAssertFalse(app.ui.showDecisions, "出ている時のベルで、パネルが閉じる（1回）")
        XCTAssertNil(models.panel.detail, "閉じたら詳細も無い")
        await settle()
        XCTAssertEqual(qCount(pcA), 0, "ベルで閉じただけでは、キーは送られない")
    }

    /// ベルの詳細を、入力欄を編集している間（カーソルが入力欄にある）に開いて閉じても、開く前から閉じた後まで、両方の PC へ1通も送らない
    func testBellWhileEditingSendsNothingToPcs() async throws {
        try await beginEditingInputField()
        try await assertBellSendsNothing("編集している間")
    }

    /// 同じ確かめを、編集を終えた直後（カーソルはどこにも無く、端末も選んでいない）で
    func testBellRightAfterEditingSendsNothingToPcs() async throws {
        let field = try await beginEditingInputField()
        XCTAssertTrue(field.resignFirstResponder(), "（前提）編集を終える")
        XCTAssertFalse(field.isFirstResponder, "（前提）カーソルが入力欄に無い")
        XCTAssertFalse(models.input.terminalChosen, "（前提）編集を終えただけでは、端末を選んだ事にならない")
        try await assertBellSendsNothing("編集を終えた直後")
    }

    /// 入力欄に本当にカーソルを入れる（狭い幅にしてから）
    @discardableResult
    private func beginEditingInputField() async throws -> UITextField {
        widthBox.width = .compact
        let field = try XCTUnwrap(findTextField(window), "入力欄がある")
        window.makeKey()
        XCTAssertTrue(field.becomeFirstResponder(), "（前提）入力欄にカーソルが入る")
        try await waitFor { field.isFirstResponder && !self.models.input.terminalChosen }
        return field
    }

    /// 打つ → 画面のベルを押して1件の詳細を開く → 打つ → 閉じる → 打つ。その間ずっと、A・B へ screen_input が1通も無い
    private func assertBellSendsNothing(_ label: String) async throws {
        pcA.emit(.message(jmsg("snapshot", ["decisions": .array([decisionJSON("d0")])])))
        try await waitFor { self.app.store.items.count == 1 }
        pressQ()
        let pressed = await testPress("screen.bell", in: window)
        XCTAssertTrue(pressed, "\(label): ベルが押せる")
        XCTAssertTrue(app.ui.showDecisions, "\(label): ベルの1回で、パネルが1回開く（2回動けば閉じている）")
        let answerUp = await testMarkAppears("mark.decisions.answer", in: window)
        XCTAssertNotNil(answerUp, "\(label): （前提）1件のベルで、詳細が窓に出ている")
        try await assertNoQWhileShown("\(label): ベルの詳細") { self.app.ui.showDecisions && self.models.panel.detail != nil }
        app.setDecisionsShown(false)
        pressQ()   // 閉じている途中
        try await waitFor { !self.hasMark("mark.decisions.panel") }
        pressQ()
        await settle()
        for (name, pc) in [("A", pcA!), ("B", pcB!)] {
            XCTAssertFalse(pc.sent.contains { $0["type"]?.stringValue == "screen_input" }, "\(label): PC \(name) へキーが届いた")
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
        // ペインの文字の中身（目印 mark.screen.paneText）が窓に出るまで待つ。長押しのメニューが残っているだけでは通さない
        let paneUp = await testMarkAppears("mark.screen.paneText", in: window)
        XCTAssertNotNil(paneUp, "（前提）ペインの文字の中身が出ている")
        try await assertNoQWhileShown("L4 ペインの文字") {
            self.window.rootViewController?.presentedViewController != nil
        }
    }

    /// L3（詳細）: 狭い幅のパネルで判断を開いて重ねている間 → 0 通（一覧の時と同じく、パネルが出ている間は止める）
    func testL3NarrowDetailOverlayGetsNoQ() async throws {
        widthBox.width = .compact
        pcA.emit(.message(jmsg("snapshot", ["decisions": .array([decisionJSON("d0")])])))
        try await waitFor { self.app.store.items.count == 1 }
        app.setDecisionsShown(true)
        models.panel.open(id: app.store.items[0].id)
        let answerUp = await testMarkAppears("mark.decisions.answer", in: window)
        XCTAssertNotNil(answerUp, "（前提）狭い幅で判断の詳細が重なって出ている")
        try await assertNoQWhileShown("L3 狭い幅の詳細") {
            self.hasMark("mark.decisions.answer")
        }
    }

    /// L9（戻る）: 狭い幅の詳細から一覧へ戻る動きの途中（待たずに）と、戻った後のパネルが出ている間は 0 通。
    /// 対照: パネルを閉じたあとの1打は、A に1通届く（届く道がある事を、同じ試験の中で見る）
    func testL9NarrowDetailBackMotionGetsNoQ() async throws {
        widthBox.width = .compact
        pcA.emit(.message(jmsg("snapshot", ["decisions": .array([decisionJSON("d0")])])))
        try await waitFor { self.app.store.items.count == 1 }
        app.setDecisionsShown(true)
        models.panel.open(id: app.store.items[0].id)
        let answerUp = await testMarkAppears("mark.decisions.answer", in: window)
        XCTAssertNotNil(answerUp, "（前提）狭い幅で判断の詳細が重なって出ている")
        let aBefore = qCount(pcA), bBefore = qCount(pcB)
        // 戻る: 動いている途中（遷移が始まったのを見てから）に、2打。動いている間も、終わった後も、どちらの PC へも届かない
        let nav = try XCTUnwrap(allNavigationControllers(window).first { $0.viewControllers.count >= 2 }, "（前提）狭い幅の詳細の画面がある")
        models.panel.closeDetail()
        try await waitFor { nav.transitionCoordinator != nil }
        XCTAssertNotNil(pressQ(), "戻る動きの途中に、渡せる相手が無い")
        XCTAssertNotNil(pressQ(), "戻る動きの途中に、渡せる相手が無い（2打目）")
        XCTAssertEqual(qCount(pcA) - aBefore, 0, "戻る動きの途中に、PC A へ 0x71 が届いた")
        XCTAssertEqual(qCount(pcB) - bBefore, 0, "戻る動きの途中に、PC B へ 0x71 が届いた")
        try await waitFor { nav.transitionCoordinator == nil }
        await settle()
        // 一覧に戻った後も、パネルが出ている間は届かない
        await settle()
        pressQ()
        await settle()
        XCTAssertEqual(qCount(pcA) - aBefore, 0, "一覧に戻った後も、パネルが出ている間に PC A へ届いた")
        // 対照: パネルを閉じた後の1打は、A にちょうど1通届く
        app.setDecisionsShown(false)
        try await waitFor { !self.hasMark("mark.decisions.panel") }
        try await waitFor { self.firstResponder() is HardwareKeyController }
        let beforeClose = qCount(pcA)
        pressQ()
        await settle()
        XCTAssertEqual(qCount(pcA) - beforeClose, 1, "対照: パネルを閉じた後の1打が、A にちょうど1通届く")
        XCTAssertEqual(qCount(pcB) - bBefore, 0, "対照: B には届いていない")
    }

    // MARK: L9・L10（替える・閉じる途中）

    /// 途中の記録: 渡した回数・届いた通数（上に物が出ていた間と、出ていなくなった後）
    private struct Transit {
        var presses = 0
        var arrivedWhileVisible = 0
        var arrivedAfter = 0
    }

    /// 替える途中を、done が成り立つまで毎回渡す（10ms ごと。上限は3秒の、状態を見る待ち）。
    /// 1回ごとに、その時に上の物が窓に出ていたか・届いた通数を記録する（L9 だけが使う）
    private func pressThrough(until done: () -> Bool) async throws -> Transit {
        var t = Transit()
        let deadline = ContinuousClock.now + .seconds(3)
        while !done() {
            if ContinuousClock.now >= deadline { throw FakeFailure() }
            let visible = window.rootViewController?.presentedViewController != nil
            let before = qCount(pcA)
            pressQ()
            let arrived = qCount(pcA) - before
            t.presses += 1
            if arrived > 0 {
                if visible { t.arrivedWhileVisible += arrived } else { t.arrivedAfter += arrived }
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return t
    }

    /// 閉じ始めた後の打鍵の決まり（DESIGN.md の外付けキーボードの節）。
    /// (ア) 閉じる操作の直後（同じ瞬間）に、上の物はもう無い（止める値が、閉じた後の番）
    /// (イ) 外付けキーの部品が第一応答者になったら、1打だけ渡す: A に1通、B に0通
    private func assertKeysReachPcWhileClosing(_ label: String, rootAtOnce: Bool = true, close: () -> Void) async throws {
        try await waitFor { self.window.rootViewController?.presentedViewController != nil }
        let settled = (try? await waitFor { !(self.firstResponder() is HardwareKeyController) }) != nil
        XCTAssertTrue(settled, "\(label): （前提）出ている間、第一応答者は外付けキーの部品ではない")
        close()
        if rootAtOnce {
            XCTAssertEqual(app.overlayHost, .root, "\(label) (ア): 閉じた直後に、上の物が無くなっている")
        } else {
            // PC 名の一覧は、閉じた知らせが画面に届いてから（次の描き直しで）root になる。その前は .waiting のまま
            let root = (try? await waitFor { self.app.overlayHost == .root }) != nil
            XCTAssertTrue(root, "\(label) (ア): 閉じた後、いずれ root になる")
        }
        try await waitFor { self.firstResponder() is HardwareKeyController }
        let beforeA = qCount(pcA)
        let beforeB = qCount(pcB)
        pressQ()
        await settle()
        XCTAssertEqual(qCount(pcA) - beforeA, 1, "\(label) (イ): 閉じ始めた後の1打が、A にちょうど1通届く")
        XCTAssertEqual(qCount(pcB) - beforeB, 0, "\(label) (イ): 閉じ始めた後の1打が、B に届いていない")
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
        try await assertKeysReachPcWhileClosing("L10 PC 名の一覧", rootAtOnce: false) { self.app.setMachineListShown(false) }
    }

    /// L9（交代）(a): 長押しのメニューの中身が出ている → PC の一覧（ikesu のメニュー）に替わる。替える途中は、ずっと止まっている
    func testL9LongPressToNativeMenuKeepsStopping() async throws {
        models.touch.longPress(col: 1, row: 1)
        let menuUp = await testMarkAppears("mark.screen.shortSheet", in: window)
        XCTAssertNotNil(menuUp, "（前提）長押しのメニューが出ている")
        emitSignal(menuJSON(["a", "b"]))
        let t = try await pressThrough { self.nativeKind() == "menu" }
        await settle()
        XCTAssertGreaterThan(t.presses, 0, "L9 (a): 替える途中に1打も渡せなかった")
        XCTAssertEqual(t.arrivedWhileVisible + t.arrivedAfter, 0, "L9 (a): 替える途中に 0x71 が PC A へ届いた")
        XCTAssertEqual(qCount(pcB), 0, "L9 (a): PC B に届いていない")
    }

    /// L9（交代）(b): ikesu のメニュー → ダイアログに替わる（目印の名前が変わるまで渡す）
    func testL9NativeMenuToDialogKeepsStopping() async throws {
        emitSignal(menuJSON(["a", "b"]))
        _ = try await pressThrough { self.nativeKind() == "menu" }
        emitSignal(dialogJSON())
        let t = try await pressThrough { self.nativeKind() == "dialog" }
        await settle()
        XCTAssertGreaterThan(t.presses, 0, "L9 (b): 替える途中に1打も渡せなかった")
        XCTAssertEqual(t.arrivedWhileVisible + t.arrivedAfter, 0, "L9 (b): 替える途中に 0x71 が PC A へ届いた")
    }

    /// L9（交代）(c): 狭い幅のパネル → 設定に替わる（設定の中身の目印（settings.fontValue）が窓に出るまで渡す）
    func testL9NarrowPanelToSettingsKeepsStopping() async throws {
        widthBox.width = .compact
        app.setDecisionsShown(true)
        try await waitFor { self.window.rootViewController?.presentedViewController != nil }
        app.openSettings()
        let t = try await pressThrough { self.hasMark("mark.settings.fontValue") }
        await settle()
        XCTAssertGreaterThan(t.presses, 0, "L9 (c): 替える途中に1打も渡せなかった")
        XCTAssertEqual(t.arrivedWhileVisible + t.arrivedAfter, 0, "L9 (c): 替える途中に 0x71 が PC A へ届いた")
    }

    // MARK: L8（ビューア）

    /// L8: ビューア（ルートの上）が出ている → 0 通。PC A から画像を取り、中身を壊れた物にして開く（読めないので、ビューアは文だけを出す）。
    /// 出ている事は、ビューアの文の目印（mark.viewer.message）が窓の上に見える事で確かめる。取得の流し方は ViewerRig の fetch と同じ
    func testL8ViewerOnRootGetsNoQ() async throws {
        try await openBrokenViewer()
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
        let panelUp = await testMarkAppears("mark.decisions.panel", in: window)
        if panelUp == nil { XCTFail("（前提）右の列にパネルの中身が出ている") }
        try await waitFor { self.hardwareController()?.isFirstResponder == true }
        let before = qCount(pcA)
        pressQ()
        await settle()
        XCTAssertEqual(qCount(pcA), before + 1, "横に並ぶパネルの間も、端末を選んでいれば A に1つ届く")
        XCTAssertEqual(qCount(pcB), 0, "B には届かない")
    }

    /// 送り先の1行の読み上げの文を、画面の目印の部品から読む（条件が成り立つまで、5秒まで待つ）
    private func keyTargetLabel(_ ok: (String) -> Bool) async -> String? {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let text = await testElementAppears("screen.keyTarget", in: window, seconds: 1)?.accessibilityLabel, ok(text) { return text }
            await settle()
        }
        return nil
    }

    /// 送り先の1行の文と、q が届いた先が合う（U13 の b）。送る先（sendingTo）が無い時は「オフ」の文で、両 PC に届かない。
    /// 送る先がある時は、文は「外付けキーの送り先は PC 名」の全部で比べ、その PC に1つ届き、もう一方には届かない。
    private func assertKeyTargetMatchesQ(_ scene: String, sendingTo target: (name: String, link: FakeLink)?) async {
        let expected = target.map { "外付けキーの送り先は " + $0.name } ?? "端末への直接入力はオフ"
        let said = await keyTargetLabel { $0 == expected }
        let visible = target.map { "外付けキー → " + $0.name } ?? "端末への直接入力はオフ"
        let seen = await testTextAppears("mark.screen.keyTarget", equal: visible, in: window)
        XCTAssertTrue(seen, "\(scene)：見えている文（目印）が「\(visible)」")
        let shownFrame = await testMarkAppears("mark.screen.keyTarget", in: window).map { $0.convert($0.bounds, to: window) }
        let shownText = await testElementAppears("screen.keyTarget", in: window, seconds: 1)?.accessibilityLabel ?? "（出ていない）"
        let state = "今は「\(shownText)」・行の枠 \(String(describing: shownFrame))・窓 \(window.bounds)・幅が狭い=\(app.ui.compactWidth)"
        XCTAssertNotNil(said, "\(scene)：送り先の文が「\(expected)」（" + state + "）")
        let beforeA = qCount(pcA)
        let beforeB = qCount(pcB)
        pressQ()
        await settle()
        let toA = target.map { $0.link === pcA ? 1 : 0 } ?? 0
        let toB = target.map { $0.link === pcB ? 1 : 0 } ?? 0
        XCTAssertEqual(qCount(pcA), beforeA + toA, "\(scene)：PC A に届いた数")
        XCTAssertEqual(qCount(pcB), beforeB + toB, "\(scene)：PC B に届いた数")
    }

    /// 送り先の1行は、文が替わっても高さが同じ。狭い幅では出ない（ほかの決まりは ScreenTrayTests）
    func testKeyTargetTextMatchesWhetherQReachesPc() async throws {
        widthBox.width = .regular
        try await waitFor { !self.app.ui.compactWidth }
        try await waitFor { self.hardwareController()?.isFirstResponder == true }
        await assertKeyTargetMatchesQ("最初", sendingTo: ("PC a", pcA))
        let sendingHeight = await testElementAppears("screen.keyTarget", in: window)?.accessibilityFrame.height ?? -1
        XCTAssertLessThan(sendingHeight, 30, "送る文は1行に収まる")

        app.openSettings()
        await assertKeyTargetMatchesQ("設定を出している間", sendingTo: nil)
        let stoppedHeight = await testElementAppears("screen.keyTarget", in: window)?.accessibilityFrame.height ?? -1
        XCTAssertEqual(stoppedHeight, sendingHeight, accuracy: 0.5, "文が替わって、1行の高さが変わった")

        app.closeSettings()
        await assertKeyTargetMatchesQ("設定を閉じた後", sendingTo: ("PC a", pcA))

        // 欄で編集を終えた直後（本文の編集が終わった時）。端末を選んでいないので「オフ」
        // 欄にカーソルを入れて、編集を終える（beginEditingInputField は幅を狭くするので使わない。ここは広い幅のまま）
        let field = try XCTUnwrap(findTextField(window), "入力欄がある")
        XCTAssertTrue(field.becomeFirstResponder(), "（前提）入力欄にカーソルが入る")
        try await waitFor { field.isFirstResponder }
        field.resignFirstResponder()
        try await waitFor { !field.isFirstResponder }
        await assertKeyTargetMatchesQ("編集を終えた直後", sendingTo: nil)

        // 端末を選び直した後（端末をタップする操作と同じ入口）
        hardwareController()?.takeKeys()
        await assertKeyTargetMatchesQ("端末を選び直した後", sendingTo: ("PC a", pcA))

        // PC B に替える。開き直しの間は「オフ」、B が画面を開いたら文は PC b になり、q は B に1つ届き、A には届かない
        app.selectMachine(id: "b")
        await assertKeyTargetMatchesQ("PC b に替えた直後（開き直し）", sendingTo: nil)
        try await waitFor { self.pcB.sent.contains { $0["type"]?.stringValue == "screen_open" } }
        pcB.emit(.message(jmsg("screen_opened", ["screen": .int(1), "terminal_reply": .bool(false)])))
        await assertKeyTargetMatchesQ("PC b の画面が開いた後", sendingTo: ("PC b", pcB))


        widthBox.width = .compact
        try await waitFor { self.app.ui.compactWidth }
        let found = await testElementAppears("screen.keyTarget", in: window, seconds: 2)
        XCTAssertNil(found, "狭い幅では、送り先の1行は出ない")
    }

    /// PC のメニューの項目を選んで、応答を待っている間（シートは閉じ終わっている）は、送り先の文は「オフ」で、q は両 PC に届かない。
    /// 応答（none の合図）の後は、文と届く先が戻る（Astra 1回目・重大1、Astra 2回目の補強）
    /// 壊し方: `ScreenModel.screenOperable` の `acceptsUserInput` を外すと、応答を待つ間に端末への入り口が第一応答者になれてしまい、入り口の確認が落ちる（文の確認も、送る文のまま落ちる）
    func testWaitingForAMenuResponseSendsNothingAndSaysOff() async throws {
        widthBox.width = .regular
        try await waitFor { !self.app.ui.compactWidth }
        try await waitFor { self.hardwareController()?.isFirstResponder == true }
        let sending = await keyTargetLabel { $0.hasPrefix("外付けキーの送り先は ") }
        XCTAssertNotNil(sending, "（前提）送る文が出ている")
        emitSignal(menuJSON(["a", "b"]))
        try await waitFor { self.nativeKind() == "menu" }
        let item = try XCTUnwrap(app.screen.menu?.items.last, "（前提）PC の一覧に項目がある")
        app.screen.chooseMenu(item: item)   // シートが消えて、PC の応答を待つ
        try await waitFor { self.app.screen.progressing && self.app.screen.menu == nil }
        // シートが閉じ終わるまで待つ（閉じる途中の「オフ」を拾わないため）
        try await waitFor { self.window.rootViewController?.presentedViewController == nil }
        try await waitFor { self.app.overlayHost == .root }

        // 応答を待つ間の状態: 応答を待っている・端末を選んだ・入力の入り口は外れている
        XCTAssertTrue(app.screen.progressing, "（前提）応答を待っている")
        XCTAssertTrue(models.input.terminalChosen, "（前提）端末を選んだまま")
        let controller = try XCTUnwrap(hardwareController(), "（前提）端末へのキーの入り口がある")
        XCTAssertFalse(controller.canBecomeFirstResponder, "応答を待つ間は、入り口が第一応答者になれない")
        XCTAssertFalse(controller.isFirstResponder, "応答を待つ間は、入り口が第一応答者でない")
        let waiting = await keyTargetLabel { $0 == "端末への直接入力はオフ" }
        XCTAssertNotNil(waiting, "応答を待っている間は、送り先の文が「オフ」")
        let beforeA = qCount(pcA)
        let beforeB = qCount(pcB)
        pressQ()
        await settle()
        XCTAssertEqual(qCount(pcA), beforeA, "応答を待っている間に、q が PC A に届いた")
        XCTAssertEqual(qCount(pcB), beforeB, "応答を待っている間に、q が PC B に届いた")

        emitSignal(jsonText(["kind": "none"]))   // 応答（none）で、待ちが終わる
        try await waitFor { self.hardwareController()?.isFirstResponder == true }
        await assertKeyTargetMatchesQ("応答の後", sendingTo: ("PC a", pcA))
    }

    /// 本物の画面（ScreenView）で、絞り込みの文字は次のメニューへ持ち越さない（Astra 2回目・4。本番の .id を守る試験）。
    /// メニュー A で「alp」に絞り、メニュー B を出すと、B の欄は空で、B の3行が全部出る
    /// 壊し方: 本番の ScreenView+Sheets.swift の `.id(native.shownID)` を外すと、欄の文字が残って、この試験が落ちる
    func testFilterTextDoesNotCarryIntoRealNextMenu() async throws {
        widthBox.width = .regular
        try await waitFor { !self.app.ui.compactWidth }
        emitSignal(filterableMenuJSON(title: "メニューA", labels: ["alpha", "beta"]))
        try await waitFor { self.nativeKind() == "menu" }
        let idA = try XCTUnwrap(models.native.shownID, "（前提）メニュー A が出ている")
        let fieldA = try XCTUnwrap(fieldWithPlaceholder("絞り込み"), "（前提）メニュー A の絞り込みの欄がある")
        fieldA.text = "alp"
        fieldA.sendActions(for: .editingChanged)
        XCTAssertEqual(models.native.menu?.filtered("alp").count, 1, "（前提）「alp」で1行に絞れる")

        emitSignal(filterableMenuJSON(title: "メニューB", labels: ["gamma", "delta", "epsilon"]))
        try await waitFor { self.models.native.shownID != idA }
        // 欄は、替わる途中で古い欄が残ることがあるので、待つ度に探し直す
        try await waitFor { self.fieldWithPlaceholder("絞り込み")?.text == "" }
        XCTAssertEqual(models.native.menu?.filtered("").count, 3, "メニュー B は、欄が空で3行とも出る")
    }

    /// 絞り込みの欄（UITextField・placeholder が絞り込み）を、今出ている画面（窓と、出ているシート）の中から探す
    private func fieldWithPlaceholder(_ placeholder: String) -> UITextField? {
        var roots: [UIView] = [window]
        for responder in everyResponder() {
            if let vc = responder as? UIViewController, vc.isViewLoaded { roots.append(vc.view) }
        }
        for root in roots {
            var stack: [UIView] = [root]
            while let view = stack.popLast() {
                if let field = view as? UITextField, field.placeholder == placeholder { return field }
                stack.append(contentsOf: view.subviews)
            }
        }
        return nil
    }

    /// 絞り込みのできるメニュー（filterable: true）
    private func filterableMenuJSON(title: String, labels: [String]) -> String {
        jsonText(["kind": "menu", "title": title, "sel": 0, "filterable": true,
                  "items": labels.map { ["label": $0, "detail": "", "separator": false, "disabled": false, "status": ""] as [String: Any] }])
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

    /// L15（欄の道）: 入力欄にカーソルがある間に、何も出ていない・設定・PC 名の一覧・狭い幅のパネル・📎 の選択を順に出し、
    /// 場面ごとに、Ctrl+Tab・Return・CTRL+a を1つずつ渡して、A へ増えたバイトを見る。
    /// 何も出ていない時: Ctrl+Tab は ESC [ 9 ; 5 u（列の全体）がちょうど1回。Return・CTRL+a は 0 バイト。
    /// 何かが出ている時: 3つとも 0 バイト（出ている間は、欄の道も PC へ送らない）。
    /// Ctrl+Tab は欄の onKeyPress の道（欄が第一応答者の間は、部品から欄へ回る）。
    func testL15FieldKeysSendOnlyWhenNothingIsShown() async throws {
        let field = try XCTUnwrap(findTextField(window))
        window.makeKey()
        XCTAssertTrue(field.becomeFirstResponder(), "（前提）入力欄にカーソルが入る")
        try await waitFor { !self.models.input.terminalChosen }
        let ctrlTab = Data("\u{1b}[9;5u".utf8)
        // 1つの場面で、3つの打鍵を1つずつ渡し、A へ増えた列を返す（Ctrl+Tab・Return・CTRL+a の順）
        func deliver() async -> (tab: Data, ret: Data, ctrlA: Data) {
            let target: UIResponder? = self.hardwareController()
            func one(_ key: FakeKey) async -> Data {
                let before = self.sentData(self.pcA)
                let press: Set<UIPress> = [FakeKeyPress(key: key)]
                target?.pressesBegan(press, with: nil)
                target?.pressesEnded(press, with: nil)
                await settle()
                return Data(self.sentData(self.pcA).dropFirst(before.count))
            }
            let tab = await one(fakeKey("\t", usage: .keyboardTab, modifiers: .control))
            let ret = await one(fakeKey("\r", usage: .keyboardReturnOrEnter))
            let ctrlA = await one(fakeKey("a", usage: .keyboardA, modifiers: .control))
            return (tab, ret, ctrlA)
        }
        func check(_ label: String, shown: Bool) async {
            let got = await deliver()
            if shown {
                XCTAssertEqual(got.tab, Data(), "\(label): 出ている間、Ctrl+Tab を PC へ送らない（届いた: \(got.tab.count) バイト）")
                XCTAssertEqual(got.ret, Data(), "\(label): 出ている間、Return を PC へ送らない")
                XCTAssertEqual(got.ctrlA, Data(), "\(label): 出ている間、CTRL+a を PC へ送らない")
            } else {
                XCTAssertEqual(got.tab, ctrlTab, "\(label): 何も出ていない時、Ctrl+Tab は ESC [ 9 ; 5 u の列がちょうど1回届く")
                XCTAssertEqual(got.ret, Data(), "\(label): 欄の Return は、ここでは PC へ届かない（欄の文が空なので、送るものが無い）")
                XCTAssertEqual(got.ctrlA, Data(), "\(label): 欄の CTRL+a は、待つ修飾が無ければ送らない")
            }
        }
        await check("何も出ていない", shown: false)
        app.openSettings()
        try await waitFor { self.window.rootViewController?.presentedViewController != nil }
        await check("設定", shown: true)
        app.closeSettings()
        try await waitFor { self.window.rootViewController?.presentedViewController == nil }
        app.setMachineListShown(true)
        try await waitFor { self.window.rootViewController?.presentedViewController != nil }
        await check("PC 名の一覧", shown: true)
        app.setMachineListShown(false)
        try await waitFor { self.window.rootViewController?.presentedViewController == nil }
        widthBox.width = .compact
        app.setDecisionsShown(true)
        try await waitFor { self.window.rootViewController?.presentedViewController != nil }
        await check("狭い幅のパネル", shown: true)
        app.setDecisionsShown(false)
        try await waitFor { self.window.rootViewController?.presentedViewController == nil }
        models.onAttachment?()
        try await waitFor { self.window.rootViewController?.presentedViewController != nil }
        await check("📎 の選択", shown: true)
    }

    // MARK: 次の番（開く・閉じる操作の直後の送る判断）

    /// 次の番を1回待つ（主スレッドの次の回し）。開く・閉じる操作の直後の、送る判断の値を見る
    private func nextTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    /// 外付けキーの部品へ q を1打渡し、A へ増えた 0x71 の数（待ってから数える）
    private func qFromController() async -> Int {
        let before = qCount(pcA)
        let press: Set<UIPress> = [FakeKeyPress(key: fakeKey("q", usage: .keyboardQ))]
        hardwareController()?.pressesBegan(press, with: nil)
        hardwareController()?.pressesEnded(press, with: nil)
        await settle()
        return qCount(pcA) - before
    }

    /// 開く・閉じる操作の次の番で、送る判断が正しく変わっている（値が1つ古いと、ここで落ちる）。
    /// 一覧・設定・狭い幅のパネルは、開いた次の番は送らず、閉じた次の番は送る。📎 は開いた次の番は送らない（閉じる入口は窓の外）
    func testNextTurnSendDecisionFollowsOpenAndClose() async throws {
        app.setMachineListShown(true)
        await nextTurn()
        let listOpen = await qFromController()
        app.setMachineListShown(false)
        await nextTurn()
        let listClosed = await qFromController()
        XCTAssertEqual(listOpen, 0, "一覧を開いた次の番は送らない（値: \(listOpen) 通）")
        XCTAssertEqual(listClosed, 1, "一覧を閉じた次の番は送る（値: \(listClosed) 通）")

        app.openSettings()
        await nextTurn()
        let settingsOpen = await qFromController()
        app.closeSettings()
        await nextTurn()
        let settingsClosed = await qFromController()
        XCTAssertEqual(settingsOpen, 0, "設定を開いた次の番は送らない（値: \(settingsOpen) 通）")
        XCTAssertEqual(settingsClosed, 1, "設定を閉じた次の番は送る（値: \(settingsClosed) 通）")

        widthBox.width = .compact
        app.setDecisionsShown(true)
        await nextTurn()
        let panelOpen = await qFromController()
        app.setDecisionsShown(false)
        await nextTurn()
        let panelClosed = await qFromController()
        XCTAssertEqual(panelOpen, 0, "狭い幅のパネルを開いた次の番は送らない（値: \(panelOpen) 通）")
        XCTAssertEqual(panelClosed, 1, "狭い幅のパネルを閉じた次の番は送る（値: \(panelClosed) 通）")

        models.onAttachment?()
        await nextTurn()
        let attachOpen = await qFromController()
        XCTAssertEqual(attachOpen, 0, "📎 の選択を開いた次の番は送らない（値: \(attachOpen) 通）")
    }

    // MARK: 欄の道（Return と、待つ CTRL の後の1字）

    /// 欄の道の試験2本の共通の手順: 欄の Return（onSubmit）と、CTRL を待たせた後の1字（onChange）は、何も出ていない時だけ送る。
    /// 場面ごとに、(1) 欄の文 q の Return（送る道は "q"）・(2) 空の欄の Return（0x0D）・(3) CTRL を待たせてから 1字 a（0x01）を渡す。
    /// 上に物が出ている間は3つとも 0 バイト。欄の文（q・a）と、待っている CTRL は残る（送らずに取っておく）。
    /// 外付けの Ctrl+a（部品へ渡す物）は別の道なので、testL15FieldKeysSendOnlyWhenNothingIsShown とは別に見る。
    private func fieldPathDelivery() throws -> (String, Bool) async -> Void {
        let field = try XCTUnwrap(findTextField(window))
        window.makeKey()
        XCTAssertTrue(field.becomeFirstResponder(), "（前提）入力欄にカーソルが入る")
        let ctrlKey = try XCTUnwrap(ExtraKeys.rows.flatMap { $0 }.first { $0.label == "CTRL" }
                                    ?? ExtraKeys.fixedRow.first { $0.label == "CTRL" })
        func toggleCtrl() {
            models.keys.touchDown(ctrlKey, y: 0)
            models.keys.touchUp()
        }
        /// 欄を空にする（打ったのと同じ経路で、欄の文を入れ替える）。上に物が出ている間に残した文字も、ここで消す
        func clearField() {
            field.text = ""
            field.sendActions(for: .editingChanged)
        }
        func deliver(_ label: String, shown: Bool) async {
            // 場面の前にそろえる: 欄を空に、待つ CTRL を外す
            clearField()
            if models.keys.pendingMods.contains(.ctrl) { toggleCtrl() }
            // (1) 欄に q を入れて Return（onSubmit）
            field.insertText("q")
            let before1 = sentData(pcA)
            field.sendActions(for: .editingDidEndOnExit)   // 欄の Return（onSubmit は、この UIKit の操作で動く。delegate の textFieldShouldReturn では動かない）
            await settle()
            let got1 = Data(sentData(pcA).dropFirst(before1.count))
            let text1 = models.input.text
            // (2) 空の欄の Return（onSubmit）
            clearField()
            let before2 = sentData(pcA)
            field.sendActions(for: .editingDidEndOnExit)
            await settle()
            let got2 = Data(sentData(pcA).dropFirst(before2.count))
            // (3) CTRL を待たせてから 1字 a（onChange）
            toggleCtrl()
            let before3 = sentData(pcA)
            field.insertText("a")
            await settle()
            let got3 = Data(sentData(pcA).dropFirst(before3.count))
            let ctrlLeft = models.keys.pendingMods.contains(.ctrl)
            let text3 = models.input.text
            if shown {
                XCTAssertEqual(got1, Data(), "\(label) (1): 出ている間、欄の Return で q を PC へ送らない（届いた: \(got1.count) バイト。host \(app.overlayHost)、ビューア \(models.viewer.hasContent)）")
                XCTAssertEqual(text1, "q", "\(label) (1): 出ている間、欄の文 q が残る（今の文: \(text1.debugDescription)）")
                XCTAssertEqual(got2, Data(), "\(label) (2): 出ている間、空の欄の Return で 0x0D を送らない（届いた: \(got2.count) バイト。host \(app.overlayHost)、ビューア \(models.viewer.hasContent)）")
                XCTAssertEqual(got3, Data(), "\(label) (3): 出ている間、CTRL の後の1字 a を PC へ送らない（届いた: \(got3.count) バイト）")
                XCTAssertEqual(text3, "a", "\(label) (3): 出ている間、1字は欄に残る（今の文: \(text3.debugDescription)）")
                XCTAssertTrue(ctrlLeft, "\(label) (3): 出ている間、待っている CTRL が残る")
            } else {
                XCTAssertEqual(got1, Data("q".utf8), "\(label) (1): 何も出ていない時、欄の文 q が PC へ届く")
                XCTAssertEqual(got2, Data([0x0D]), "\(label) (2): 何も出ていない時、空の欄の Return で 0x0D が届く")
                XCTAssertEqual(got3, Data([0x01]), "\(label) (3): 何も出ていない時、CTRL の後の1字が Ctrl+A（0x01）で届く")
                XCTAssertFalse(ctrlLeft, "\(label) (3): CTRL は1字で使われて外れる")
            }
        }
        return deliver
    }

    /// 欄の道（上の3つ）は、設定・PC 名の一覧・狭い幅のパネルが出ている間、送らない
    func testL15FieldPathsSendOnlyWhenNothingIsShown() async throws {
        let deliver = try fieldPathDelivery()
        // 何も出ていない（対照）
        await deliver("何も出ていない", false)
        // 設定
        app.openSettings()
        try await waitFor { self.hasMark("mark.settings.fontValue") }
        await deliver("設定", true)
        app.closeSettings()
        try await waitFor { !self.hasMark("mark.settings.fontValue") }
        // PC 名の一覧
        app.setMachineListShown(true)
        try await waitFor { self.hasMark("mark.screen.machines") }
        await deliver("PC 名の一覧", true)
        app.setMachineListShown(false)
        try await waitFor { !self.hasMark("mark.screen.machines") }
        // 狭い幅のパネル
        widthBox.width = .compact
        app.setDecisionsShown(true)
        try await waitFor { self.hasMark("mark.decisions.panel") }
        await deliver("狭い幅のパネル", true)
        app.setDecisionsShown(false)
        try await waitFor { !self.hasMark("mark.decisions.panel") }
    }

    /// 同じ3つの道を、残りの場面（ビューア・写真の選択・📎）で見る。1本では5秒を超えるので分けた
    func testL15FieldPathsStopUnderViewerAndPickers() async throws {
        let deliver = try fieldPathDelivery()
        await deliver("何も出ていない", false)   // 対照: この組でも、出ていない時は届く
        // ビューア（壊れた画像の文）
        try await openBrokenViewer()
        await deliver("ビューア", true)
        models.viewer.close()
        try await waitFor { !self.models.viewer.hasContent }
        // 写真の選択の画面（選ぶ画面が出ている）
        models.touch.onPickPhoto?()
        try await waitFor { self.pickerIsPresented() }
        await deliver("写真の選択の画面", true)
        window.rootViewController?.presentedViewController?.dismiss(animated: false)
        try await waitFor { !self.pickerIsPresented() }
        // 📎 の選択（閉じる入口が無いので、最後に出す）
        models.onAttachment?()
        try await waitFor { self.hasMark("mark.screen.attach") }
        await deliver("📎 の選択", true)
    }

    // MARK: 押し続けと、広い幅の写真

    /// 外付けキーを押したまま一覧を開き、偽の時計を進めても、くり返しが届かない（一覧が出ている間は止める）
    func testHeldHardwareKeyDoesNotRepeatWhileListOpens() async throws {
        let press: Set<UIPress> = [FakeKeyPress(key: fakeKey("q", usage: .keyboardQ))]
        hardwareController()?.pressesBegan(press, with: nil)
        await settle()
        XCTAssertEqual(qCount(pcA), 1, "（前提）押した時に1打届く")
        app.setMachineListShown(true)
        try await waitFor { self.hasMark("mark.screen.machines") }
        for _ in 0..<5 {
            world.clock.advance(by: .seconds(1))
            await settle()
        }
        XCTAssertEqual(qCount(pcA), 1, "一覧が出ている間は、押したままでもくり返さない（届いた数 \(qCount(pcA))）")
        hardwareController()?.pressesEnded(press, with: nil)
    }

    /// 広い幅のパネルで、回答に写真を付ける画面（選ぶ画面）が出ている間は、0x71 が届かない
    func testWidePanelPhotoAttachmentGetsNoQ() async throws {
        widthBox.width = .regular
        pcA.emit(.message(jmsg("snapshot", ["decisions": .array([decisionJSON("d0")])])))
        try await waitFor { self.app.store.items.count == 1 }
        app.setDecisionsShown(true)
        models.panel.open(id: app.store.items[0].id)
        let answerUp = await testMarkAppears("mark.decisions.answer", in: window)
        if answerUp == nil { XCTFail("（前提）回答の画面が出ている") }
        guard let detail = models.panel.detail else { throw FakeFailure() }
        detail.onPickPhoto?()
        try await assertNoQWhileShown("広い幅のパネルの写真の選択") {
            self.pickerIsPresented()
        }
    }

    /// 広い幅のパネルの回答の判断（テストの中の JSON。ScreenKeyRoutingTests と同じ形）
    private func decisionJSON(_ id: String) -> JSONValue {
        .object([
            "id": .string(id), "title": .string("題 \(id)"), "notify": .bool(true),
            "options": .array([.object(["id": .string("o1"), "label": .string("L1")])]),
            "allow_text": .bool(true), "multi_select": .bool(false), "media_items": .array([]),
            "location": .string("場所 \(id)"), "kind": .string("agent_prompt"),
            "locked": .bool(false), "offline_readonly": .bool(false),
        ])
    }

    /// 送った列の全バイト（列の形に依らない）
    private func sentData(_ link: FakeLink) -> Data {
        link.sent.filter { $0["type"]?.stringValue == "screen_input" }
            .reduce(into: Data()) { $0.append(Data(base64Encoded: $1["data"]?.stringValue ?? "") ?? Data()) }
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

    /// 窓に見えている確かめの目印（外した行は、隠れて残るので数えない）
    private func confirmShown() -> Bool {
        var stack: [UIView] = window.subviews
        while let view = stack.popLast() {
            if view.accessibilityIdentifier == "mark.screen.machines.confirm" {
                var cur: UIView? = view
                var visible = true
                while let c = cur, c !== window {
                    if c.isHidden || c.alpha < 0.01 { visible = false; break }
                    cur = c.superview
                }
                if visible { return true }
            }
            stack.append(contentsOf: view.subviews)
        }
        return false
    }

    /// 窓の中の UINavigationController（提示の鎖と、子の物を全部）
    private func allNavigationControllers(_ window: UIWindow) -> [UINavigationController] {
        var found: [UINavigationController] = []
        func walk(_ vc: UIViewController?) {
            guard let vc else { return }
            if let nav = vc as? UINavigationController { found.append(nav) }
            vc.children.forEach(walk)
            walk(vc.presentedViewController)
        }
        walk(window.rootViewController)
        return found
    }

    /// 端末は A・質問は B のとき、B の質問への回答は B にだけ届く（A へは 1通も送らない）
    func testAnswerOfPcBQuestionGoesOnlyToPcBWhileTerminalIsA() async throws {
        pcB.emit(.message(jmsg("snapshot", ["decisions": .array([decisionJSON("b1")])])))
        try await waitFor { self.app.store.items.count == 1 }
        models.panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(models.panel.detail)
        detail.toggle(option: "o1")
        detail.answer(voiceBusy: false)
        try await waitFor { self.pcB.sent.contains { $0["type"]?.stringValue == "answer" } }
        await settle()
        XCTAssertFalse(pcA.sent.contains { $0["type"]?.stringValue == "answer" }, "B の質問への回答が、端末の A へ届いた")
        XCTAssertTrue(pcB.sent.contains { $0["type"]?.stringValue == "answer" }, "B の質問への回答が、B へ届いていない")
    }

    /// 出ている ikesu の物の種類（"menu" か "dialog"）。種類の目印（mark.native.kind.<種類>）で読む
    private func nativeKind() -> String? {
        if hasMark("mark.native.kind.menu") { return "menu" }
        if hasMark("mark.native.kind.dialog") { return "dialog" }
        return nil
    }

    // MARK: 前に出ている物（外から開く入口の「前に出ている物」・番号 3 の残り）。本物の道で出す

    /// 条件が成り立つまで、最大3秒、20ms ごとに状態を見る（画面の出し入れは時間がかかる。決まった時間の sleep は使わない）
    private func untilTrue(_ cond: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(3)
        while !cond() {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    /// 窓に出ている写真の選ぶ画面（どの窓の鎖にあっても）
    private func presentedPickerViewController() -> PHPickerViewController? {
        everyResponder().first { $0 is PHPickerViewController } as? PHPickerViewController
    }

    /// E14（選ぶ画面）: 長押しから「写真を送る」を選んだ直後（メニューが閉じ切るまでの待ち）も、選ぶ画面が出ている間も、前に出ている物。
    /// 取り消す（写真の画面のキャンセル = 空の選び・デリゲートに返る）と、数えない
    func testE14_pickWaitAndPickerCountAsFrontBusyUntilCancelled() async throws {
        let cover = try mountForTest(Color.clear)
        defer { cover.isHidden = true }
        XCTAssertFalse(models.frontBusy, "（前提）何も出ていない時は、false")
        await startLongPressPhoto()
        XCTAssertTrue(models.frontBusy, "写真を送るを選んだ直後（待ち・メニューが閉じ切る前）は、前に出ている物")
        let shown = await untilTrue { self.pickerIsPresented() }
        XCTAssertTrue(shown, "（前提）写真の選ぶ画面が出た")
        XCTAssertTrue(models.frontBusy, "選ぶ画面が出ている間は、前に出ている物")
        XCTAssertTrue(FrontSurface.presenting(besides: cover), "窓にも出ている（FrontSurface が見つける）")
        let picker = try XCTUnwrap(presentedPickerViewController())
        picker.delegate?.picker(picker, didFinishPicking: [])   // 取り消す
        let gone = await untilTrue { !self.models.frontBusy }
        XCTAssertTrue(gone, "取り消したら、数えない")
        let surfaceGone = await untilTrue { !FrontSurface.presenting(besides: cover) }
        XCTAssertTrue(surfaceGone, "閉じ終わったら、窓にも出ていない")
    }

    /// E14（ビューアの知らせ・文だけ）: 開けなかった理由の文だけが出ている時も、前に出ている物。閉じると数えない
    func testE14_viewerNoticeTextCountsUntilClosed() async throws {
        try await openBrokenViewer()
        XCTAssertTrue(models.frontBusy, "開けなかった文が出ている間は、前に出ている物")
        models.viewer.close()
        let gone = await untilTrue { !self.models.frontBusy }
        XCTAssertTrue(gone, "閉じたら、数えない")
    }

    /// E15（全画面のビューア）: 本物の取得の道で画像を開くと、全画面のビューアが出る（前に出ている物）。
    /// 出した時・閉じる操作の直後（状態は閉じている）・閉じ終わった後（窓にも出ていない）の3点を見る
    func testE15_fullScreenViewerCountsUntilItIsClosed() async throws {
        let cover = try mountForTest(Color.clear)
        defer { cover.isHidden = true }
        try await openViewerImage(validPNG, name: "a.png", markToo: false)
        let opened = await untilTrue { if case .image? = self.models.viewer.presented { return true }; return false }
        XCTAssertTrue(opened, "（前提）画像が、ビューアとして開いた")
        XCTAssertTrue(models.frontBusy, "全画面のビューアが出ている間は、前に出ている物")
        let shown = await untilTrue { FrontSurface.presenting(besides: cover) }
        XCTAssertTrue(shown, "窓に全画面のビューアが出ている（FrontSurface が見つける）")
        models.viewer.close()   // 閉じる（ビューアの閉じるボタンと同じ入口）
        XCTAssertFalse(models.viewer.hasContent, "閉じる操作の直後は、ビューアの内容が無い")
        XCTAssertTrue(FrontSurface.presenting(besides: cover), "閉じかけの間も、窓に出ている（閉じ終わるまで前に出ている物）")
        app.requestDecisionsFromOutside()   // 閉じかけに来た外から開く要求は、一覧を出さない
        XCTAssertFalse(app.ui.showDecisions, "閉じかけの間の外から開く要求で、一覧は出ない")
        let gone = await untilTrue { !FrontSurface.presenting(besides: cover) && !self.models.frontBusy }
        XCTAssertTrue(gone, "閉じ終わったら、窓にも前に出ている物も無い")
    }

    /// E14（ペインの文字）: 長押し → 「ペインの文字をコピー」で、ペインの文字の画面が出ている間は前に出ている物。閉じると数えない
    func testE14_paneTextCountsUntilClosed() async throws {
        models.touch.longPress(col: 1, row: 1)
        _ = await testMarkAppears("mark.screen.shortSheet", in: window)
        models.touch.choose(.paneText)
        let paneUp = await testMarkAppears("mark.screen.paneText", in: window)
        XCTAssertNotNil(paneUp, "（前提）ペインの文字の中身が出ている")
        XCTAssertTrue(models.frontBusy, "ペインの文字が出ている間は、前に出ている物")
        models.touch.closePaneText()   // 閉じる（シートの閉じるボタンと同じ入口）
        let gone = await untilTrue { !self.models.frontBusy }
        XCTAssertTrue(gone, "閉じたら、数えない")
    }

    /// 目次が出る判断待ち（注意・選択肢・コメント。部品は8つ以上）。PC A から届く
    private func outlineDecision(_ id: String) -> JSONValue {
        .object([
            "id": .string(id), "title": .string("目次の質問 \(id)"), "notify": .bool(true),
            "options": .array([.object(["id": .string("o1"), "label": .string("L1")]),
                               .object(["id": .string("o2"), "label": .string("L2")])]),
            "allow_text": .bool(true), "multi_select": .bool(false), "media_items": .array([]),
            "location": .string("場所 \(id)"), "kind": .string("agent_prompt"),
            "locked": .bool(false), "offline_readonly": .bool(false),
            "permission_warning": .string("この操作は元に戻せません"),
            "details": .array((1...6).map { .object(["label": .string("項目 \($0)"), "value": .string("短い説明")]) }),
        ])
    }

    /// 目次の「コメント」のボタン（3つの状態）。押すと、目次の移動が1回だけ起きる（飛んだ数の差が1）。
    /// その後も、押しただけでは PC A・PC B のどちらへも入力の通は出ない。あわせて、その状態での「q」の行き先を見る
    private func checkOutlineButton(_ state: KeyState, _ label: String) async throws {
        pcA.emit(.message(jmsg("snapshot", ["decisions": .array([outlineDecision("k1")])])))
        try await waitFor { self.app.store.items.count == 1 }
        let field = try await prepare(state)
        app.setDecisionsShown(true)
        models.panel.open(id: app.store.items[0].id)
        let shown = await testElementAppears("decisions.outline.comment", in: window)
        XCTAssertNotNil(shown, "\(label): （前提）目次の「コメント」が出ている")
        let detail = try XCTUnwrap(models.panel.detail)
        let jumps0 = detail.outlineJumps
        let a0 = inputCount(pcA), b0 = inputCount(pcB)
        let pressed = await testPress("decisions.outline.comment", in: window)
        XCTAssertTrue(pressed, "\(label): 目次の「コメント」を押せる")
        let reached = await settle { detail.outlineJumps == jumps0 + 1 }   // 1回になったのを見て待つ
        XCTAssertTrue(reached, "\(label): 押したら、目次の移動が起きる")
        await settle()   // 遅れて起きる2回目の移動や、遅れて出る入力を見逃さないため、もう一度落ち着くまで待つ
        XCTAssertEqual(detail.outlineJumps - jumps0, 1, "\(label): 押した1回だけ、目次の移動が起きる")
        XCTAssertEqual(inputCount(pcA), a0, "\(label): 押した後も、PC A へ入力の通は増えない")
        XCTAssertEqual(inputCount(pcB), b0, "\(label): 押した後も、PC B へ入力の通は増えない")

        // その状態で「q」を1打: 端末を選んでいる → A へ1・B へ0／欄を編集中 → 欄に1文字・PC へ0／編集を終えた直後 → 両方0
        let qA = qCount(pcA), qB = qCount(pcB)
        switch state {
        case .terminalChosen:
            let target = pressQ()
            XCTAssertNotNil(target, "\(label): q を打つ相手がいる")
            await settle()
            XCTAssertEqual(qCount(pcA) - qA, 1, "\(label): 端末を選んだ後の q は、A へ1打")
            XCTAssertEqual(qCount(pcB) - qB, 0, "\(label): 端末を選んだ後の q は、B へは届かない")
        case .editing:
            let before = try XCTUnwrap(field).text ?? ""
            let target = pressQ()
            XCTAssertNotNil(target, "\(label): q を打つ相手がいる")
            await settle()
            XCTAssertEqual(try XCTUnwrap(field).text ?? "", before + "q", "\(label): 編集中の q は、欄に1文字入る")
            XCTAssertEqual(qCount(pcA) + qCount(pcB) - qA - qB, 0, "\(label): 編集中の q は、PC へ届かない")
        case .editingEnded:
            let target = pressQ()
            XCTAssertNotNil(target, "\(label): q を打つ相手がいる")
            await settle()
            XCTAssertEqual(qCount(pcA) + qCount(pcB) - qA - qB, 0, "\(label): 編集を終えた直後の q は、両方とも届かない")
        }
    }

    /// 目次のボタン: 端末を選んでいる
    func testOutlineButtonSendsNoInputWhileTerminalIsChosen() async throws {
        try await checkOutlineButton(.terminalChosen, "端末を選んだ")
    }

    /// 目次のボタン: 欄を編集中
    func testOutlineButtonSendsNoInputWhileEditing() async throws {
        try await checkOutlineButton(.editing, "欄を編集中")
    }

    /// 目次のボタン: 欄の編集を終えた直後
    func testOutlineButtonSendsNoInputRightAfterEditingEnded() async throws {
        try await checkOutlineButton(.editingEnded, "編集を終えた直後")
    }

    // MARK: 10分後（番号 7）の V6: 外付けのキーで、「10分後」は動かない

    /// V6: 端末を選んでいる・欄を編集している・欄を閉じた直後、の3つで、外付けの Space・Return・a を渡す（押したままは偽の時計で進める）。
    /// 前提として「10分後」が押せる（canRemind）ことを先に確かめる。押せる時は、押せば必ず予約の準備（prepare）が呼ばれるので、prepare が0回なら、ボタンは1回も押されていない
    func testV6RemindButtonGetsNoSpaceReturnOrAWhileTerminalOrEditing() async throws {
        widthBox.width = .regular   // 広い幅: 詳細は端末と並ぶ（欄の編集が、詳細の外で行える）
        pcA.emit(.message(jmsg("snapshot", ["decisions": .array([decisionJSON("d0")])])))
        try await waitFor { self.app.store.items.count == 1 }
        models.panel.bellTapped()   // 1件で詳細が直に開く
        let shown = await testMarkAppears("mark.decisions.remind", in: window)
        XCTAssertNotNil(shown, "（前提）詳細の「10分後」が窓に出ている")
        XCTAssertEqual(models.panel.detail?.canRemind, true, "（前提）「10分後」は押せる。押せば必ず prepare が呼ばれる状態")

        /// 外付けのキーを1打ずつ、今の持ち主へ渡す。欄にカーソルがあれば、文字は欄へ入れ、Return は欄の確定の道へ送る（UIKit の押下の道を欄へ渡すと、試験の中で転送が回り続けて落ちる）。
        /// 欄の外では、押したまま偽の時計を繰り返しの間隔ぶん進め、くり返しで届いた数を返す
        func pressOneByOne(_ keys: [(String, UIKeyboardHIDUsage)] = [(" ", .keyboardSpacebar), ("a", .keyboardA)]) async -> Int {
            var heldSent = 0
            for (chars, usage) in keys {
                if let field = firstResponder() as? UITextField {
                    if chars == "\r" { field.sendActions(for: .editingDidEndOnExit) } else { field.insertText(chars) }
                    await settle()
                } else {
                    let before = inputCount(pcA)
                    let target = firstResponder() ?? frontmost()
                    let press: Set<UIPress> = [FakeKeyPress(key: fakeKey(chars, usage: usage))]
                    target?.pressesBegan(press, with: nil)
                    await settle()
                    for _ in 0..<4 {   // 押したまま、くり返しの間隔（0.35秒の後の0.05秒ごと）を越えて進める
                        world.clock.advance(by: .seconds(KeyRepeat.delay))
                        await settle()
                    }
                    target?.pressesEnded(press, with: nil)
                    await settle()
                    heldSent += inputCount(pcA) - before
                }
            }
            return heldSent
        }
        /// 「10分後」が押された数（押せる時は、押すたびに予約の準備が呼ばれる）
        func remindPresses() -> Int { world.reminders.calls.filter { $0 == "prepare" }.count }

        // 1. 端末を選んでいる（setUp で選んだまま）。対照: 押したままのくり返しは PC へ届く（時計の進め方が効いている）
        let sent0 = inputCount(pcA)
        let held = await pressOneByOne()
        XCTAssertGreaterThanOrEqual(held, 2, "（対照）押したままのくり返しが PC へ2通以上届く（届いた数 \(held)）")
        XCTAssertGreaterThan(inputCount(pcA), sent0, "端末を選んでいる: 同じ打鍵は PC へ届く（キーの持ち主は画面）")
        XCTAssertEqual(remindPresses(), 0, "端末を選んでいる: 外付けのキーで「10分後」が押されない")

        // 2. 欄を編集している（カーソルが欄にある）
        let field = try XCTUnwrap(findTextField(window), "欄がある")
        window.makeKey()
        XCTAssertTrue(field.becomeFirstResponder(), "（前提）欄にカーソルが入る")
        try await waitFor { field.isFirstResponder }
        let sentEditing = inputCount(pcA)
        _ = await pressOneByOne([(" ", .keyboardSpacebar), ("a", .keyboardA)])   // 欄の文字
        XCTAssertTrue(field.text?.hasSuffix(" a") == true, "欄を編集している: 空白と a は欄の文字として入る（欄の文字 \(field.text ?? "nil")）")
        XCTAssertEqual(inputCount(pcA), sentEditing, "欄を編集している: 欄の打鍵は PC へ届かない")
        XCTAssertEqual(remindPresses(), 0, "欄を編集している: 外付けのキーで「10分後」が押されない")
        _ = await pressOneByOne([("\r", .keyboardReturnOrEnter)])   // 欄の Return は欄の確定の道。端末の入力欄の送信（PC へ行く）は、「10分後」へは行かない
        XCTAssertGreaterThan(inputCount(pcA), sentEditing, "欄を編集している: Return は端末の入力欄の送信として PC へ届く")
        XCTAssertEqual(remindPresses(), 0, "欄を編集している: Return でも「10分後」が押されない")

        // 3. 欄を閉じた直後（カーソルは無く、端末も選んでいない）
        XCTAssertTrue(field.resignFirstResponder(), "（前提）編集を終える")
        _ = await pressOneByOne()
        XCTAssertEqual(remindPresses(), 0, "欄を閉じた直後: 外付けのキーで「10分後」が押されない")
        XCTAssertFalse(app.reminders.asking, "（対照）どの時も、聞いている状態にならない")
    }
}
