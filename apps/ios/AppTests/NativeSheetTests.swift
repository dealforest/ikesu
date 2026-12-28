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
    private var world: World!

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
        world = w
        terminal = FakeTerminal(w.rec)
        link = try await addOperableWithScreen(app, w, "a", terminal: terminal)
        native = NativeUiModel(app: app)
    }

    override func tearDown() async throws {
        native = nil
        link = nil
        world = nil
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

        let fieldB = try XCTUnwrap(findTextField(placeholder: "絞り込み", in: window), "メニュー b の絞り込みの欄が見つかる")
        let cleared = await waitUntil { fieldB.text == "" }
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

    // MARK: 一覧の件数の見え方（押さない試験）

    func testCountMarkAppearsOnlyForAPCWithDecisions() async throws {
        try await connectB()
        link.emit(.message(jmsg("snapshot", ["decisions": .array([
            .object(["id": .string("x1"), "title": .string("題"), "notify": .bool(true)]),
            .object(["id": .string("x2"), "title": .string("題"), "notify": .bool(true)]),
        ])])))
        let counted = await waitUntil { app.store.items.count == 2 }
        XCTAssertTrue(counted, "前提: a に判断待ちが2件")
        let window = try mountForTest(MachineListSheet(app: app, screen: ScreenModel(app: app), input: InputLineModel(app: app, keys: ExtraKeysModel(app: app)), voice: VoiceModel(app: app)))
        defer { window.isHidden = true }
        let counts = await waitUntil { findMarks("mark.screen.machine.count", in: window).count == 1 }
        XCTAssertTrue(counts, "件数は、判断待ちのある PC（a）にだけ1つ出る")
        let names = await waitUntil { findMarks("mark.screen.machine.name", in: window).count == 2 }
        XCTAssertTrue(names, "前提: 名前が2つ（a・b）出る")
    }

    /// 件数は、普通の文字では名前と同じ行の右（名前と同じ高さ）、最大の文字では名前の下へ回る（名前を切らない）
    func testCountSitsBesideTheNameNormallyAndBelowItAtLargestText() async throws {
        try await connectB()
        link.emit(.message(jmsg("snapshot", ["decisions": .array([
            .object(["id": .string("x1"), "title": .string("題"), "notify": .bool(true)]),
        ])])))
        let counted = await waitUntil { app.store.items.count == 1 }
        XCTAssertTrue(counted, "前提: a に判断待ちが1件")
        for (category, below) in [(UIContentSizeCategory.large, false), (UIContentSizeCategory.accessibilityExtraExtraExtraLarge, true)] {
            let window = try mountForTest(MachineListSheet(app: app, screen: ScreenModel(app: app), input: InputLineModel(app: app, keys: ExtraKeysModel(app: app)), voice: VoiceModel(app: app)), category: category)
            defer { window.isHidden = true }
            let appeared = await waitUntil { findMarks("mark.screen.machine.count", in: window).count == 1 }
            XCTAssertTrue(appeared, "\(category): 件数が出る")
            let namesOut = await waitUntil { findMarks("mark.screen.machine.name", in: window).count == 2 }
            XCTAssertTrue(namesOut, "\(category): 名前が2つ出る")
            guard let count = findMarks("mark.screen.machine.count", in: window).first else {
                XCTFail("\(category): 件数が測れる"); continue
            }
            // 件数の行の名前は、件数に一番近い名前（同じ行）
            let c = frameIn(count, window)
            let nearest = findMarks("mark.screen.machine.name", in: window).min { abs(frameIn($0, window).midY - c.midY) < abs(frameIn($1, window).midY - c.midY) }
            guard let name = nearest else { XCTFail("\(category): 名前が測れる"); continue }
            let n = frameIn(name, window)
            if below {
                XCTAssertGreaterThanOrEqual(c.minY, n.maxY - 1, "\(category): 件数は名前の下へ回る（名前を切らない）")
            } else {
                XCTAssertLessThan(abs(c.midY - n.midY), n.height, "\(category): 件数は名前と同じ行の右")
            }
        }
    }

    // MARK: 押す試験（押す道具は Support/Pressing.swift）

    /// 窓に見えている目印があるか。一覧は、外した行を隠して取っておくので、隠れた物は数えない
    private func markShown(_ id: String, in window: UIWindow) -> Bool {
        findMarks(id, in: window).contains { view in
            var cur: UIView? = view
            while let c = cur, c !== window {
                if c.isHidden || c.alpha < 0.01 { return false }
                cur = c.superview
            }
            return true
        }
    }

    /// PC b をつながった状態で加える（a は今見ている PC）
    private func connectB() async throws {
        _ = try await addOperable(app, world, machineOf("b"))   // 画面は開かない（今見ている PC は a のまま）
    }

    /// 一覧（ScreenView と同じ材料。入力欄と声は、試験が動かす）
    private func openMachines(input: InputLineModel, voice: VoiceModel) throws -> UIWindow {
        try mountForTest(MachineListSheet(app: app, screen: ScreenModel(app: app), input: input, voice: voice))
    }

    private func makeInputAndVoice() -> (InputLineModel, VoiceModel) {
        (InputLineModel(app: app, keys: ExtraKeysModel(app: app)), VoiceModel(app: app))
    }

    /// 打ちかけの文字があると、別の PC を押した時に、替えずに確かめの文・切り替える・やめる の3行が出る。やめるで、何も変わらない
    func testTypedTextAsksBeforeAnotherPCAndCancelKeepsEverything() async throws {
        try await connectB()
        let (input, voice) = makeInputAndVoice()
        input.text = "打ちかけ"
        let window = try openMachines(input: input, voice: voice)
        defer { window.isHidden = true }
        let rowB = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowB, "一覧の PC b の行が出る")
        let pressed1 = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed1, "押せる")
        let confirm = await testMarkAppears("mark.screen.machines.confirm", in: window)
        XCTAssertNotNil(confirm, "打ちかけがあるので、確かめの「切り替える」が出る")
        XCTAssertEqual(app.screen.source, "a", "確かめの間は、まだ替わらない")
        let message = await testMarkAppears("mark.screen.machines.confirm.message", in: window)
        XCTAssertEqual(message.flatMap { $0.accessibilityLabel }, "切り替えると、打ちかけの文字が消えます", "消える物（文字）だけを書く")
        let pressed2 = await testPress("screen.machines.cancel", in: window)
        XCTAssertTrue(pressed2, "押せる")
        let gone = await waitUntil { !markShown("mark.screen.machines.confirm", in: window) }
        XCTAssertTrue(gone, "やめるで、確かめの行が消える")
        XCTAssertEqual(app.screen.source, "a", "やめるでは PC は替わらない")
        XCTAssertEqual(input.text, "打ちかけ", "やめるでは打ちかけも残る")
    }

    /// 切り替えるで、PC が替わり、打ちかけは消える
    func testConfirmSwitchesAndClearsTheTypedText() async throws {
        try await connectB()
        let (input, voice) = makeInputAndVoice()
        input.text = "打ちかけ"
        let window = try openMachines(input: input, voice: voice)
        defer { window.isHidden = true }
        let rowB = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowB, "一覧の PC b の行が出る")
        let pressed3 = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed3, "押せる")
        let confirm = await testMarkAppears("mark.screen.machines.confirm", in: window)
        XCTAssertNotNil(confirm, "前提: 確かめが出た")
        let pressed4 = await testPress("screen.machines.confirm", in: window)
        XCTAssertTrue(pressed4, "押せる")
        let switched = await waitUntil { app.screen.source == "b" }
        XCTAssertTrue(switched, "切り替えるで PC b に替わる")
        XCTAssertEqual(input.text, "", "替わったら打ちかけは消える")
    }

    /// 準備・録音・文字にしている最中のどれでも、確かめが出る（声の状態は、偽の音声の門で作る）
    private func voiceAskTest(state: VoiceModel.State, gate: StepGate, start: (VoiceModel) -> Void, finish: (VoiceModel) -> Void) async throws -> String? {
        try await connectB()
        let (input, voice) = makeInputAndVoice()
        start(voice)
        let reached = await waitUntil { voice.state == state }
        XCTAssertTrue(reached, "前提: 声が \(state)")
        let window = try openMachines(input: input, voice: voice)
        defer { window.isHidden = true }
        let rowB = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowB, "一覧の PC b の行が出る")
        let pressed = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed, "押せる")
        let message = await testMarkAppears("mark.screen.machines.confirm.message", in: window)
        finish(voice)
        gate.release()
        return message?.accessibilityLabel
    }

    /// 準備中に別の PC を押すと、「録音が消えます」の確かめが出る
    func testVoicePreparingAsks() async throws {
        let gate = StepGate()
        world.speech.prepareGate = { await gate.wait() }
        let text = try await voiceAskTest(state: .preparing, gate: gate,
            start: { $0.startForScreen(restoreToInputLine: { _ in }) }, finish: { $0.cancel() })
        XCTAssertEqual(text, "切り替えると、録音が消えます", "準備中も、録音が消える物として確かめる")
    }

    /// 録音中に別の PC を押すと、確かめが出る
    func testVoiceRecordingAsks() async throws {
        let gate = StepGate()
        let text = try await voiceAskTest(state: .recording, gate: gate,
            start: { $0.startForScreen(restoreToInputLine: { _ in }) }, finish: { $0.cancel() })
        XCTAssertEqual(text, "切り替えると、録音が消えます")
    }

    /// 文字にしている最中（止めた後、結果を待っている）にも、確かめが出る
    func testVoiceTranscribingAsks() async throws {
        let gate = StepGate()
        world.speech.stopGate = { await gate.wait() }
        let text = try await voiceAskTest(state: .transcribing, gate: gate,
            start: { voice in
                voice.startForScreen(restoreToInputLine: { _ in })
                Task { @MainActor in
                    _ = await self.waitUntil { voice.state == .recording }
                    voice.stopTapped()
                }
            }, finish: { $0.cancel() })
        XCTAssertEqual(text, "切り替えると、録音が消えます")
    }

    /// コメントの録音だけでは、確かめは出ない（替えてよい PC は、そのまま替わる）
    func testCommentVoiceNeverAsks() async throws {
        try await connectB()
        link.emit(.message(jmsg("snapshot", ["decisions": .array([
            .object(["id": .string("x1"), "title": .string("題"), "notify": .bool(true), "allow_text": .bool(true)]),
        ])])))
        let counted = await waitUntil { app.store.items.count == 1 }
        XCTAssertTrue(counted, "前提: 判断待ちが1件")
        let (input, voice) = makeInputAndVoice()
        let panel = DecisionsPanelModel(app: app)
        panel.open(id: app.store.items[0].id)
        let detail = try XCTUnwrap(panel.detail)
        voice.startForComment(detail)
        let recording = await waitUntil { voice.state == .recording }
        XCTAssertTrue(recording, "前提: コメントの録音が始まった")
        let window = try openMachines(input: input, voice: voice)
        defer { window.isHidden = true }
        let rowB = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowB, "一覧の PC b の行が出る")
        let pressed = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed, "押せる")
        let switched = await waitUntil { app.screen.source == "b" }
        XCTAssertTrue(switched, "コメントの声だけなら、確かめず、そのまま替わる")
        voice.cancel()
    }

    /// 今見ている PC を押した時は、確かめを出さない（閉じるだけ）。打ちかけがあっても
    func testCurrentPCNeverAsks() async throws {
        try await connectB()
        let (input, voice) = makeInputAndVoice()
        input.text = "打ちかけ"
        let window = try openMachines(input: input, voice: voice)
        defer { window.isHidden = true }
        let rowA = await testElementAppears("screen.machine.PC a", in: window)
        XCTAssertNotNil(rowA, "一覧の PC a の行が出る")
        let pressed6 = await testPress("screen.machine.PC a", in: window)
        XCTAssertTrue(pressed6, "押せる")
        let absent = await testMarkStaysAbsent("mark.screen.machines.confirm", for: .milliseconds(300), in: window)
        XCTAssertTrue(absent, "今の PC の行では、確かめは出ない")
        XCTAssertEqual(app.screen.source, "a")
    }

    /// 打ちかけも声も無い時は、確かめを出さずにそのまま替える
    func testNothingOnScreenSwitchesAtOnce() async throws {
        try await connectB()
        let (input, voice) = makeInputAndVoice()
        let window = try openMachines(input: input, voice: voice)
        defer { window.isHidden = true }
        let rowB = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowB, "一覧の PC b の行が出る")
        let pressed7 = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed7, "押せる")
        let switched = await waitUntil { app.screen.source == "b" }
        XCTAssertTrue(switched, "確かめる物が無いので、すぐ替わる")
        let absent = await testMarkStaysAbsent("mark.screen.machines.confirm", for: .milliseconds(200), in: window)
        XCTAssertTrue(absent)
    }

    /// 確かめの行は、押した PC の行のすぐ下に並ぶ（文 → 切り替える → やめる。切り替えるとやめるは別々の行）
    func testConfirmRowsSitDirectlyBelowThePressedRowInOrder() async throws {
        try await connectB()
        let (input, voice) = makeInputAndVoice()
        input.text = "打ちかけ"
        let window = try openMachines(input: input, voice: voice)
        defer { window.isHidden = true }
        let rowB = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowB, "一覧の PC b の行が出る")
        let pressed8 = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed8, "押せる")
        _ = await testMarkAppears("mark.screen.machines.confirm", in: window)
        // 位置は、目印（実際の部品）で測る
        let rowBMark = findMarks("mark.screen.machines.row.PC b", in: window).first.map { frameIn($0, window) }
        let message = findMarks("mark.screen.machines.confirm.message", in: window).first.map { frameIn($0, window) }
        let confirm = findMarks("mark.screen.machines.confirm", in: window).first.map { frameIn($0, window) }
        let cancel = findMarks("mark.screen.machines.cancel", in: window).first.map { frameIn($0, window) }
        guard let rowBMark, let message, let confirm, let cancel else {
            return XCTFail("押した行・文・切り替える・やめる の位置が測れる")
        }
        XCTAssertLessThanOrEqual(rowBMark.maxY, message.minY + 1, "文は押した行の下")
        XCTAssertLessThan(message.minY, confirm.minY, "文の次に切り替える")
        XCTAssertLessThan(confirm.maxY, cancel.minY + 1, "切り替える とやめる は別々の行（重ならない）")
    }

    /// 件数は、読み上げの値（判断待ち n件）。0件と未接続の PC には、値を付けない
    func testCountIsReadOutAsValueOnlyWhenThereAreDecisions() async throws {
        try await connectB()
        let (input, voice) = makeInputAndVoice()
        link.emit(.message(jmsg("snapshot", ["decisions": .array([
            .object(["id": .string("x1"), "title": .string("題"), "notify": .bool(true)]),
            .object(["id": .string("x2"), "title": .string("題"), "notify": .bool(true)]),
        ])])))
        let counted = await waitUntil { app.store.items.count == 2 }
        XCTAssertTrue(counted, "前提: a に判断待ちが2件")
        let window = try openMachines(input: input, voice: voice)
        defer { window.isHidden = true }
        let rowBAppears = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowBAppears, "一覧の PC b の行が出る")
        let rowA = await testElementAppears("screen.machine.PC a", in: window)
        XCTAssertEqual(rowA?.accessibilityValue, "判断待ち 2件")
        let rowB = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertEqual(rowB?.accessibilityValue ?? "", "", "0件には値を付けない")
    }

    /// 確かめを出した後に、見ている PC が替わったら（片付けなど）、確かめは消える
    func testPCChangeClearsTheConfirm() async throws {
        try await connectB()
        let (input, voice) = makeInputAndVoice()
        input.text = "打ちかけ"
        let window = try openMachines(input: input, voice: voice)
        defer { window.isHidden = true }
        let rowB = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowB, "一覧の PC b の行が出る")
        let pressed9 = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed9, "押せる")
        _ = await testMarkAppears("mark.screen.machines.confirm", in: window)
        app.selectMachine(id: "b")
        let gone = await waitUntil { !markShown("mark.screen.machines.confirm", in: window) }
        XCTAssertTrue(gone, "見ている PC が替わったら、確かめは消える")
    }

    /// 確かめを出したまま一覧を閉じ（設定へ移る・閉じる）、開き直すと、確かめは出ていない（確かめは一覧の中だけの状態）
    func testReopenedListHasNoConfirm() async throws {
        try await connectB()
        let (input, voice) = makeInputAndVoice()
        input.text = "打ちかけ"
        let first = try openMachines(input: input, voice: voice)
        let rowFirst = await testElementAppears("screen.machine.PC b", in: first)
        XCTAssertNotNil(rowFirst, "一覧の PC b の行が出る")
        let pressed = await testPress("screen.machine.PC b", in: first)
        XCTAssertTrue(pressed, "押せる")
        let shown = await testMarkAppears("mark.screen.machines.confirm", in: first)
        XCTAssertNotNil(shown, "前提: 確かめが出た")
        first.rootViewController = nil   // 閉じる（一覧の中の状態を、捨てる）
        try? await Task.sleep(for: .milliseconds(300))   // 外した一覧が、片付けを済ませる（その後に開き直す）
        first.isHidden = true

        let second = try openMachines(input: input, voice: voice)
        defer { second.isHidden = true }
        let rowSecond = await testElementAppears("screen.machine.PC b", in: second)
        XCTAssertNotNil(rowSecond, "開き直した一覧にも PC b の行が出る")
        let absent = await testMarkStaysAbsent("mark.screen.machines.confirm", for: .milliseconds(300), in: second)
        XCTAssertTrue(absent, "開き直した一覧には、確かめが出ていない")
        XCTAssertEqual(app.screen.source, "a", "閉じただけでは PC は替わらない")
    }
}

/// 試験が開けるまで止める門（偽の音声の prepareGate・stopGate に入れる）
@MainActor final class StepGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        opened = true
        continuation?.resume()
        continuation = nil
    }
}
