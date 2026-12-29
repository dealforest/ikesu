import XCTest
import SwiftUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuProtocol

/// メニューとダイアログの中身（NativeSheet）の試験。窓に載せ、PC の合図を入れ替えて、画面に出ているものを見る。
/// 「待つ」は、目印（TestMark）が出る・消えるまでの、状態を見る待ち（最大1秒）。
@MainActor final class NativeSheetTests: XCTestCase {
    /// モデルは AppModel を弱く持つ。試験の間ずっと、ここで強く持つ
    private var app: AppModel!
    private var terminal: FakeTerminal!
    private var link: FakeLink!
    private var native: NativeUiModel!

    /// 窓に載せる形。shownID を、描く時に読む（回が替わると作り直される = ScreenView と同じ .id）
    private struct SheetHost: View {
        let native: NativeUiModel
        var body: some View {
            NativeSheet(native: native).id(native.shownID)
        }
    }

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        terminal = FakeTerminal(w.rec)
        link = try await addOperableWithScreen(app, w, "a", terminal: terminal)
        native = NativeUiModel(app: app)
    }

    override func tearDown() async throws {
        native = nil
        link = nil
        terminal = nil
        app = nil
    }

    /// PC の合図（画面の番号 1 の、ikesu-ui の OSC）を、偽の接続から送る
    private func emitSignal(_ json: String) {
        let b = Data([0x1B]) + Data("]7767;ikesu-ui;".utf8) + Data(Data(json.utf8).base64EncodedString().utf8) + Data([0x07])
        link.emit(.message(jmsg("screen_data", ["screen": .int(1), "data": .string(b.base64EncodedString())])))
    }

    private func dialogJSON(title: String, input: String? = nil) -> String {
        var o: [String: Any] = ["kind": "dialog", "title": title, "detail": "d", "lines": [], "confirm": "ok", "cancel": "no",
                                "no_buttons": false, "continue_only": false]
        if let input { o["input"] = input }
        return String(decoding: (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
    }

    private func menuJSON(title: String, items: [String]) -> String {
        let rows: [[String: Any]] = items.map { ["label": $0, "detail": "", "separator": false, "disabled": false, "status": ""] }
        let o: [String: Any] = ["kind": "menu", "title": title, "sel": 0, "filterable": true, "items": rows]
        return String(decoding: (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
    }

    /// 偽の接続が受けた、画面へ戻す通（入力・返事）の数
    private func sentReplies() -> Int {
        link.sent.filter { $0["type"]?.stringValue == "screen_reply" || $0["type"]?.stringValue == "screen_input" }.count
    }

    /// 目印（mark.native.<番号>）の出る・消えるを、1秒まで待つ（状態を見て待つ）。成り立つまで戻らない
    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        while true {
            if condition() { return true }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// 窓の中から、文字（text）が一致する UITextField を探す（深さ優先）
    private func findTextField(withText text: String, in window: UIWindow) -> UITextField? {
        var stack: [UIView] = window.subviews
        while let view = stack.popLast() {
            if let field = view as? UITextField, field.text == text { return field }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }

    /// 窓の中から、案内の文（placeholder）が一致する UITextField を探す（深さ優先）
    private func findTextField(placeholder: String, in window: UIWindow) -> UITextField? {
        var stack: [UIView] = window.subviews
        while let view = stack.popLast() {
            if let field = view as? UITextField, field.placeholder == placeholder { return field }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }

    /// (1) 問いが、その場で替わる: ダイアログ a の合図の後、空を挟まずに文の違うダイアログ b の合図 → b の目印があり、a の目印は無い。送るものは無い
    func testDialogReplacedInPlaceShowsNewQuestionOnly() async throws {
        let window = try mountForTest(SheetHost(native: native))
        emitSignal(dialogJSON(title: "問A"))
        try await waitFor { self.native.shownID != nil }
        let idA = try XCTUnwrap(native.shownID)
        let showsA = await testMarkAppears("mark.native.\(idA)", in: window)
        XCTAssertNotNil(showsA, "ダイアログ a の題の目印が出る")

        emitSignal(dialogJSON(title: "問B"))
        try await waitFor { self.native.shownID != idA }
        let idB = try XCTUnwrap(native.shownID)
        let showsB = await testMarkAppears("mark.native.\(idB)", in: window)
        XCTAssertNotNil(showsB, "ダイアログ b の題の目印が、その場で出る")
        let goneA = await testMarkDisappears("mark.native.\(idA)", in: window)
        XCTAssertTrue(goneA, "ダイアログ a の目印は、もう無い")
        XCTAssertEqual(native.dialog?.title, "問B")
        XCTAssertEqual(sentReplies(), 0, "問いを替えただけでは、何も送らない")
    }

    /// (1b) 問いが替わった後に、前の問い（問A）の番号で決定・取消を押しても、何も送らず、問B が出たまま: 番号の確かめ（shown）が、遅れて届いた操作を止める
    func testOldDialogButtonsDoNotAnswerNewQuestion() async throws {
        let window = try mountForTest(SheetHost(native: native))
        emitSignal(dialogJSON(title: "問A"))
        try await waitFor { self.native.shownID != nil }
        let idA = try XCTUnwrap(native.shownID)
        _ = await testMarkAppears("mark.native.\(idA)", in: window)

        emitSignal(dialogJSON(title: "問B"))
        try await waitFor { self.native.shownID != idA }
        let idB = try XCTUnwrap(native.shownID)
        let showsB = await testMarkAppears("mark.native.\(idB)", in: window)
        XCTAssertNotNil(showsB, "問B の目印が出る")

        // 問A のボタンが、遅れて押された想定（番号は問A のまま）
        native.confirm(text: nil, shown: idA)
        native.cancel(shown: idA)
        XCTAssertEqual(sentReplies(), 0, "替わった後の古い番号で、返事を送っている")
        XCTAssertEqual(native.shownID, idB, "問B が出たままでない")
        XCTAssertEqual(native.dialog?.title, "問B")
    }

    /// (4) 絞り込み中に、別のメニューへ直接替わる: 前の文字（1行だけに当たる文字）は、次のメニューの欄に残らない。欄は空で、全部の行が出る（.id が、欄の文字を次の回へ持ち越さない）
    func testFilterTextDoesNotCarryIntoNextMenu() async throws {
        let window = try mountForTest(SheetHost(native: native))
        emitSignal(menuJSON(title: "メニューA", items: ["alpha", "beta"]))
        try await waitFor { self.native.shownID != nil }
        let idA = try XCTUnwrap(native.shownID)
        let appearedA = await testMarkAppears("mark.native.\(idA)", in: window)
        XCTAssertNotNil(appearedA, "メニュー a の目印が出る")

        let fieldA = try XCTUnwrap(findTextField(placeholder: "絞り込み", in: window), "絞り込みの欄が見つかる")
        fieldA.text = "alp"
        fieldA.sendActions(for: .editingChanged)
        let shownBefore = try XCTUnwrap(native.menu).filtered("alp").count
        XCTAssertEqual(shownBefore, 1, "「alp」で1行に絞れる")
        XCTAssertLessThan(shownBefore, try XCTUnwrap(native.menu).items.count)

        emitSignal(menuJSON(title: "メニューB", items: ["gamma", "delta", "epsilon"]))
        try await waitFor { self.native.shownID != idA }
        let idB = try XCTUnwrap(native.shownID)
        let appearedB = await testMarkAppears("mark.native.\(idB)", in: window)
        XCTAssertNotNil(appearedB, "メニュー b の目印が出る")
        let goneA = await testMarkDisappears("mark.native.\(idA)", in: window)
        XCTAssertTrue(goneA, "メニュー a の目印は消える")

        _ = try XCTUnwrap(findTextField(placeholder: "絞り込み", in: window), "メニュー b の絞り込みの欄が見つかる")
        // 欄は、替わる途中で古い欄（文字は alp のまま）が残ることがあるので、待つ度に探し直す
        let cleared = await waitUntil {
            guard let field = self.findTextField(placeholder: "絞り込み", in: window) else { return false }
            return field.text == ""
        }
        XCTAssertTrue(cleared, "次のメニューの欄は空になる（前の文字 alp を持ち越さない）")
        XCTAssertEqual(try XCTUnwrap(native.menu).filtered("").count, 3, "空の文字では、b の全部の行が出る")
        XCTAssertEqual(sentReplies(), 0, "絞り込みの文字は、PC へ送らない")
    }

    /// (4 の続き) 入力欄のあるダイアログは、PC が渡した初めの文字で始まる（前の回の文字は持ち越さない）
    func testDialogInputStartsWithPCValue() async throws {
        let window = try mountForTest(SheetHost(native: native))
        emitSignal(dialogJSON(title: "入力", input: "ls"))
        try await waitFor { self.native.shownID != nil }
        let id = try XCTUnwrap(native.shownID)
        let appeared = await testMarkAppears("mark.native.\(id)", in: window)
        XCTAssertNotNil(appeared, "ダイアログの題の目印が出る")
        let field = findTextField(withText: "ls", in: window)
        XCTAssertNotNil(field, "入力欄の初めの文字は、PC が渡した「ls」")
        XCTAssertEqual(native.dialog?.input, "ls")
    }
}
