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

    /// どの画面の幅・どの文字の大きさでも、キーの名前は、縮めれば1つの幅に入る（「CT…」のように欠けない）
    func testKeyNamesFitAtEveryTextSize() {
        let sizes: [UIContentSizeCategory] = [.extraSmall, .large, .extraExtraLarge, .extraExtraExtraLarge, .accessibilityMedium,
                                              .accessibilityLarge, .accessibilityExtraLarge, .accessibilityExtraExtraLarge, .accessibilityExtraExtraExtraLarge]
        let limit = UIFont.preferredFont(forTextStyle: .callout, compatibleWith: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraLarge)).pointSize
        XCTAssertEqual(ExtraKeyButton.largestType, .accessibility3, "前提: キーの文字の上限")
        // 縦: iPhone SE・18 Pro・iPad mini でパネルを並べた時・iPad 13 インチ。横（1段）: SE・18 Pro・大きい iPhone でパネルを並べた時（取っ手・切り替え・閉じるの幅を引く）
        for (compactHeight, width) in [(false, 359.0), (false, 386), (false, 348), (false, 1008), (true, 651.0), (true, 734), (true, 435)] {
            for size in sizes {
                let traits = UITraitCollection(preferredContentSizeCategory: size)
                let scaled = UIFont.preferredFont(forTextStyle: .callout, compatibleWith: traits)
                let label = UIFontMetrics(forTextStyle: .callout).scaledValue(for: 44, compatibleWith: traits)
                let layout = KeyLayout.resolve(compactHeight: compactHeight, width: width, labelWidth: label)
                let largest = compactHeight ? 26.0 : limit   // 縦が短い画面は、帯ごと accessibility1 まで
                let font = scaled.withSize(min(scaled.pointSize, largest))
                let cell = KeyLayout.cellWidth(width - (compactHeight ? KeyLayout.stripButtons(labelWidth: label) : 0), columns: layout.columns)
                for page in layout.pages {
                    for key in page.rows.flatMap({ $0 }) {
                        let needed = (key.label as NSString).size(withAttributes: [.font: font]).width * ExtraKeyButton.smallestScale
                        XCTAssertLessThanOrEqual(needed, cell, "\(key.label) が欠ける: 幅 \(width)・\(size.rawValue)・\(layout)")
                    }
                }
            }
        }
    }

    /// キーの文字は、accessibility3 より大きくならない（上限が無いと、最大の文字で名前が欠ける。同じ絵になることで見る）
    func testKeyTextStopsGrowingAtTheLimit() async throws {
        var images: [Data] = []
        for size in [DynamicTypeSize.large, .accessibility3, .accessibility5] {
            let window = try mountForTest(ExtraKeyButton(key: key("ESC"), keys: keys, identifier: "test.key").frame(width: 200).dynamicTypeSize(size))
            let found = await testMarkAppears("mark.test.key", in: window)
            XCTAssertNotNil(found)
            images.append(snapshot(window))
            window.isHidden = true
        }
        XCTAssertNotEqual(images[0], images[1], "前提: 文字の大きさで、絵が変わる")
        XCTAssertEqual(images[1], images[2], "accessibility3 より大きくなっている")
    }

    /// 下の段の ESC も、どの文字の大きさでも名前が欠けない（描いた幅で見る。決まった幅のままだと、最大の文字で「E…」になった）
    func testEscapeNameFitsInTheRenderedKey() async throws {
        for (size, category) in [(DynamicTypeSize.large, UIContentSizeCategory.large), (.accessibility5, .accessibilityExtraLarge)] {   // キーの文字は accessibility3 まで
            for stacked in [false, true] {
                let flag = ShownFlag()
                flag.value = stacked
                let window = try mountForTest(InputLineHost(input: InputLineModel(app: app, keys: keys), keys: keys, enabled: true, stacked: flag)
                    .frame(width: 390).dynamicTypeSize(size))
                let found = await testMarkAppears("mark.screen.key.ESC", in: window)
                let mark = try XCTUnwrap(found)
                let font = UIFont.preferredFont(forTextStyle: .callout, compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
                let needed = ("ESC" as NSString).size(withAttributes: [.font: font]).width * ExtraKeyButton.smallestScale
                XCTAssertGreaterThanOrEqual(mark.bounds.width, needed, "\(size)・2段 \(stacked): ESC が欠ける")
            }
        }
    }

    /// 文字が大きくなって、下の段が2段に分かれても、入力欄は作り直されず、フォーカスと変換中の文字も残る（作り直されると、打っている途中でキーボードが閉じる）
    func testInputFieldSurvivesTheStackedLayout() async throws {
        let stacked = ShownFlag()
        stacked.value = false
        let window = try mountForTest(InputLineHost(input: InputLineModel(app: app, keys: keys), keys: keys, enabled: true, stacked: stacked).frame(width: 390))
        let shown = await testMarkAppears("mark.test.voice", in: window)
        let voice = try XCTUnwrap(shown)
        let before = try XCTUnwrap(findTextField(placeholder: "打つ", in: window))
        XCTAssertEqual(before.convert(before.bounds, to: nil).midY, voice.convert(voice.bounds, to: nil).midY, accuracy: 2, "前提: ふつうは同じ行")
        window.makeKey()
        XCTAssertTrue(before.becomeFirstResponder(), "前提: 入力欄にカーソルが入る")
        before.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0))
        XCTAssertNotNil(before.markedTextRange, "前提: 変換中")
        let narrow = before.bounds.width
        stacked.value = true
        try await waitFor { (self.findTextField(placeholder: "打つ", in: window)?.bounds.width ?? 0) > narrow + 50 }
        XCTAssertTrue(findTextField(placeholder: "打つ", in: window) === before, "入力欄が作り直された")
        XCTAssertGreaterThan(before.bounds.width, 380, "入力欄は、段の幅いっぱい")
        XCTAssertTrue(before.isFirstResponder, "カーソルが外れた（キーボードが閉じる）")
        XCTAssertNotNil(before.markedTextRange, "変換中の文字が、確定か取り消しになった")
        XCTAssertEqual(before.text, "か")
        before.resignFirstResponder()
    }

    /// ESC を上へはじいた時の吹き出しは、キーの上に出る（キーに重なると、指で隠れて、離すと exit が送られることが見えない）
    func testEscapeBubbleIsAboveTheKey() async throws {
        for size in [DynamicTypeSize.large, .accessibility5] {
            let shown = ShownFlag()
            let window = try mountForTest(RemovableKey(shown: shown, key: key("ESC"), keys: keys, press: HeldKey())
                .frame(width: 60).padding(.top, 200).dynamicTypeSize(size))
            let keyFound = await testMarkAppears("mark.test.key", in: window)
            let keyView = try XCTUnwrap(keyFound)
            let number = keys.touchDown(key("ESC"), y: 0)
            keys.touchMoved(y: -40, press: number)
            let bubbleFound = await testMarkAppears("mark.screen.bubble", in: window)
            let bubble = try XCTUnwrap(bubbleFound, "上げたら、吹き出しが出る")
            let top = keyView.convert(keyView.bounds, to: nil).minY
            try await waitFor { bubble.convert(bubble.bounds, to: nil).maxY <= top }
            XCTAssertLessThanOrEqual(bubble.convert(bubble.bounds, to: nil).maxY, top, "\(size): 吹き出しがキーに重なる")
            keys.touchCancelled(press: number)
        }
    }

    /// 変換の途中（「か」が未確定）に声の結果が入っても、変換は確定されず、欄は「か」のまま。変換が終わったら末尾へ1回だけ足す。PC へは打たない
    func testVoiceResultWaitsUntilComposingEnds() async throws {
        let input = InputLineModel(app: app, keys: keys)
        let stacked = ShownFlag()
        stacked.value = false
        let window = try mountForTest(InputLineHost(input: input, keys: keys, enabled: true, stacked: stacked).frame(width: 390))
        _ = await testMarkAppears("mark.test.voice", in: window)
        let field = try XCTUnwrap(findTextField(placeholder: "打つ", in: window))
        window.makeKey()
        XCTAssertTrue(field.becomeFirstResponder(), "前提: 入力欄にカーソルが入る")
        field.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0))
        XCTAssertNotNil(field.markedTextRange, "前提: 変換中")
        input.restore("後")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(field.markedTextRange, "変換は続いている（確定させられていない）")
        XCTAssertEqual(input.text, "か", "変換の途中は、欄へ入らない")
        field.unmarkText()
        let joined = await settle { input.text == "か後" }
        XCTAssertTrue(joined, "変換が終わったら、末尾へ足す")
        XCTAssertEqual(sentInputs(), 0, "PC へは打たない")
        field.resignFirstResponder()
    }

    /// 変換の途中にフォーカスが外れると（キーボードを閉じた）、変換は確定され、待っていた声の結果は末尾へ1回だけ足す。PC へは打たない
    func testLeavingTheFieldWhileComposingKeepsSpokenTextAndCommitsComposition() async throws {
        let input = InputLineModel(app: app, keys: keys)
        let stacked = ShownFlag()
        stacked.value = false
        let window = try mountForTest(InputLineHost(input: input, keys: keys, enabled: true, stacked: stacked).frame(width: 390))
        _ = await testMarkAppears("mark.test.voice", in: window)
        let field = try XCTUnwrap(findTextField(placeholder: "打つ", in: window))
        window.makeKey()
        XCTAssertTrue(field.becomeFirstResponder(), "前提: 入力欄にカーソルが入る")
        field.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0))
        XCTAssertNotNil(field.markedTextRange, "前提: 変換中")
        input.restore("後")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(input.text, "か", "前提: 変換の途中は、欄へ入らない")
        field.resignFirstResponder()
        let joined = await settle { input.text == "か後" }
        XCTAssertTrue(joined, "フォーカスが外れたら、話した文字は末尾へ足す")
        XCTAssertFalse(input.composing, "変換は終わっている")
        XCTAssertEqual(sentInputs(), 0, "PC へは打たない")
    }

    /// 押している色は、押している最中だけ。中断した押しは、指が残っていても濃くならない（押しの状態を見る）
    func testPressStateEndsWhenPressIsCancelled() {
        let bksp = key("BKSP")
        let number = keys.touchDown(bksp, y: 0)
        XCTAssertTrue(keys.isPressed(bksp))
        keys.touchCancelled(press: number)
        XCTAssertFalse(keys.isPressed(bksp))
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
    let stacked: ShownFlag?
    @FocusState private var focused: Bool

    init(input: InputLineModel, keys: ExtraKeysModel, enabled: Bool, stacked: ShownFlag? = nil) {
        self.stacked = stacked
        _input = Bindable(wrappedValue: input)
        self.keys = keys
        self.enabled = enabled
    }

    var body: some View {
        InputLineView(input: input, keys: keys, placeholder: "打つ", enabled: enabled, stacked: stacked?.value ?? false, focus: $focused) {
            Text("音声").background(TestMark(id: "mark.test.voice"))
        }
    }
}
