import XCTest
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuProtocol

/// 外付けキーボードの部品（HardwareKeyController）の試験。偽の接続の「画面の開いた PC」を1台と、2つの欄を窓に載せ、送った通と第一応答者を見る。
/// 「待つ」は、次の回の見直しが済むまでの短い待ち（settle）か、状態が成り立つまでの待ち（waitFor）。決まった時間の sleep は使わない。
@MainActor final class HardwareKeyControllerTests: XCTestCase {
    /// モデルは AppModel を弱く持つ。試験の間ずっと、ここで強く持つ
    private var app: AppModel!
    private var world: World!
    private var link: FakeLink!
    private var keys: ExtraKeysModel!
    private var input: InputLineModel!
    private var window: UIWindow!
    private var fieldA: UITextField!
    private var fieldB: UITextField!
    private var controller: HardwareKeyController!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        link = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec))
        keys = ExtraKeysModel(app: app)
        input = InputLineModel(app: app, keys: keys)

        window = UIWindow(windowScene: try testWindowScene())
        let root = UIViewController()
        fieldA = UITextField(frame: CGRect(x: 10, y: 10, width: 200, height: 30))
        fieldB = UITextField(frame: CGRect(x: 10, y: 50, width: 200, height: 30))
        root.view.addSubview(fieldA)
        root.view.addSubview(fieldB)
        window.rootViewController = root
        window.isHidden = false
        attachController(to: root)
        controller.update(screenOperable: true, presenting: false)
        await settle()
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        controller = nil
        keys = nil
        input = nil
        link = nil
        world = nil
        app = nil
    }

    /// 部品を、窓の中の子の画面として載せる（作り直しの試験では、これをもう一度呼ぶ）
    private func attachController(to root: UIViewController) {
        let c = HardwareKeyController()
        c.input = input
        root.addChild(c)
        root.view.addSubview(c.view)
        c.didMove(toParent: root)
        controller = c
    }

    /// 偽の接続で送られた、screen_input の通の数
    private func sentInputs() -> Int {
        link.sent.filter { $0["type"]?.stringValue == "screen_input" }.count
    }

    /// 1打（押して、離す）。送るかどうかは、部品が pressesBegan で決める
    private func tap(_ key: FakeKey) {
        let press = FakeKeyPress(key: key)
        let set: Set<UIPress> = [press]
        controller.pressesBegan(set, with: nil)
        controller.pressesEnded(set, with: nil)
    }

    private func keyA() -> FakeKey { fakeKey("a", usage: .keyboardA) }

    /// 最後に送った screen_input の中身（バイト）
    private func lastInputBytes() -> Data? {
        let inputs = link.sent.compactMap { m -> Data? in
            guard m["type"]?.stringValue == "screen_input", let s = m["data"]?.stringValue else { return nil }
            return Data(base64Encoded: s)
        }
        return inputs.last
    }

    // MARK: 第一応答者と、送るかどうか

    /// (1) 操作できて何も出ていない → 待たずに送る（式はその場で決まる）。待つと、第一応答者になり、端末を選んでいる
    func testOperableAndNothingShownSendsAtOnce() async throws {
        controller.update(screenOperable: true, presenting: false)
        let set: Set<UIPress> = [FakeKeyPress(key: keyA())]
        controller.pressesBegan(set, with: nil)
        XCTAssertEqual(sentInputs(), 1, "待たずに、1通送る")
        await settle()
        XCTAssertTrue(controller.isFirstResponder, "待つと、この部品が第一応答者になる")
        XCTAssertTrue(input.terminalChosen)
    }

    /// (2) 欄 a が編集中 → 端末を選んでいない・取れない・送らない。同じ値の update では、a が第一応答者のまま
    func testEditingFieldTakesAwayTerminalAndSendsNothing() async throws {
        fieldA.becomeFirstResponder()
        try await waitFor { !self.input.terminalChosen }
        XCTAssertFalse(controller.canBecomeFirstResponder)
        tap(keyA())
        XCTAssertEqual(sentInputs(), 0, "欄が編集中は、端末へ送らない")
        controller.update(screenOperable: true, presenting: false)
        await settle()
        XCTAssertTrue(fieldA.isFirstResponder, "同じ値の update では、欄の編集を奪わない")
        controller.update(screenOperable: false, presenting: false)
        await settle()
        controller.update(screenOperable: true, presenting: false)
        await settle()
        XCTAssertTrue(fieldA.isFirstResponder, "式が変わって見直しても、欄が編集中なら奪わない")
        XCTAssertFalse(controller.isFirstResponder)
    }

    /// (3) 欄 a から欄 b へ移す → b が第一応答者のまま。この部品は取らない
    func testMovingFromFieldToFieldKeepsFieldFocus() async throws {
        fieldA.becomeFirstResponder()
        try await waitFor { !self.input.terminalChosen }
        fieldB.becomeFirstResponder()
        await settle()
        XCTAssertTrue(fieldB.isFirstResponder)
        XCTAssertFalse(controller.isFirstResponder, "欄から欄へ移っても、この部品は取らない")
    }

    /// (4) 欄 b を離す → 待っても、この部品は第一応答者にならず、端末を選んでいない（式は見直しの後も偽）
    func testResigningFieldDoesNotTakeTerminal() async throws {
        fieldB.becomeFirstResponder()
        try await waitFor { !self.input.terminalChosen }
        fieldB.resignFirstResponder()
        await settle()
        XCTAssertFalse(controller.isFirstResponder, "離しても、この部品は取らない")
        XCTAssertFalse(input.terminalChosen, "端末へ戻るのは、端末を押すか、キーボードを閉じた時だけ")
    }

    /// (5) 欄 a が編集中 → takeKeys() → すぐこの部品が第一応答者になり、端末を選んでいる
    func testTakeKeysTakesFocusAtOnce() async throws {
        fieldA.becomeFirstResponder()
        try await waitFor { !self.input.terminalChosen }
        controller.takeKeys()
        XCTAssertTrue(controller.isFirstResponder, "takeKeys は、すぐ取る")
        XCTAssertTrue(input.terminalChosen)
    }

    /// (6) 欄 a が編集中 → takeKeys() → この部品が第一応答者で、a は第一応答者でない（欄の編集は終わる）
    func testTakeKeysEndsFieldEditing() async throws {
        fieldA.becomeFirstResponder()
        try await waitFor { !self.input.terminalChosen }
        controller.takeKeys()
        XCTAssertTrue(controller.isFirstResponder)
        XCTAssertFalse(fieldA.isFirstResponder, "欄の編集をやめさせる")
    }

    /// (7) 何か出ている（presenting）→ 待たずに止まる（その場で送らない）。待つと、第一応答者でない
    func testPresentingStopsSendingAtOnce() async throws {
        controller.update(screenOperable: true, presenting: true)
        let set: Set<UIPress> = [FakeKeyPress(key: keyA())]
        controller.pressesBegan(set, with: nil)
        XCTAssertEqual(sentInputs(), 0, "出ている間は、待たずに止まる")
        await settle()
        XCTAssertFalse(controller.isFirstResponder)
    }

    /// (8) 上に何か出ている間に始まった欄の編集も、同じ。欄を窓から外しても、出ている間は、取らずに 0 通。出なくなったら、takeKeys で 1 通
    func testFieldEditingWhilePresentingIsNotTaken() async throws {
        controller.update(screenOperable: true, presenting: true)
        fieldA.becomeFirstResponder()
        try await waitFor { !self.input.terminalChosen }
        fieldA.removeFromSuperview()
        controller.update(screenOperable: true, presenting: false)
        await settle()
        XCTAssertFalse(controller.isFirstResponder, "出なくなっても、この部品は勝手に取らない")
        tap(keyA())
        XCTAssertEqual(sentInputs(), 0)
        controller.takeKeys()
        tap(keyA())
        XCTAssertEqual(sentInputs(), 1)
    }

    /// (9) 欄が編集中 → 操作できなくなる → 欄を外す → 操作できるように戻る。待つと取らず、0 通。takeKeys で 1 通
    func testFieldEditingWhileInoperableIsNotTakenAfterReturn() async throws {
        fieldA.becomeFirstResponder()
        try await waitFor { !self.input.terminalChosen }
        controller.update(screenOperable: false, presenting: false)
        fieldA.removeFromSuperview()
        controller.update(screenOperable: true, presenting: false)
        await settle()
        XCTAssertFalse(controller.isFirstResponder)
        tap(keyA())
        XCTAssertEqual(sentInputs(), 0)
        controller.takeKeys()
        tap(keyA())
        XCTAssertEqual(sentInputs(), 1)
    }

    /// (10) 送れない間の takeKeys: 欄の編集は終わり（a は第一応答者でない）、端末を選んだ状態になり、0 通。操作できるようになると 1 通
    func testTakeKeysWhileInoperableEndsEditingAndSendsNothing() async throws {
        fieldA.becomeFirstResponder()
        try await waitFor { !self.input.terminalChosen }
        XCTAssertTrue(fieldA.isFirstResponder, "前提: 欄が編集中")
        controller.update(screenOperable: false, presenting: false)
        controller.takeKeys()
        XCTAssertFalse(fieldA.isFirstResponder, "送れない間の takeKeys も、欄の編集を終わらせる")
        XCTAssertTrue(input.terminalChosen)
        tap(keyA())
        XCTAssertEqual(sentInputs(), 0)
        controller.update(screenOperable: true, presenting: false)
        tap(keyA())
        XCTAssertEqual(sentInputs(), 1)
    }

    // MARK: 押し続け

    /// (11) 押し続け: 離すと、時計を進めても増えない。式が偽になる（出る・欄の編集が始まる）と、押したままでも止まる
    func testHoldStopsWhenReleasedAndWhenSendingStops() async throws {
        let set: Set<UIPress> = [FakeKeyPress(key: keyA())]
        controller.pressesBegan(set, with: nil)
        XCTAssertEqual(sentInputs(), 1)
        controller.pressesEnded(set, with: nil)
        world.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertEqual(sentInputs(), 1, "離した後は、時計を進めても増えない")

        controller.pressesBegan(set, with: nil)
        XCTAssertEqual(sentInputs(), 2)
        controller.update(screenOperable: true, presenting: true)
        world.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertEqual(sentInputs(), 2, "出ると、押したままでも止まる")
        controller.pressesEnded(set, with: nil)
    }

    /// (12) 文字の無い修飾キーだけ → 送らない（HardwareKeyMap が nil を返すキーは、部品が super へ渡す）
    func testModifierOnlyKeyIsNotSent() async throws {
        controller.update(screenOperable: true, presenting: false)
        tap(fakeKey("", usage: .keyboardLeftShift, modifiers: .shift))
        XCTAssertEqual(sentInputs(), 0)
    }

    /// (13) 部品を作り直しても、端末を選んでいる状態は残る。欄の編集が始まったままの部品を作り直すと、取らず、0 通。takeKeys で 1 通
    func testRebuiltControllerKeepsTerminalChoice() async throws {
        fieldA.becomeFirstResponder()
        try await waitFor { !self.input.terminalChosen }
        controller.removeFromParent()
        controller.view.removeFromSuperview()
        let root = window.rootViewController!
        attachController(to: root)
        controller.update(screenOperable: true, presenting: false)
        await settle()
        XCTAssertFalse(controller.isFirstResponder, "作り直した部品は、欄が編集中なら取らない")
        tap(keyA())
        XCTAssertEqual(sentInputs(), 0)
        controller.takeKeys()
        tap(keyA())
        XCTAssertEqual(sentInputs(), 1)
    }

    /// 押し続けている間に、欄の編集が始まると、押したままでも止まる（時計を進めても増えない）
    func testHoldStopsWhenFieldEditingBegins() async throws {
        let set: Set<UIPress> = [FakeKeyPress(key: keyA())]
        controller.pressesBegan(set, with: nil)
        XCTAssertEqual(sentInputs(), 1)
        fieldA.becomeFirstResponder()
        try await waitFor { !self.input.terminalChosen }
        world.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertEqual(sentInputs(), 1, "欄の編集が始まると、押し続けは止まる")
        controller.pressesEnded(set, with: nil)
    }

    /// 修飾キーの対応: Ctrl+a は 0x01 の1バイト。Shift+a は、文字の A（Shift を付けない）
    func testCtrlAndShiftMapToKeyBytes() async throws {
        tap(fakeKey("a", usage: .keyboardA, modifiers: .control))
        XCTAssertEqual(lastInputBytes(), Data([0x01]), "Ctrl+a は 0x01")
        tap(fakeKey("A", usage: .keyboardA, modifiers: .shift))
        XCTAssertEqual(lastInputBytes(), Data("A".utf8), "Shift+a は、文字の A")
        XCTAssertEqual(sentInputs(), 2)
    }

    /// 式が変わると、見直しが1回行われる: 取っていた部品は、操作できなくなると手を離し、戻ると取り直す
    func testUpdateReviewsFirstResponderWhenSendingChanges() async throws {
        controller.update(screenOperable: true, presenting: false)
        await settle()
        XCTAssertTrue(controller.isFirstResponder, "前提: 操作できて、端末を選んでいる")
        controller.update(screenOperable: false, presenting: false)
        await settle()
        XCTAssertFalse(controller.isFirstResponder, "式が偽になったら、手を離す")
        controller.update(screenOperable: true, presenting: false)
        await settle()
        XCTAssertTrue(controller.isFirstResponder, "式が真に戻ったら、取り直す")
    }

    /// SwiftUI に置いた部品（HardwareKeyHost）は、載せた時に、式が真なら端末を取る（実際の置き方と同じ）
    func testHostedControllerTakesTerminalWhenMounted() async throws {
        controller.removeFromParent()
        controller.view.removeFromSuperview()
        controller = nil
        let box = HardwareKeyBox()
        let hosted = try mountForTest(HardwareKeyHost(box: box, input: input, screenOperable: true, presenting: false))
        // SwiftUI が部品を作って窓に載せ、取るまで、状態を見て待つ（上限は2秒）
        let deadline = ContinuousClock.now + .seconds(2)
        while !(box.controller?.isFirstResponder ?? false), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        let hostedController = try XCTUnwrap(box.controller, "SwiftUI が部品を作った")
        XCTAssertTrue(hostedController.isFirstResponder, "載せた部品は、式が真なら端末を取る")
        XCTAssertTrue(input.terminalChosen)
        hosted.isHidden = true
    }

    /// 画面が開いていない間（開く前・閉じた後）は、部品が端末を取らない。開いたら取る。送り先の判定（ScreenModel.screenOperable）を、そのまま部品に渡す
    func testControllerTakesTerminalOnlyWhileScreenIsOpen() async throws {
        let (app2, w2) = startedApp()
        let link2 = try await addOperable(app2, w2, machineOf("b"))
        let screen = ScreenModel(app: app2)
        let part = HardwareKeyController()
        part.input = InputLineModel(app: app2, keys: ExtraKeysModel(app: app2))
        part.update(screenOperable: screen.screenOperable, presenting: false)
        XCTAssertNil(app2.screen.screenId, "前提: 開く前は、画面の番号が無い")
        XCTAssertFalse(part.canBecomeFirstResponder, "開く前は、端末を取らない")

        let term = WidthTerminal()
        app2.attachTerminal(term)
        term.onSize?(80, 24)
        try await waitFor { link2.sent.contains { $0["type"]?.stringValue == "screen_open" } }
        link2.emit(.message(jmsg("screen_opened", ["screen": .int(1), "terminal_reply": .bool(false)])))
        try await waitFor { app2.screen.screenId == 1 }
        part.update(screenOperable: screen.screenOperable, presenting: false)
        XCTAssertTrue(part.canBecomeFirstResponder, "開いたら、端末を取る")

        link2.emit(.message(jmsg("screen_closed", ["screen": .int(1)])))
        try await waitFor { app2.screen.screenId == nil }
        part.update(screenOperable: screen.screenOperable, presenting: false)
        XCTAssertFalse(part.canBecomeFirstResponder, "閉じた後は、端末を取らない")
        withExtendedLifetime(term) {}
    }
}
