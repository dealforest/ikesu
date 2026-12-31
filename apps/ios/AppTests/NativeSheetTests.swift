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

    /// メニューの形: PC の一覧と同じ、題の帯と閉じる。区切りは行にせず、節を分ける。押した行の番号は、区切りも数えた PC の一覧のまま
    func testMenuIsGroupedAtSeparatorsAndClosesFromTheTitleBar() async throws {
        let window = try mountForTest(SheetHost(native: native))
        func item(_ label: String, separator: Bool = false) -> [String: Any] {
            ["label": label, "detail": "", "separator": separator, "disabled": false, "status": ""]
        }
        let rows = [item("新しいタブ"), item("", separator: true), item("分割する"), item("閉じる項目"), item("", separator: true)]
        let object: [String: Any] = ["kind": "menu", "title": "PC のメニュー", "sel": 0, "filterable": false, "items": rows]
        emitSignal(String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self))
        try await waitFor { self.native.shownID != nil }
        let id = try XCTUnwrap(native.shownID)
        let shown = await testMarkAppears("mark.native.\(id)", in: window)
        XCTAssertEqual(shown?.accessibilityLabel, "PC のメニュー")
        let source = await testMarkAppears("mark.native.source", in: window)
        XCTAssertNotNil(source, "どの PC のメニューかが、最初の節の上に出る")
        let list = try XCTUnwrap(firstSubview(UICollectionView.self, in: window), "中身は表（List）")
        let laidOut = await settle { list.numberOfSections == 2 }
        XCTAssertTrue(laidOut, "区切りで2つの節に分かれる（行の無い節は作らない）: \(list.numberOfSections)")
        XCTAssertEqual((0..<list.numberOfSections).map(list.numberOfItems(inSection:)).reduce(0, +), 3, "区切りは行にならない")
        // 題の帯の項目は、ここの押し方（accessibilityActivate）では動かない。ある事だけを見て、押すのは通し試験（S7）で見る
        let close = await testElementAppears("nativeMenu.close", in: window)
        XCTAssertEqual(close?.accessibilityLabel, "閉じる", "題の帯に「閉じる」がある")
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

    // MARK: 一覧の件数の見え方（押さない試験）

    func testCountMarkAppearsOnlyForAPCWithDecisions() async throws {
        try await connectB()
        link.emit(.message(jmsg("snapshot", ["decisions": .array([
            .object(["id": .string("x1"), "title": .string("題"), "notify": .bool(true)]),
            .object(["id": .string("x2"), "title": .string("題"), "notify": .bool(true)]),
        ])])))
        let counted = await waitUntil { app.store.items.count == 2 }
        XCTAssertTrue(counted, "前提: a に判断待ちが2件")
        let window = try mountForTest(MachineListSheet(app: app, screen: ScreenModel(app: app), settings: SettingsModel(app: app), input: InputLineModel(app: app, keys: ExtraKeysModel(app: app)), voice: VoiceModel(app: app)))
        defer { window.isHidden = true }
        let counts = await waitUntil { findMarks("mark.screen.machine.count", in: window).count == 1 }
        XCTAssertTrue(counts, "件数は、判断待ちのある PC（a）にだけ1つ出る")
        let names = await waitUntil { findMarks("mark.screen.machine.name", in: window).count == 2 }
        XCTAssertTrue(names, "前提: 名前が2つ（a・b）出る")
    }

    /// 2段目（つながり方と件数）は、どの文字の大きさでも名前の下に置く。文は「つながり方・判断待ち n件」
    func testStateAndCountSitBelowTheName() async throws {
        try await connectB()
        link.emit(.message(jmsg("snapshot", ["decisions": .array([
            .object(["id": .string("x1"), "title": .string("題"), "notify": .bool(true)]),
        ])])))
        let counted = await waitUntil { app.store.items.count == 1 }
        XCTAssertTrue(counted, "前提: a に判断待ちが1件")
        for category in [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge] {
            let window = try mountForTest(MachineListSheet(app: app, screen: ScreenModel(app: app), settings: SettingsModel(app: app), input: InputLineModel(app: app, keys: ExtraKeysModel(app: app)), voice: VoiceModel(app: app)), category: category)
            defer { window.isHidden = true }
            let out = await waitUntil { findMarks("mark.screen.machine.state", in: window).count == 2 && findMarks("mark.screen.machine.name", in: window).count == 2 }
            XCTAssertTrue(out, "\(category): 名前と2段目が2つずつ出る")
            let states = findMarks("mark.screen.machine.state", in: window)
            XCTAssertEqual(Set(states.map { $0.accessibilityLabel ?? "" }), ["操作できる・判断待ち 1件", "操作できる"], "\(category): 0件の PC には件数を付けない")
            guard let name = findMarks("mark.screen.machine.name", in: window).first(where: { $0.accessibilityLabel == "PC a" }),
                  let state = states.first(where: { $0.accessibilityLabel == "操作できる・判断待ち 1件" }) else {
                XCTFail("\(category): PC a の行が測れる"); continue
            }
            XCTAssertGreaterThanOrEqual(frameIn(state, window).minY, frameIn(name, window).maxY - 1, "\(category): 2段目は名前の下")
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

    /// 小さな一覧から確かめが要る PC を押して開いた時（受け渡し）も、確かめの3行（文・切り替える・やめる）が窓の中に一度にそろう。
    /// 一番下の PC（行は最初、窓の外で作られていない）と、最初から見えている PC の2通り。縦・横・低い窓（320pt）
    func testHandoffConfirmRowsStayInsideTheWindow() async throws {
        for i in 1...11 {   // a と合わせて12台（setUp が a を入れている）
            _ = try await addOperable(app, world, machineOf("m\(i)"))
        }
        let (input, voice) = makeInputAndVoice()
        input.text = "打ちかけ"
        let choices = ScreenModel(app: app).machineChoices.filter { !$0.isCurrent }
        guard let last = choices.last, let first = choices.first, last.id != first.id else { return XCTFail("前提: 行き先が2台以上ある（全部 \(ScreenModel(app: app).machineChoices.map { "\($0.name)/\($0.isCurrent)" }))") }
        // 前提: 一番下の PC の行は、低い窓（320pt）では全部は見えない（見えるなら、受け渡しの送りを試せていない）。
        // 行が作られていない時は、見えていないことにする
        let probe = try mountForTest(MachineListSheet(app: app, screen: ScreenModel(app: app), settings: SettingsModel(app: app), input: input, voice: voice)
            .frame(height: 320, alignment: .top))
        let probeShown = await waitUntil { !findMarks("mark.screen.machines", in: probe).isEmpty }
        XCTAssertTrue(probeShown, "前提: 一覧が出る")
        let probeBox = findMarks("mark.screen.machines", in: probe).first.map { frameIn($0, probe) } ?? .zero
        let lastRow = findMarks("mark.screen.machines.row.\(last.name)", in: probe).first.map { frameIn($0, probe) }
        XCTAssertFalse(lastRow.map { probeBox.contains($0) } ?? false, "前提: 低い窓で、一番下の PC の行が全部見えている")
        probe.isHidden = true

        let sizes: [(String, CGFloat?, CGFloat?)] = [("縦", nil, nil), ("横", 844, 390), ("低い窓", 700, 320)]
        for (label, width, height) in sizes {
            for (place, target) in [("一番下", last), ("最初", first)] {
                app.choosePopupMachine(id: target.id, needsConfirm: true)
                let window = try mountForTest(MachineListSheet(app: app, screen: ScreenModel(app: app), settings: SettingsModel(app: app), input: input, voice: voice)
                    .frame(width: width, height: height, alignment: .top))
                defer { window.isHidden = true }
                let shown = await waitUntil { !findMarks("mark.screen.machines.cancel", in: window).isEmpty }
                XCTAssertTrue(shown, "\(label)・\(place): 確かめの「やめる」が出る")
                let ids = ["mark.screen.machines.confirm.message", "mark.screen.machines.confirm", "mark.screen.machines.cancel"]
                func boxOf() -> CGRect? { findMarks("mark.screen.machines", in: window).first.map { frameIn($0, window) } }
                // 3行を一度に判定する（別々の時点で測らない）。送る動きが済んだ後で、3つとも窓の中であること
                let allInside = await waitUntil {
                    guard let box = boxOf() else { return false }
                    return ids.allSatisfy { id in
                        guard let mark = findMarks(id, in: window).first else { return false }
                        return box.contains(frameIn(mark, window))
                    }
                }
                for id in ids {
                    guard let mark = findMarks(id, in: window).first else { XCTFail("\(label)・\(place): \(id) が出ない"); continue }
                    XCTAssertTrue(boxOf()?.contains(frameIn(mark, window)) ?? false, "\(label)・\(place): \(id) が窓の外に出ている: \(frameIn(mark, window)) 窓: \(String(describing: boxOf()))")
                }
                XCTAssertTrue(allInside, "\(label)・\(place): 確かめの3行が、一度にそろって窓に入っていない")
            }
        }
    }

    /// 一覧で普通に PC を押した時、確かめの3行が全部見えているなら、押した行の位置は動かない（送りは、小さな一覧からの受け渡しの時だけ）
    func testOrdinaryPressKeepsThePressedRowWhenItsConfirmIsVisible() async throws {
        for i in 1...11 {   // a と合わせて12台（setUp が a を入れている）
            _ = try await addOperable(app, world, machineOf("m\(i)"))
        }
        let (input, voice) = makeInputAndVoice()
        input.text = "打ちかけ"
        // 押す行は、先頭に近い PC（その下の確かめの3行も、縦の窓に全部入る）
        guard let target = ScreenModel(app: app).machineChoices.first(where: { !$0.isCurrent }) else { return XCTFail("前提: 行き先の PC が有る") }
        let window = try mountForTest(MachineListSheet(app: app, screen: ScreenModel(app: app), settings: SettingsModel(app: app), input: input, voice: voice))
        defer { window.isHidden = true }
        let rowMark = "mark.screen.machines.row.\(target.name)"
        let rowShown = await waitUntil { !findMarks(rowMark, in: window).isEmpty }
        XCTAssertTrue(rowShown, "前提: 押す行が出る")
        let before = findMarks(rowMark, in: window).first.map { frameIn($0, window) }
        let pressed = await testPress("screen.machine.\(target.name)", in: window)
        XCTAssertTrue(pressed, "押せる")
        let cancel = await waitUntil { !findMarks("mark.screen.machines.cancel", in: window).isEmpty }
        XCTAssertTrue(cancel, "確かめの「やめる」が出る")
        // 確かめの3行は全部見えている（縦の窓）。押した行は、そのまま（上へ動かない）
        let after = findMarks(rowMark, in: window).first.map { frameIn($0, window) }
        XCTAssertNotNil(before, "前提: 押す前の行の位置が測れる")
        if let before, let after {
            XCTAssertEqual(after.minY, before.minY, accuracy: 0.5, "普通に押した行が動いた（見えていれば動かない）: \(before.minY) → \(after.minY)")
        } else {
            XCTFail("押した行の位置が測れない")
        }
    }

    /// 小さな一覧から確かめが要る PC を押すと、一覧を開いた時にその PC の確かめが1つ出る。受け取ったら消す（次の一覧へ持ち越さない）
    func testPopupHandsTheConfirmToTheListOnce() async throws {
        try await connectB()
        let (input, voice) = makeInputAndVoice()
        input.text = "打ちかけ"
        app.choosePopupMachine(id: "b", needsConfirm: true)
        let window = try openMachines(input: input, voice: voice)
        defer { window.isHidden = true }
        let shown = await waitUntil { findMarks("mark.screen.machines.confirm", in: window).count == 1 }
        XCTAssertTrue(shown, "確かめが1つ出る（PC b の分）")
        XCTAssertNil(app.ui.machineConfirmFor, "受け取ったら消す")
    }

    /// PC b をつながった状態で加える（a は今見ている PC）
    private func connectB() async throws {
        _ = try await addOperable(app, world, machineOf("b"))   // 画面は開かない（今見ている PC は a のまま）
    }

    /// 一覧（ScreenView と同じ材料。入力欄と声は、試験が動かす）
    private func openMachines(input: InputLineModel, voice: VoiceModel) throws -> UIWindow {
        try mountForTest(MachineListSheet(app: app, screen: ScreenModel(app: app), settings: SettingsModel(app: app), input: input, voice: voice))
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
        // 途中で投げても、声を終えて門を開く（門が開かないと、次の試験が止まる）
        defer { finish(voice); gate.release() }
        let reached = await waitUntil { voice.state == state }
        XCTAssertTrue(reached, "前提: 声が \(state)")
        let window = try openMachines(input: input, voice: voice)
        defer { window.isHidden = true }
        let rowB = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowB, "一覧の PC b の行が出る")
        let pressed = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed, "押せる")
        let message = await testMarkAppears("mark.screen.machines.confirm.message", in: window)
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
        let shown = await testMarkAppears("mark.screen.machines.confirm", in: window)
        XCTAssertNotNil(shown, "前提: 確かめが出た")
        // 位置は目印（実際の部品）で測り、それぞれが別の行（一覧のセル）に入っている事を見る（1つのセルに縦に並べると、位置は通っても行は別にならない）
        let rowBMark = findMarks("mark.screen.machines.row.PC b", in: window).first
        let messageMark = findMarks("mark.screen.machines.confirm.message", in: window).first
        let confirmMark = findMarks("mark.screen.machines.confirm", in: window).first
        let cancelMark = findMarks("mark.screen.machines.cancel", in: window).first
        guard let rowBMark, let messageMark, let confirmMark, let cancelMark else {
            return XCTFail("押した行・文・切り替える・やめる の目印が見つかる")
        }
        let rowBFrame = frameIn(rowBMark, window), messageFrame = frameIn(messageMark, window)
        let confirmFrame = frameIn(confirmMark, window), cancelFrame = frameIn(cancelMark, window)
        XCTAssertLessThanOrEqual(rowBFrame.maxY, messageFrame.minY + 1, "文は押した行の下")
        XCTAssertLessThan(messageFrame.minY, confirmFrame.minY, "文の次に切り替える")
        XCTAssertLessThan(confirmFrame.maxY, cancelFrame.minY + 1, "切り替える とやめる は縦に並ぶ")
        let cells = [rowBMark, messageMark, confirmMark, cancelMark].map { enclosingCell($0) }
        XCTAssertTrue(cells.allSatisfy { $0 != nil }, "4つとも一覧のセルの中にある")
        for (i, a) in cells.enumerated() {
            for b in cells[(i + 1)...] {
                XCTAssertFalse(a === b, "押した行・文・切り替える・やめる は、それぞれ別のセル（別の行）")
            }
        }
    }

    /// 窓の中の、すべての一覧（スクロールできる物）を一番下へ送る
    private func scrollListsToBottom(_ window: UIWindow) {
        var stack: [UIView] = [window]
        while let view = stack.popLast() {
            if let scroll = view as? UIScrollView {
                let y = max(0, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                scroll.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            }
            stack += view.subviews
        }
    }

    /// 目印を囲む、一覧の1つのセル（行）
    private func enclosingCell(_ view: UIView) -> UIView? {
        var cur: UIView? = view
        while let c = cur {
            if c is UICollectionViewCell { return c }
            cur = c.superview
        }
        return nil
    }

    /// 読み上げの値は、つながり方と件数。0件の PC には、件数を付けない
    func testStateAndCountAreReadOutAsTheRowValue() async throws {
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
        XCTAssertEqual(rowA?.accessibilityValue, "操作できる、判断待ち 2件")
        let rowB = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertEqual(rowB?.accessibilityValue ?? "", "操作できる", "0件の PC は、つながり方だけ")
    }

    /// 確かめを出した後に、見ている PC が替わったら（片付けなど）、確かめは消える
    func testPCChangeClearsTheConfirm() async throws {
        try await connectB()
        _ = try await addOperable(app, world, machineOf("c"))
        let (input, voice) = makeInputAndVoice()
        input.text = "打ちかけ"
        let window = try openMachines(input: input, voice: voice)
        defer { window.isHidden = true }
        let rowB = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowB, "一覧の PC b の行が出る")
        let pressed9 = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed9, "押せる")
        let before = await testMarkAppears("mark.screen.machines.confirm", in: window)
        XCTAssertNotNil(before, "前提: 確かめが出た")
        // 古い B の確かめの「切り替える」の部品を取っておき、見ている PC を B ではなく C へ替える
        let oldConfirm = await testElementAppears("screen.machines.confirm", in: window)
        XCTAssertNotNil(oldConfirm, "前提: 古い「切り替える」の部品が取れた")
        app.selectMachine(id: "c")
        let gone = await waitUntil { !markShown("mark.screen.machines.confirm", in: window) }
        XCTAssertTrue(gone, "見ている PC が C に替わったら、確かめは消える")
        _ = oldConfirm?.accessibilityActivate()   // 古い B の確かめを押す
        XCTAssertEqual(app.screen.source, "c", "古い確かめの「切り替える」を押しても、C のまま")
    }

    /// 確かめを出したまま一覧を閉じ（題の帯の閉じる＝ app.setMachineListShown(false)）、開き直す（同じ親の画面から、本物の道で）と、確かめは出ていない
    func testReopenedListHasNoConfirm() async throws {
        try await connectB()
        let (input, voice) = makeInputAndVoice()
        input.text = "打ちかけ"
        let window = try mountForTest(ListHost(app: app, screen: ScreenModel(app: app), settings: SettingsModel(app: app), input: input, voice: voice))
        defer { window.isHidden = true }
        app.setMachineListShown(true)
        let rowFirst = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowFirst, "一覧の PC b の行が出る")
        let pressed = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed, "押せる")
        let shown = await testMarkAppears("mark.screen.machines.confirm", in: window)
        XCTAssertNotNil(shown, "前提: 確かめが出た")

        app.setMachineListShown(false)   // 閉じる（一覧の中の状態は、一覧と一緒に捨てる）
        let closed = await waitUntil { !markShown("mark.screen.machines", in: window) }
        XCTAssertTrue(closed, "閉じると、一覧が消える")
        app.setMachineListShown(true)   // 開き直す

        let rowSecond = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowSecond, "開き直した一覧にも PC b の行が出る")
        let absent = await testMarkStaysAbsent("mark.screen.machines.confirm", for: .milliseconds(300), in: window)
        XCTAssertTrue(absent, "開き直した一覧には、確かめが出ていない")
        XCTAssertEqual(app.screen.source, "a", "閉じただけでは PC は替わらない")

        // 設定を開く道と、アプリを背景へ送る道でも、開き直した一覧に確かめは残らない
        func showThenLeaveAndReopen(_ label: String, _ leave: () async -> Void) async throws {
            let rowX = await testElementAppears("screen.machine.PC b", in: window)
            XCTAssertNotNil(rowX, "\(label): 一覧の PC b の行が出る")
            let pressedX = await testPress("screen.machine.PC b", in: window)
            XCTAssertTrue(pressedX, "\(label): 押せる")
            let shownX = await testMarkAppears("mark.screen.machines.confirm", in: window)
            XCTAssertNotNil(shownX, "\(label): 前提: 確かめが出た")
            await leave()
            let closedX = await waitUntil { !markShown("mark.screen.machines", in: window) }
            XCTAssertTrue(closedX, "\(label): 一覧が消える")
            app.setMachineListShown(true)
            let rowY = await testElementAppears("screen.machine.PC b", in: window)
            XCTAssertNotNil(rowY, "\(label): 開き直した一覧に PC b の行が出る")
            let absentX = await testMarkStaysAbsent("mark.screen.machines.confirm", for: .milliseconds(300), in: window)
            XCTAssertTrue(absentX, "\(label): 開き直した一覧には、確かめが出ていない")
        }
        try await showThenLeaveAndReopen("設定") { app.openSettings() }
        try await showThenLeaveAndReopen("背景") { await app.scenePhaseChanged(.background) }
    }

    /// PC が多くて、一番下の行を押しても、確かめの3行（文・切り替える・やめる）が窓の中に見える（縦・横・低い窓）
    func testConfirmRowsOfTheLastPCStayInsideTheWindow() async throws {
        for name in ["c", "d", "e", "f", "g", "h", "i", "j"] {
            _ = try await addOperable(app, world, machineOf(name))
        }
        let (input, voice) = makeInputAndVoice()
        input.text = "打ちかけ"
        let sizes: [(String, CGRect?)] = [("縦", nil), ("横", CGRect(x: 0, y: 0, width: 844, height: 390)), ("低い窓", CGRect(x: 0, y: 0, width: 700, height: 320))]
        let last = ScreenModel(app: app).machineChoices.last
        guard let last, !last.isCurrent else { return XCTFail("前提: 一番下は今見ている PC ではない PC") }
        for (label, frame) in sizes {
            let window = try openMachines(input: input, voice: voice)
            defer { window.isHidden = true }
            if let frame { window.frame = frame; window.layoutIfNeeded() }
            // 一番下の行は、窓の外に有ると一覧が作らないので、利用者が下へ送るのと同じく、一覧を一番下へ送る
            window.layoutIfNeeded()
            scrollListsToBottom(window)
            let rowAppears = await testElementAppears("screen.machine.\(last.name)", in: window)
            XCTAssertNotNil(rowAppears, "\(label): 一番下の PC の行が出る")
            let pressed = await testPress("screen.machine.\(last.name)", in: window)
            XCTAssertTrue(pressed, "\(label): 一番下の PC を押せる")
            let message = await testMarkAppears("mark.screen.machines.confirm.message", in: window)
            XCTAssertNotNil(message, "\(label): 確かめの文が出る")
            // 送る動き（アニメーション）が済むまで、状態を見て待つ。済んでも窓の外なら失敗
            let bounds = window.bounds
            let ids = ["mark.screen.machines.confirm.message", "mark.screen.machines.confirm", "mark.screen.machines.cancel"]
            // 3行を一度に判定する（別々の時点で測らない）。送る動きが済んだ後で、3つとも窓の中であること
            let allInside = await waitUntil {
                ids.allSatisfy { id in
                    guard let mark = findMarks(id, in: window).first else { return false }
                    return bounds.contains(frameIn(mark, window))
                }
            }
            for id in ids {
                guard let mark = findMarks(id, in: window).first else { XCTFail("\(label): \(id) が有る"); continue }
                let f = frameIn(mark, window)
                XCTAssertTrue(bounds.contains(f), "\(label): \(id) が窓の中に見える（窓 \(bounds) の中の \(f)）")
            }
            XCTAssertTrue(allInside, "\(label): 確かめの3行が、一度に窓の中に揃う")
            window.isHidden = true
        }
    }

    /// 欄の文字が確かめの後に送られて消えると（文が無くなる）、確かめは消え、後で欄に文字が入っても戻らない
    func testConfirmGoneAfterTheTextIsSentDoesNotComeBack() async throws {
        try await connectB()
        let (input, voice) = makeInputAndVoice()
        voice.startForScreen(restoreToInputLine: { _ in })
        let recording = await waitUntil { voice.state == .recording }
        XCTAssertTrue(recording, "前提: 録音が始まった")
        let window = try openMachines(input: input, voice: voice)
        defer { window.isHidden = true }
        let rowB = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowB, "一覧の PC b の行が出る")
        let pressed = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed, "押せる")
        let shown = await testMarkAppears("mark.screen.machines.confirm", in: window)
        XCTAssertNotNil(shown, "前提: 録音の確かめが出た")
        // 声を文字にして送る（消える物が無くなる）
        world.speech.text = "声"
        voice.stopTapped()
        let gone = await waitUntil { !markShown("mark.screen.machines.confirm", in: window) }
        XCTAssertTrue(gone, "声が送られて消えると、確かめも消える")
        // 後から欄に文字を入れても、押していない確かめは戻らない（外した行は、隠れて残る事がある。見えている物だけを数える）
        input.text = "後から"
        var came = false
        let until = ContinuousClock.now + .milliseconds(400)
        while ContinuousClock.now < until {
            if markShown("mark.screen.machines.confirm", in: window) { came = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(came, "後から入った文字では、確かめが復活しない")
        XCTAssertEqual(app.screen.source, "a", "まだ替わらない")
    }

    /// 文字だけの確かめの後に録音が加わり、文の目印が新しい文になったら、「切り替える」は1打で替わる
    func testConfirmSwitchesOnOnePressAfterTheMessageChanged() async throws {
        try await connectB()
        let (input, voice) = makeInputAndVoice()
        input.text = "打ちかけ"
        let window = try openMachines(input: input, voice: voice)
        defer { window.isHidden = true }
        let rowB = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowB, "一覧の PC b の行が出る")
        let pressed = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed, "押せる")
        let shown = await testMarkAppears("mark.screen.machines.confirm.message", in: window)
        XCTAssertEqual(shown?.accessibilityLabel, "切り替えると、打ちかけの文字が消えます", "前提: 最初の文")
        voice.startForScreen(restoreToInputLine: { _ in })
        defer { voice.cancel() }
        let changed = await waitUntil { voice.state == .recording && findMarks("mark.screen.machines.confirm.message", in: window).first?.accessibilityLabel == "切り替えると、打ちかけの文字と録音が消えます" }
        XCTAssertTrue(changed, "前提: 文の目印が「文字と録音」に替わった")
        let pressedConfirm = await testPress("screen.machines.confirm", in: window)
        XCTAssertTrue(pressedConfirm, "切り替えるを押せる")
        let switched = await waitUntil { app.screen.source == "b" }
        XCTAssertTrue(switched, "文が替わった後でも、1打で PC b に替わる")
    }

    /// 材料が替わった直後（文の目印が替わる前）に、替わる前に取った「切り替える」を押しても、替えない。文は新しい物になる
    func testChangedMessageDoesNotSwitchOnConfirm() async throws {
        try await connectB()
        let (input, voice) = makeInputAndVoice()
        input.text = "打ちかけ"
        let window = try openMachines(input: input, voice: voice)
        defer { window.isHidden = true }
        let rowB = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowB, "一覧の PC b の行が出る")
        let pressed = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed, "押せる")
        let shown = await testMarkAppears("mark.screen.machines.confirm.message", in: window)
        XCTAssertEqual(shown?.accessibilityLabel, "切り替えると、打ちかけの文字が消えます", "前提: 最初の文")
        // 替わる前に、切り替えるの部品を取っておく
        let oldConfirm = await testElementAppears("screen.machines.confirm", in: window)
        XCTAssertNotNil(oldConfirm, "前提: 替わる前の「切り替える」の部品が取れた")
        // 材料を替え、文の目印が替わるのを待たずに、取っておいた部品を押す
        voice.startForScreen(restoreToInputLine: { _ in })
        defer { voice.cancel() }
        let activated = oldConfirm?.accessibilityActivate() ?? false
        XCTAssertTrue(activated, "前提: 古い部品が押せる（押せないなら、この試験は作れていない）")
        // 押した後の文が替わるまで、状態を見て待つ（時間では待たない）
        let newMessage = await waitUntil { findMarks("mark.screen.machines.confirm.message", in: window).first?.accessibilityLabel == "切り替えると、打ちかけの文字と録音が消えます" }
        XCTAssertTrue(newMessage, "押した後、新しい文の確かめが出たまま")
        XCTAssertEqual(app.screen.source, "a", "文が替わった後の「切り替える」では替わらない")
    }

    /// 確かめの行き先の PC が一覧から消えると、確かめも消え、同じ PC が戻っても確かめは復活しない
    func testConfirmDoesNotComeBackWhenItsTargetReturns() async throws {
        try await connectB()
        let (input, voice) = makeInputAndVoice()
        input.text = "打ちかけ"
        let window = try openMachines(input: input, voice: voice)
        defer { window.isHidden = true }
        let rowB = await testElementAppears("screen.machine.PC b", in: window)
        XCTAssertNotNil(rowB, "一覧の PC b の行が出る")
        let pressed = await testPress("screen.machine.PC b", in: window)
        XCTAssertTrue(pressed, "押せる")
        let shown = await testMarkAppears("mark.screen.machines.confirm", in: window)
        XCTAssertNotNil(shown, "前提: 確かめが出た")
        // 行き先が一覧から消える
        try app.removeMachine(id: "b")
        let gone = await waitUntil { !markShown("mark.screen.machines.confirm", in: window) && !markShown("mark.screen.machines.row.PC b", in: window) }
        XCTAssertTrue(gone, "行き先が消えると、確かめも消える")
        // 同じ PC が戻る
        _ = try await addOperable(app, world, machineOf("b"))
        let back = await waitUntil { markShown("mark.screen.machines.row.PC b", in: window) }
        XCTAssertTrue(back, "（前提）PC b が一覧へ戻った")
        var revived = false
        let until = ContinuousClock.now + .milliseconds(400)
        while ContinuousClock.now < until {
            if markShown("mark.screen.machines.confirm", in: window) { revived = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(revived, "同じ PC が戻っても、確かめは復活しない")
        XCTAssertEqual(app.screen.source, "a", "まだ替わらない")
    }

    /// 一覧を、題の帯の閉じる（ui.showMachines）で出し入れする、本物の親（ScreenView の一覧の入口と同じ条件）
    private struct ListHost: View {
        let app: AppModel
        let screen: ScreenModel
        let settings: SettingsModel
        let input: InputLineModel
        let voice: VoiceModel
        var body: some View {
            ZStack {
                if app.ui.showMachines {
                    MachineListSheet(app: app, screen: screen, settings: settings, input: input, voice: voice)
                }
            }
        }
    }
    // MARK: (k) 中身を送る画面のスクロールの決まり（絞り込みの一覧・ダイアログ）

    /// キーボードが出ているか（ScreenView が keyboard.onScreen を入れるのと同じ値を、ここで入れる）を、ふつうの窓に載せる
    private struct KeyboardSheetHost: View {
        let native: NativeUiModel
        let shown: Bool
        var body: some View {
            NativeSheet(native: native).id(native.shownID).environment(\.keyboardOnScreen, shown)
        }
    }

    /// 窓の中の UIScrollView の閉じ方を、深さ優先で全部集める
    private func scrollModes(in window: UIWindow) -> [UIScrollView.KeyboardDismissMode] {
        var out: [UIScrollView.KeyboardDismissMode] = []
        var stack: [UIView] = window.subviews
        while let view = stack.popLast() {
            if let scroll = view as? UIScrollView { out.append(scroll.keyboardDismissMode) }
            stack.append(contentsOf: view.subviews)
        }
        return out
    }

    /// 閉じ方が expected になるまで（最大1秒）待つ。SwiftUI は、修飾を窓の更新の中で UIKit へ写すので、すぐには替わらない
    private func waitForMode(_ expected: UIScrollView.KeyboardDismissMode, in window: UIWindow) async -> [UIScrollView.KeyboardDismissMode] {
        let deadline = ContinuousClock.now + .seconds(1)
        while true {
            let modes = scrollModes(in: window)
            if modes.contains(expected) || ContinuousClock.now >= deadline { return modes }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// 絞り込みの一覧が出ている窓で、キーボードの出ている・出ていないに応じた閉じ方が、一覧の UIScrollView に付く
    private func assertFilterMenuMode(shown: Bool, expected: UIScrollView.KeyboardDismissMode) async throws {
        let window = try mountForTest(KeyboardSheetHost(native: native, shown: shown))
        emitSignal(menuJSON(title: "絞り込み試験", items: ["alpha", "beta", "gamma"]))
        try await waitFor { self.native.menu?.filterable == true }
        let showsMenu = await testMarkAppears("mark.native.kind.menu", in: window)
        XCTAssertNotNil(showsMenu, "絞り込みの一覧が出る")
        let modes = await waitForMode(expected, in: window)
        XCTAssertTrue(modes.contains(expected), "一覧の閉じ方が \(expected) でない: \(modes)")
    }

    /// ダイアログ（本文を入れた ScrollView）も、同じ決まりで閉じ方が付く
    private func assertDialogMode(shown: Bool, expected: UIScrollView.KeyboardDismissMode) async throws {
        let window = try mountForTest(KeyboardSheetHost(native: native, shown: shown))
        emitSignal(dialogJSON(title: "閉じ方の試験"))
        try await waitFor { self.native.dialog != nil }
        let modes = await waitForMode(expected, in: window)
        XCTAssertTrue(modes.contains(expected), "ダイアログの閉じ方が \(expected) でない: \(modes)")
    }

    /// (k1) 絞り込みの一覧・キーボードが出ている: 送った時に閉じる（onDragWithAccessory = .immediately）
    func testFilterMenuListClosesOnSendWhenKeyboardShown() async throws {
        try await assertFilterMenuMode(shown: true, expected: .onDragWithAccessory)
    }

    /// (k2) 絞り込みの一覧・キーボードが出ていない: 指に合わせて閉じる（interactiveWithAccessory = .interactively）
    func testFilterMenuListFollowsFingerWhenKeyboardHidden() async throws {
        try await assertFilterMenuMode(shown: false, expected: .interactiveWithAccessory)
    }

    /// (k3) ダイアログ・キーボードが出ている: 送った時に閉じる
    func testDialogClosesOnSendWhenKeyboardShown() async throws {
        try await assertDialogMode(shown: true, expected: .onDragWithAccessory)
    }

    /// (k4) ダイアログ・キーボードが出ていない: 指に合わせて閉じる
    func testDialogFollowsFingerWhenKeyboardHidden() async throws {
        try await assertDialogMode(shown: false, expected: .interactiveWithAccessory)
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
