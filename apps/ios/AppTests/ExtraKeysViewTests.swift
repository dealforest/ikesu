import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures

/// 追加のキーの段（ExtraKeysView・ExtraKeyButton・InputLineView）の試験。窓に載せ、押しの番号つきの口と、待っている修飾キーの見た目・読み上げ、下の1行の並びと無効を見る。
/// 指の動きそのもの（DragGesture の中断・画面から外れた時の後始末）は、ここでは作れないので、UI の試験（組み立ての後）で確かめる。
@MainActor final class ExtraKeysViewTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var link: FakeLink!
    private var keys: ExtraKeysModel!

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        link = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec))
        keys = ExtraKeysModel(app: app)
    }

    override func tearDown() async throws {
        keys = nil
        link = nil
        world = nil
        app = nil
    }

    private func key(_ label: String) -> ExtraKey {
        ExtraKeys.rows.flatMap { $0 }.first { $0.label == label } ?? ExtraKeys.fixedRow.first { $0.label == label }!
    }

    /// 偽の接続で送られた、screen_input の通の数
    private func sentInputs() -> Int {
        link.sent.filter { $0["type"]?.stringValue == "screen_input" }.count
    }

    /// 窓の画面を、画像（PNG）にする
    private func snapshot(_ window: UIWindow) -> Data {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        return image.pngData() ?? Data()
    }

    /// 待っている修飾キー（CTRL）を、1回押して付ける（押して離す。修飾キーは離した時に付け外しする）
    private func tapCtrl() {
        let number = keys.touchDown(key("CTRL"), y: 0)
        keys.touchUp(press: number)
    }

    /// 押している1回を、番号で止める: 止めた後は、時計を進めても増えない。止めていなければ増える
    func testCancelWithPressNumberStopsRepeatingKey() async throws {
        keys.open = true
        let window = try mountForTest(ExtraKeysView(keys: keys))
        XCTAssertNotNil(window, "段を窓に載せた")
        let bksp = key("BKSP")
        let press = keys.touchDown(bksp, y: 0)
        XCTAssertEqual(sentInputs(), 1, "押した時に1打")
        world.clock.advance(by: .seconds(1))
        await settle()
        let whileHeld = sentInputs()
        XCTAssertGreaterThan(whileHeld, 1, "押している間は、くり返す（止めない場合の対照）")

        keys.touchCancelled(press: press)
        world.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertEqual(sentInputs(), whileHeld, "中断の知らせ（番号つき）で、くり返しは止まる")
    }

    /// 押している途中でキーが画面から外れたら、画面の側が止める（試験は、モデルの止める口を呼ばない）
    func testKeyRemovedWhileHeldStopsRepeating() async throws {
        let bksp = key("BKSP")
        let press = HeldKey()
        let shown = ShownFlag()
        let window = try mountForTest(RemovableKey(shown: shown, key: bksp, keys: keys, press: press))
        let mark = await testMarkAppears("mark.test.key", in: window)
        XCTAssertNotNil(mark, "前提: キーが画面に出ている")
        press.moved(bksp, keys, startY: 0, y: 0)
        world.clock.advance(by: .seconds(1))
        await settle()
        let whileHeld = sentInputs()
        XCTAssertGreaterThan(whileHeld, 1, "押している間は、くり返す")

        shown.value = false
        let gone = await testMarkDisappears("mark.test.key", in: window)
        XCTAssertTrue(gone, "前提: キーが画面から外れた")
        let atRemoval = sentInputs()
        world.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertEqual(sentInputs(), atRemoval, "外れた後は、送らない")
    }

    /// 入力欄から PC へ送る Tab は、Ctrl だけを付けた物
    func testOnlyControlTabIsForwardedFromTheInputField() {
        XCTAssertTrue(ForwardedTab.accepts(.control))
        XCTAssertTrue(ForwardedTab.accepts([.control, .capsLock]))
        for modifiers: EventModifiers in [[], .shift, .option, .command, [.control, .shift], [.control, .option], [.control, .command]] {
            XCTAssertFalse(ForwardedTab.accepts(modifiers), "\(modifiers)")
        }
    }

    /// 待っている修飾キー（CTRL）は、付けた後で見た目が変わる（背景が変わる）。付けていない時と違う画像になる
    func testPendingModifierChangesKeyLook() async throws {
        keys.open = true
        let window = try mountForTest(ExtraKeysView(keys: keys))
        await settle()
        let before = snapshot(window)
        XCTAssertFalse(keys.pendingMods.contains(.ctrl), "前提: CTRL は待っていない")
        tapCtrl()
        XCTAssertTrue(keys.pendingMods.contains(.ctrl), "前提: CTRL が待っている")
        var changed = false
        let deadline = ContinuousClock.now + .seconds(2)
        while !changed, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
            changed = snapshot(window) != before
        }
        XCTAssertTrue(changed, "待っている CTRL は、キーの見た目が変わる")
    }

    /// 下の1行の並び: 入力欄は ESC の右・🎤（組み立ての中身）の左。入力欄が無効なら、欄も ⏎ も無効
    func testInputLineOrderAndEnabledState() async throws {
        let window = try mountForTest(InputLineHost(input: InputLineModel(app: app, keys: keys), keys: keys, enabled: false).frame(width: 390))
        let voiceFound = await testMarkAppears("mark.test.voice", in: window)
        let voice = try XCTUnwrap(voiceFound, "🎤 の場所が見つかる")
        let field = try XCTUnwrap(findTextField(placeholder: "打つ", in: window), "入力欄が見つかる")
        XCTAssertFalse(field.isEnabled, "enabled が false なら、入力欄は無効")
        let fieldFrame = field.convert(field.bounds, to: nil)
        let voiceFrame = voice.convert(voice.bounds, to: nil)
        XCTAssertLessThanOrEqual(fieldFrame.maxX, voiceFrame.minX, "入力欄は🎤の左")
        XCTAssertEqual(fieldFrame.midY.rounded(), voiceFrame.midY.rounded(), accuracy: 2, "同じ行に並ぶ")
    }

    /// 幅 390 の行で、入力欄は半分より広い（ESC は決まった幅。ESC が入力欄と半分ずつになると、入力欄は半分以下になる）
    func testEscapeHasFixedWidthSoInputFieldIsWide() async throws {
        let window = try mountForTest(InputLineHost(input: InputLineModel(app: app, keys: keys), keys: keys, enabled: true).frame(width: 390))
        let voiceFound = await testMarkAppears("mark.test.voice", in: window)
        _ = try XCTUnwrap(voiceFound, "行が窓に載った")
        let field = try XCTUnwrap(findTextField(placeholder: "打つ", in: window), "入力欄が見つかる")
        let width = field.convert(field.bounds, to: nil).width
        XCTAssertGreaterThan(width, 390 / 2, "入力欄は、幅 390 の半分より広い")
    }

    private func findTextField(placeholder: String, in window: UIWindow) -> UITextField? {
        var stack: [UIView] = window.subviews
        while let view = stack.popLast() {
            if let field = view as? UITextField, field.placeholder == placeholder { return field }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }
}

@MainActor @Observable private final class ShownFlag { var value = true }

/// キー1つを、出したり外したりする形
private struct RemovableKey: View {
    let shown: ShownFlag
    let key: ExtraKey
    let keys: ExtraKeysModel
    let press: HeldKey

    var body: some View {
        if shown.value {
            ExtraKeyButton(key: key, keys: keys, identifier: nil, press: press)
                .background(TestMark(id: "mark.test.key"))
        }
    }
}

/// 下の1行を窓に載せる形。入力欄の @FocusState は、ここが持つ（ScreenView と同じ置き方）
private struct InputLineHost: View {
    @Bindable var input: InputLineModel
    let keys: ExtraKeysModel
    let enabled: Bool
    @FocusState private var focused: Bool

    init(input: InputLineModel, keys: ExtraKeysModel, enabled: Bool) {
        _input = Bindable(wrappedValue: input)
        self.keys = keys
        self.enabled = enabled
    }

    var body: some View {
        InputLineView(input: input, keys: keys, placeholder: "打つ", enabled: enabled, focus: $focused) {
            Text("音声").background(TestMark(id: "mark.test.voice"))
        }
    }
}
