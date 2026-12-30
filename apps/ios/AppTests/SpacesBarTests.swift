import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink
import IkesuProtocol

/// スペースの一覧（≡）が開いている間の、上の帯と下の段。本物の ScreenView を、狭い幅で窓に載せて見る。
/// 開いているかは PC から届く配置（ikesu-ui の panes）だけで決まるので、試験もその合図を届けて替える。
@MainActor final class SpacesBarTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var link: FakeLink!
    private var models: ScreenModels!

    override func tearDown() async throws {
        models = nil
        link = nil
        world = nil
        app = nil
    }

    /// 狭い幅の画面を載せて、PC の画面が開き、ふだんの配置（スマホ用の形）が届いた所まで進める
    private func mountOpened() async throws -> UIWindow {
        let (a, w) = startedApp()
        app = a
        world = w
        link = try await addOperableWithScreen(a, w, "a", terminal: FakeTerminal(w.rec), name: "自宅")
        models = ScreenModels(app: a)
        let m = models!
        let screen = ScreenView(app: a, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)
        let window = try mountForTest(screen.environment(\.horizontalSizeClass, .compact), category: .large)
        try await waitFor { self.link.sent.filter { $0["type"]?.stringValue == "screen_open" }.count >= 2 }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(2)])))
        try await waitFor { self.app.screen.screenId == 2 && self.app.ui.compactWidth }
        try await emitLayout(spaces: false)
        try await waitFor { self.app.screen.isPhoneLayout }
        return window
    }

    /// PC の配置の合図。spaces = 一覧が開いている（ペインは空になる）。大きさは、本物の PC と同じく、アプリが最後に知らせた物
    private func emitLayout(spaces: Bool) async throws {
        let size = try XCTUnwrap(link.sent.last { ["screen_open", "screen_resize"].contains($0["type"]?.stringValue) }, "前提: 大きさを知らせてある")
        let cols = try XCTUnwrap(size["cols"]?.intValue), rows = try XCTUnwrap(size["rows"]?.intValue)
        let panes = spaces ? "[]" : #"[{"id":1,"x":1,"y":3,"w":\#(cols - 2),"h":\#(rows - 4)}]"#
        let json = #"{"kind":"panes","cols":\#(cols),"rows":\#(rows),"panes":\#(panes),"spaces":\#(spaces),"space":"work"}"#
        let bytes = Data([0x1B]) + Data("]7767;ikesu-ui;".utf8) + Data(Data(json.utf8).base64EncodedString().utf8) + Data([0x07])
        link.emit(.message(jmsg("screen_data", ["screen": .int(2), "data": .string(bytes.base64EncodedString())])))
        try await waitFor { self.models.screen.spacesShown == spaces }
    }

    private func resizes() -> Int {
        link.sent.filter { $0["type"]?.stringValue == "screen_resize" }.count
    }

    /// 一覧の間は、題と2つのボタンに替わる。端末の広さと打ちかけの文字は変わらず、閉じると入力欄に戻る
    func testBarAndTrayChangeWhileTheListIsOpen() async throws {
        let window = try await mountOpened()
        defer { window.isHidden = true }
        models.input.text = "打ちかけ"
        let terminal = try XCTUnwrap(firstSubview(TerminalHostView.self, in: window), "前提: 実際の端末の部品がある")
        let field = await testElementAppears("screen.input", in: window)
        XCTAssertNotNil(field, "前提: 入力欄が出ている")
        window.layoutIfNeeded()
        let before = frameIn(terminal, window)
        let sentBefore = resizes()

        try await emitLayout(spaces: true)
        let title = await testMarkAppears("mark.screen.spaces.title", in: window)
        XCTAssertNotNil(title, "題が「<PC> のスペース」に替わる")
        let bar = await testMarkAppears("mark.screen.spaces.bar", in: window)
        XCTAssertNotNil(bar, "下の段が「PC」「設定」に替わる")
        XCTAssertNotNil(testElementNow("screen.menu", in: window), "≡（×）は残る")
        XCTAssertEqual(testElementNow("screen.menu", in: window)?.accessibilityLabel, "スペース一覧を閉じる")
        let hidden = await settle { testElementNow("screen.input", in: window) == nil && testElementNow("screen.machine", in: window) == nil }
        XCTAssertTrue(hidden, "入力欄と PC 名のボタンは、読み上げからも消える")
        for id in ["mark.screen.spaces.machines", "mark.screen.spaces.settings"] {
            let found = await testMarkAppears(id, in: window)
            let view = try XCTUnwrap(found, "\(id) が出る")
            let frame = frameIn(view, window)
            XCTAssertGreaterThanOrEqual(frame.height, leastTouch, "\(id) の高さが 44 より小さい: \(frame)")
            XCTAssertTrue(window.bounds.contains(frame), "\(id) が窓の外へ出ている: \(frame)")
        }
        window.layoutIfNeeded()
        XCTAssertEqual(frameIn(terminal, window), before, "端末の広さが変わっている（PC の画面の行数が替わる）")
        XCTAssertEqual(resizes(), sentBefore, "PC へ大きさを送り直している")

        try await emitLayout(spaces: false)
        let back = await testElementAppears("screen.input", in: window)
        XCTAssertNotNil(back, "閉じると、入力欄に戻る")
        let gone = await testMarkDisappears("mark.screen.spaces.bar", in: window)
        XCTAssertTrue(gone, "閉じると、2つのボタンは消える")
        XCTAssertEqual(models.input.text, "打ちかけ", "打ちかけの文字が消えた")
        XCTAssertEqual(frameIn(terminal, window), before)
    }

    /// 「PC」は PC の一覧、「設定」は設定を開く
    func testTheTwoButtonsOpenTheListAndTheSettings() async throws {
        let window = try await mountOpened()
        defer { window.isHidden = true }
        try await emitLayout(spaces: true)
        let machines = await testPress("screen.spaces.machines", in: window)
        XCTAssertTrue(machines, "「PC」を押せる")
        XCTAssertTrue(app.ui.showMachines)
        XCTAssertFalse(app.ui.addingMachine, "開くのは一覧")
        let list = await testMarkAppears("mark.screen.machines", in: window)
        XCTAssertNotNil(list, "PC の一覧のシートが出る")
        app.setMachineListShown(false)
        let closed = await settle { firstPresented(window) == nil }
        XCTAssertTrue(closed, "前提: 一覧のシートが閉じ切った")
        let settings = await testPress("screen.spaces.settings", in: window)
        XCTAssertTrue(settings, "「設定」を押せる")
        XCTAssertTrue(app.ui.showSettings)
    }

    /// 端末への声が動いている間は、🎤 で止められるように、入力欄のまま。止まると替わる
    func testTheInputStaysWhileTheVoiceIsRunning() async throws {
        let window = try await mountOpened()
        defer { window.isHidden = true }
        models.voice.startForScreen(restoreToInputLine: { _ in })
        let recording = await settle { self.models.voice.state == .recording }
        XCTAssertTrue(recording, "前提: 録音が始まった")
        try await emitLayout(spaces: true)
        let absent = await testMarkStaysAbsent("mark.screen.spaces.bar", for: .milliseconds(300), in: window)
        XCTAssertTrue(absent, "声の間は、入力欄を隠さない")
        XCTAssertNotNil(testElementNow("screen.voice", in: window), "🎤 が押せる所にある")
        models.voice.cancel()
        let bar = await testMarkAppears("mark.screen.spaces.bar", in: window)
        XCTAssertNotNil(bar, "声が終わると、2つのボタンに替わる")
    }

    /// キーボードを出したまま一覧が開いた時: キーボードは閉じ、押しているキーは終わる。隠れた入力欄には、どの道からもカーソルが戻らない。
    /// 外付けキーの行き先は、入力欄のまま（端末を選んだ扱いにすると、一覧を閉じた後に打つ下書きの続きが、直に PC へ届く）
    func testOpeningTheListEndsTheKeyboardAndTheHeldKey() async throws {
        let window = try await mountOpened()
        defer { window.isHidden = true }
        window.makeKey()
        let found = await testElementAppears("screen.input", in: window)
        XCTAssertNotNil(found, "前提: 入力欄が出ている")
        let field = try XCTUnwrap(textField(window))
        XCTAssertTrue(field.becomeFirstResponder(), "前提: カーソルが入る")
        try await waitFor { !self.models.input.terminalChosen }
        models.input.text = "打ちかけ"
        let esc = try XCTUnwrap((ExtraKeys.rows.flatMap { $0 } + ExtraKeys.fixedRow).first { $0.label == "ESC" }, "前提: ESC がある")
        let press = models.keys.touchDown(esc, y: 0)
        models.keys.touchMoved(y: -40, press: press)
        XCTAssertNotNil(models.keys.bubble, "前提: ESC を押し上げて、吹き出しが出ている")
        let sentBefore = inputs()

        try await emitLayout(spaces: true)
        let closed = await settle { !field.isFirstResponder && !field.isEnabled }
        XCTAssertTrue(closed, "キーボードが閉じ、隠れた入力欄は無効になる")
        XCTAssertNil(models.keys.bubble, "押しているキーは終わる")
        models.keys.touchUp(press: press)
        XCTAssertFalse(models.input.terminalChosen, "外付けキーの行き先は、端末に替わらない")
        models.touch.onShowKeyboard?()
        try await Task.sleep(for: .milliseconds(300))   // 入るなら、この間に入る
        XCTAssertFalse(field.isFirstResponder, "一覧の間は、隠れた入力欄にカーソルが入らない")
        XCTAssertEqual(inputs(), sentBefore, "何も PC へ送らない")

        try await emitLayout(spaces: false)
        let enabled = await settle { field.isEnabled }
        XCTAssertTrue(enabled, "閉じると、入力欄を使える")
        XCTAssertEqual(models.input.text, "打ちかけ")
        XCTAssertFalse(models.input.terminalChosen, "閉じた後の外付けキーは、下書きの続きになる")
        models.touch.onShowKeyboard?()
        let focused = await settle { field.isFirstResponder }
        XCTAssertTrue(focused, "閉じた後は、キーボードを出せる")
    }

    /// 日本語の変換の途中（未確定の文字がある）で一覧が開いた時: 未確定の文字は確定して残り、欄とモデルの文字がそろう。PC へは送らない
    func testOpeningTheListWhileComposingKeepsTheText() async throws {
        let window = try await mountOpened()
        defer { window.isHidden = true }
        window.makeKey()
        let found = await testElementAppears("screen.input", in: window)
        XCTAssertNotNil(found, "前提: 入力欄が出ている")
        let field = try XCTUnwrap(textField(window))
        XCTAssertTrue(field.becomeFirstResponder(), "前提: カーソルが入る")
        field.insertText("前")
        field.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0))
        XCTAssertNotNil(field.markedTextRange, "前提: 変換中")
        try await waitFor { self.models.input.text == "前か" && self.models.input.composing }
        let sentBefore = inputs()

        try await emitLayout(spaces: true)
        let ended = await settle { !field.isEnabled && field.markedTextRange == nil && !self.models.input.composing }
        XCTAssertTrue(ended, "変換が終わり、欄は無効になる")
        try await emitLayout(spaces: false)
        let enabled = await settle { field.isEnabled }
        XCTAssertTrue(enabled, "閉じると、入力欄を使える")
        XCTAssertEqual(field.text, "前か", "打ちかけの文字が残る")
        XCTAssertEqual(models.input.text, "前か", "欄とモデルの文字がそろう")
        XCTAssertTrue(field.becomeFirstResponder(), "もう一度カーソルが入る")
        field.insertText("後")
        let joined = await settle { self.models.input.text == "前か後" }
        XCTAssertTrue(joined, "続きは末尾に足され、前の文字を置き換えない: \(models.input.text)")
        XCTAssertEqual(inputs(), sentBefore, "何も PC へ送らない")
    }

    private func inputs() -> Int { link.sent.filter { $0["type"]?.stringValue == "screen_input" }.count }

    private func textField(_ view: UIView) -> UITextField? {
        if let field = view as? UITextField { return field }
        return view.subviews.lazy.compactMap { self.textField($0) }.first
    }

    private func firstPresented(_ window: UIWindow) -> UIViewController? { window.rootViewController?.presentedViewController }
}
