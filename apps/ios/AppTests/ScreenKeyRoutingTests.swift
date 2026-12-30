import XCTest
import SwiftUI
import PhotosUI
import UIKit
@testable import Ikesu
import IkesuCore
import IkesuFeatures
import IkesuLink
import IkesuProtocol

/// 本物の PC の画面（ScreenView）の中の外付けキーボードの出し分けの試験。
/// 短いシート・設定・写真の選ぶ画面が出ている間は、キーを PC へ送らず、閉じると送る。
/// 窓の中の HardwareKeyController を探し、偽のキーを pressesBegan に直接渡す。「待つ」は、状態を見る待ち（waitFor）。
/// 追加のキーの押し続けも、シートが出たら ScreenView が止める（指の動きそのものは AppTests からは作れないので、モデルの押しの口から始める）。
@MainActor final class ScreenKeyRoutingTests: XCTestCase {
    private var app: AppModel!
    private var world: World!
    private var link: FakeLink!
    private var models: ScreenModels!
    private var window: UIWindow!
    private var controller: HardwareKeyController!
    private var widthBox: WidthBox!   // 幅の区分（広い = パネルは右の列、狭い = シート）。試験の間ずっと生かす

    override func setUp() async throws {
        let (a, w) = startedApp()
        app = a
        world = w
        link = try await addOperableWithScreen(app, w, "a", terminal: FakeTerminal(w.rec))
        models = ScreenModels(app: app)
        let m = models!
        // 端末の本来の区分（iPhone は狭い、iPad は広い）。マウントの後に変えると、中身の組み方が変わって画面が作り直されるので、マウントの前に決める
        widthBox = WidthBox()
        // iPad は広い、iPhone は狭い（縦。試験の端末は縦）。窓の区分と一致することを、両方の端末で確かめた（402×874 は compact、1032×1376 は regular）
        widthBox.width = UIDevice.current.userInterfaceIdiom == .pad ? .regular : .compact
        window = try mountForTest(WidthHost(box: widthBox, content: ScreenView(app: app, screen: m.screen, keys: m.keys, input: m.input, native: m.native,
                                                                               files: m.files, panel: m.panel, viewer: m.viewer, voice: m.voice,
                                                                               touch: m.touch, settings: m.settings, pairing: m.pairing, models: m)))
        // 画面の入口（onAppear）と、外付けキーボードの部品が載るまで待つ（状態を見て待つ）
        let menu = await testMarkAppears("mark.screen.menu", in: window)
        XCTAssertNotNil(menu, "画面の入口（メニューの目印）が出る")
        try await waitFor { self.findController(self.window.rootViewController) != nil }
        controller = findController(window.rootViewController)
        XCTAssertNotNil(controller)
        // PC が画面を開いた（screen_open に応える screen_opened）。これで画面の番号が決まり、キーを送れる
        try await waitFor { link.sent.contains { $0["type"]?.stringValue == "screen_open" } }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(1), "terminal_reply": .bool(false)])))
        try await waitFor { app.screen.screenId == 1 }
        // 端末を選ぶ（端末を短く押した時と同じ入口）。選んだ後だけ、外付けキーは PC へ送られる
        controller.takeKeys()
        try await waitFor { self.models.input.terminalChosen }
        XCTAssertTrue(app.screen.acceptsUserInput, "画面が操作できる（土台の確認）")
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        controller = nil
        widthBox = nil
        models = nil
        link = nil
        world = nil
        app = nil
    }

    /// 載っている HardwareKeyController を、子の画面と、出ている画面の鎖から探す
    private func findController(_ vc: UIViewController?) -> HardwareKeyController? {
        guard let vc else { return nil }
        if let found = vc as? HardwareKeyController { return found }
        for child in vc.children {
            if let found = findController(child) { return found }
        }
        return findController(vc.presentedViewController)
    }

    /// 偽の接続へ送られた screen_input の数
    private func sentInputs() -> Int {
        link.sent.filter { $0["type"]?.stringValue == "screen_input" }.count
    }

    private func findTextField(_ view: UIView) -> UITextField? {
        if let field = view as? UITextField { return field }
        return view.subviews.lazy.compactMap { self.findTextField($0) }.first
    }

    /// 追加のキーを押し続けたまま PC 名の一覧が出たら、押し続けを止める（隠れたキーには、指を離した知らせが来ないことがある）。
    /// 入力欄にカーソルがある間も同じ（外付けキーの部品は、その間はキーを送っていないので、止める知らせを出さない）
    func testSheetStopsTheHeldExtraKey() async throws {
        // 入力欄にカーソルがある間、文字のキー（# など）は欄へ入る（PC へ送らない）。PC へ送り続けるキーとして、BKSP も見る
        let labels = [(false, "#"), (false, "BKSP"), (true, "BKSP")]
        let field = try XCTUnwrap(findTextField(window))
        window.makeKey()
        for (focused, label) in labels {
            let key = try XCTUnwrap(ExtraKeys.rows.joined().first { $0.label == label && KeyRepeat.repeats($0) })
            if focused {
                XCTAssertTrue(field.becomeFirstResponder(), "前提: 入力欄にカーソルが入る")
                try await waitFor { !self.models.input.terminalChosen }
            }
            let before = sentInputs()
            models.keys.touchDown(key, y: 0)
            XCTAssertEqual(sentInputs(), before + 1, "前提: 押した時に1打")
            // 押し続けが動いていることを見る（1回くり返すまで進める）
            try await waitFor { self.world.clock.advance(by: .milliseconds(50)); return self.sentInputs() >= before + 2 }
            app.setMachineListShown(true)
            try await waitFor { self.window.rootViewController?.presentedViewController != nil }
            for _ in 0..<200 { await Task.yield() }
            let stopped = sentInputs()
            for _ in 0..<10 {
                world.clock.advance(by: .milliseconds(100))
                for _ in 0..<200 { await Task.yield() }
            }
            XCTAssertEqual(sentInputs(), stopped, "一覧が出た後も、押し続けが送られた（入力欄 \(focused)）")
            app.setMachineListShown(false)
            try await waitFor { self.window.rootViewController?.presentedViewController == nil }
        }
    }

    // MARK: 追加のキーの文字を、編集している入力欄へ入れる（本物の欄で見る）

    /// 入力欄にカーソルを入れて、その欄を返す
    private func focusField() async throws -> UITextField {
        let field = try XCTUnwrap(findTextField(window))
        window.makeKey()
        XCTAssertTrue(field.becomeFirstResponder(), "前提: 入力欄にカーソルが入る")
        try await waitFor { !self.models.input.terminalChosen }
        return field
    }
    private func tapExtraKey(_ label: String) throws {
        let key = try XCTUnwrap(ExtraKeys.rows.joined().first { $0.label == label })
        models.keys.touchDown(key, y: 0)
        models.keys.touchUp()
    }

    func testSymbolKeyGoesIntoTheFocusedFieldAndTheRestCanBeTyped() async throws {
        let field = try await focusField()
        let before = sentInputs()
        try tapExtraKey("/")
        XCTAssertEqual(field.text, "/")
        field.insertText("compact")
        try await waitFor { self.models.input.text == "/compact" }
        XCTAssertEqual(sentInputs(), before, "Return まで、PC へは送らない")
        XCTAssertTrue(field.isFirstResponder, "キーを押しても、キーボードは閉じない")
        try await drawn()
        models.input.submit()
        XCTAssertEqual(sentInputs(), before + 1, "続きと一緒に、1回で送る")
        try await waitFor { (field.text ?? "").isEmpty }
    }

    /// 画面が描き直されるまで待つ（打った文字が、SwiftUI の側にも入る）
    private func drawn() async throws { try await Task.sleep(for: .milliseconds(60)) }

    /// 送信の指を離す前に、別の指で記号を押す（間に描き直しが入らない）: 送った文字は、欄に戻らない
    func testSymbolPressedOverTheHeldSubmitKeyDoesNotBringTheSentTextBack() async throws {
        let field = try await focusField()
        field.insertText("abc")
        try await drawn()
        let before = sentInputs()
        let submit = try XCTUnwrap(ExtraKeys.fixedRow.first { $0.main == .action(.submit) })
        let symbol = try XCTUnwrap(ExtraKeys.rows.joined().first { $0.label == "#" })
        models.keys.touchDown(submit, y: 0)
        models.keys.touchDown(symbol, y: 0)
        models.keys.touchUp()
        XCTAssertEqual(sentInputs(), before + 1, "送るのは、前の行の1回だけ")
        try await drawn()
        XCTAssertEqual(field.text, "#")
        XCTAssertEqual(models.input.text, "#")
    }

    /// 逆の順（記号を入れたすぐ後に送信。間に描き直しが入らない）: 送った文字は、欄に残らない
    func testSubmitRightAfterTheSymbolClearsTheField() async throws {
        let field = try await focusField()
        let before = sentInputs()
        try tapExtraKey("/")
        models.input.submit()
        XCTAssertEqual(sentInputs(), before + 1)
        try await drawn()
        XCTAssertEqual(field.text, "")
        field.insertText("abc")
        XCTAssertEqual(models.input.text, "abc", "次に打った文字に、送った / が付かない")
    }

    /// 途中で変換して記号を入れた時: 声の文字は末尾に足し、カーソルは記号の後ろのまま（続けて打つ文字が、末尾へ飛ばない）
    func testCursorStaysAfterTheSymbolWhenSpokenTextIsAppended() async throws {
        let field = try await focusField()
        field.insertText("ab")
        try await drawn()
        let middle = try XCTUnwrap(field.position(from: field.beginningOfDocument, offset: 1))
        field.selectedTextRange = field.textRange(from: middle, to: middle)
        field.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0))
        try await drawn()
        models.input.restore("こえ")
        try tapExtraKey("#")
        XCTAssertEqual(field.text, "aか#bこえ")
        try await drawn()
        try tapExtraKey("#")
        try await drawn()
        XCTAssertEqual(field.text, "aか##bこえ")
        XCTAssertEqual(models.input.text, "aか##bこえ")
    }

    /// カーソルが末尾にある時は、声の文字の後ろへ進む（続きを打てる）
    func testCursorFollowsSpokenTextWhenItWasAtTheEnd() async throws {
        let field = try await focusField()
        field.insertText("ab")
        try await drawn()
        models.input.restore("こえ")
        try await drawn()
        field.insertText("c")
        try await drawn()
        XCTAssertEqual(field.text, "abこえc")
        XCTAssertEqual(models.input.text, "abこえc")
    }

    /// 変換を確定した時に足した声の文字が、欄にも見える（見えないまま Return で送らない）
    func testSpokenTextAddedWhenTheCompositionIsConfirmedIsVisible() async throws {
        let field = try await focusField()
        field.setMarkedText("へんかん", selectedRange: NSRange(location: 4, length: 0))
        try await drawn()
        models.input.restore("こえ")
        field.insertText("変換")   // 候補を選んだ時と同じ（変換の文字が、選んだ文字に替わる）
        XCTAssertEqual(models.input.text, "変換こえ")
        try await drawn()
        XCTAssertEqual(field.text, "変換こえ")
        XCTAssertEqual(models.input.text, "変換こえ")
    }

    func testSymbolKeyIsSentAtOnceAfterTheKeyboardCloses() async throws {
        let field = try await focusField()
        try tapExtraKey("/")
        controller.takeKeys()   // キーボードを閉じる・端末を押す、と同じ道
        try await waitFor { !field.isFirstResponder }
        let before = sentInputs()
        try tapExtraKey("/")
        XCTAssertEqual(sentInputs(), before + 1, "閉じた後は、今までどおり、すぐ PC へ送る")
        XCTAssertEqual(models.input.text, "/", "欄に残した文字は、そのまま")
    }

    func testSymbolKeyGoesToTheCursorAndReplacesTheSelection() async throws {
        let field = try await focusField()
        field.insertText("ab")
        try await waitFor { self.models.input.text == "ab" }
        let middle = try XCTUnwrap(field.position(from: field.beginningOfDocument, offset: 1))
        field.selectedTextRange = field.textRange(from: middle, to: middle)
        try tapExtraKey("|")
        try await waitFor { self.models.input.text == "a|b" }
        for _ in 0..<50 { await Task.yield() }
        window.layoutIfNeeded()
        let cursor = try XCTUnwrap(field.selectedTextRange)
        XCTAssertEqual(field.offset(from: field.beginningOfDocument, to: cursor.start), 2, "カーソルは、入れた文字の後ろ（末尾へ飛ばない）")
        field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: field.endOfDocument)
        try tapExtraKey("$")
        try await waitFor { self.models.input.text == "$" }
    }

    /// 日本語の変換の途中: 見えている文字で確定してから入る。待っていた声の文字も消えない
    func testSymbolKeyDuringCompositionKeepsTheComposedAndSpokenText() async throws {
        let field = try await focusField()
        for spoken in [nil, "こえ"] as [String?] {
            field.setMarkedText("へんかん", selectedRange: NSRange(location: 4, length: 0))
            try await waitFor { self.models.input.composing && self.models.input.text == "へんかん" }
            if let spoken { models.input.restore(spoken) }
            let before = sentInputs()
            try tapExtraKey("/")
            let want = "へんかん/" + (spoken ?? "")
            try await waitFor { self.models.input.text == want && field.text == want }
            try await drawn()
            XCTAssertEqual(models.input.text, want)
            XCTAssertEqual(field.text, want)
            XCTAssertNil(field.markedTextRange, "変換は終わっている")
            XCTAssertFalse(models.input.composing)
            XCTAssertEqual(sentInputs(), before)
            try await drawn()
            models.input.submit()
            try await waitFor { (field.text ?? "").isEmpty }
        }
    }

    /// 1打（押して、離す）。送るかどうかは、部品が pressesBegan で決める
    /// 今の窓の外付けキーの部品で押す。部品が無ければ失敗（古い部品へ打たない）
    private func press() throws {
        let set: Set<UIPress> = [FakeKeyPress(key: fakeKey("a", usage: .keyboardA))]
        let current = try XCTUnwrap(findController(window.rootViewController), "今の窓に外付けキーの部品がある")
        current.pressesBegan(set, with: nil)
        current.pressesEnded(set, with: nil)
    }

    /// 送られるはずの所で使う: 今の部品が第一応答者になるまで待ってから押す
    private func pressWhenReady() async throws {
        try await waitFor { self.currentController()?.isFirstResponder == true }
        try press()
    }

    /// 今の窓の外付けキーの部品（画面が作り直された後も、今のものを探す）
    private func currentController() -> HardwareKeyController? {
        findController(window.rootViewController)
    }

    /// 機械の鍵を解く（顔・指紋の署名 → 通った → 画面を開き直す。PC が screen_opened で応える）
    private func unlockMachineAndReopenScreen() async throws {
        let signed = world.key.signing.calls
        let operates = link.sent.filter { $0["type"]?.stringValue == "operate" }.count
        app.unlockTapped()
        // 認証し直す前の operate が1つ増え、待っている（awaitingOperateOK）になってから、operate_ok を返す
        try await waitFor { self.world.key.signing.calls == signed + 1
            && self.link.sent.filter { $0["type"]?.stringValue == "operate" }.count == operates + 1
            && self.app.connections.sources["a"]?.auth == .awaitingOperateOK }
        link.emit(.message(jmsg("operate_ok")))
        try await waitFor { self.app.connections.sources["a"]?.auth == .operable }
        // 機械の鍵で画面が閉じている（番号が無い）。開け直すと、アプリが screen_open を送っている。PC がそれに応える（setUp と同じ手順）
        try await waitFor { self.link.sent.last?["type"]?.stringValue == "screen_open" }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(2), "terminal_reply": .bool(false)])))
        try await waitFor { self.app.screen.screenId == 2 }
    }

    /// 写真の選ぶ画面が、出ている鎖の中にあるか
    private func pickerIsPresented() -> Bool {
        var current = window.rootViewController
        while let vc = current {
            if vc is PHPickerViewController { return true }
            for child in vc.children where child is PHPickerViewController { return true }
            current = vc.presentedViewController
        }
        return false
    }

    /// 判断待ちの1件（一覧の項目）。読み上げ・キーの試験で使う
    private func decision(_ id: String, locked: Bool = false) -> JSONValue {
        .object([
            "id": .string(id), "title": .string("題 \(id)"), "notify": .bool(true),
            "options": .array([.object(["id": .string("o1"), "label": .string("L1")])]),
            "allow_text": .bool(true), "multi_select": .bool(false), "media_items": .array([]),
            "location": .string("場所 \(id)"), "kind": .string("agent_prompt"),
            "locked": .bool(locked), "offline_readonly": .bool(false),
        ])
    }

    /// 判断待ちを入れて、先頭を開く（この画面の DecisionsPanel。幅は今の箱の幅で出る）。詳細の目印が出るまで待つ
    private func showDecision(_ items: [JSONValue]) async throws {
        link.emit(.message(jmsg("snapshot", ["decisions": .array(items)])))
        try await waitFor { self.app.store.items.count == items.count }
        app.setDecisionsShown(true)
        models.panel.open(id: app.store.items[0].id)
        let answer = await testMarkAppears("mark.decisions.answer", in: window)
        XCTAssertNotNil(answer, "判断待ちの詳細が出ている")
    }

    /// 窓の中の、コメントの UITextView（深さ優先）
    private func findCommentView() -> UITextView? {
        var stack: [UIView] = window.subviews
        while let view = stack.popLast() {
            if let text = view as? UITextView { return text }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }

    /// 広い幅で判断待ちを開いた後も、押したキーは PC へ1件届く（対照: 開く前も届く）
    func testOpeningDetailBesideTerminalKeepsHardwareKeysGoingToThePC() async throws {
        let before = sentInputs()
        try await pressWhenReady()
        XCTAssertEqual(sentInputs(), before + 1, "対照: 開く前は、PC へ1件届く")
        widthBox.width = .regular
        try await showDecision([decision("d0")])
        XCTAssertFalse(app.ui.compactWidth, "前提: 広い幅で、パネルは右の列")
        let shown = sentInputs()
        try await pressWhenReady()
        XCTAssertEqual(sentInputs(), shown + 1, "広い幅で判断待ちを開いた後も、1件届く")
    }

    /// コメントの欄で編集を始めると、押したキーは PC へ届かない（対照: 欄から出ると、また届く）
    func testCommentEditingKeepsHardwareKeysAwayFromThePCAfterDetailOpens() async throws {
        widthBox.width = .regular
        try await showDecision([decision("d0")])
        let view = try XCTUnwrap(findCommentView(), "対照: コメントの欄がある")
        let open = sentInputs()
        try await pressWhenReady()
        XCTAssertEqual(sentInputs(), open + 1, "対照: 編集の前は、PC へ届く")
        XCTAssertTrue(view.becomeFirstResponder(), "前提: コメントの欄に入力が入る")
        try await waitFor { self.app.ui.commentFocused }
        let editing = sentInputs()
        try press()
        XCTAssertEqual(sentInputs(), editing, "コメントの編集の間は、PC へ届かない")
        XCTAssertTrue(view.resignFirstResponder())
        try await waitFor { !self.app.ui.commentFocused }
        // 欄から出た直後（端末をまだ選んでいない）は、PC へ届かない
        let leftEdit = sentInputs()
        try press()
        XCTAssertEqual(sentInputs(), leftEdit, "コメントの欄から出た直後は、端末を選ぶまで PC へ届かない")
        // 欄から出ただけでは、キーの口は開かない（端末を押す・キーボードを閉じる、で開く）。対照として、端末を押してから見る
        controller.takeKeys()
        try await waitFor { self.controller.canBecomeFirstResponder }
        let left = sentInputs()
        try await pressWhenReady()
        XCTAssertEqual(sentInputs(), left + 1, "端末を押した後は、また届く")
    }

    /// 狭い幅（シート）で判断待ちが出ている間は届かず、閉じると届く
    func testNarrowSheetDetailStopsHardwareKeys() async throws {
        widthBox.width = .compact
        try await showDecision([decision("d0")])
        let sheet = await settle { self.window.rootViewController?.presentedViewController != nil }
        XCTAssertTrue(sheet, "前提: 狭い幅では、判断待ちがシートで出ている")
        let shown = sentInputs()
        try press()
        XCTAssertEqual(sentInputs(), shown, "シートの間は、PC へ届かない")
        app.setDecisionsShown(false)
        try await waitFor { self.window.rootViewController?.presentedViewController == nil }
        try await waitFor { self.controller.canBecomeFirstResponder }   // 送る判断になるまで待つ（端末は押さない）
        await settle()
        let closed = sentInputs()
        try await pressWhenReady()
        XCTAssertEqual(sentInputs(), closed + 1, "閉じたら、届く")
    }

    /// 判断待ちが見出しだけになった（鍵がかかった）前後で、キーの届き方は変わらない（対照: 前も届く）
    func testHeadingOnlyChangeKeepsKeyRouting() async throws {
        widthBox.width = .regular
        try await showDecision([decision("d0")])
        let before = sentInputs()
        try await pressWhenReady()
        XCTAssertEqual(sentInputs(), before + 1, "対照: 見出しだけになる前は、届く")
        link.emit(.message(jmsg("snapshot", ["decisions": .array([decision("d0", locked: true)])])))
        try await waitFor { self.models.panel.detail?.locked == true }
        let after = sentInputs()
        try await pressWhenReady()
        XCTAssertEqual(sentInputs(), after + 1, "見出しだけになっても、前と同じく届く")
    }

    /// 機械の鍵がかかると（PC の operate_expired の通知だけで）詳細が閉じる。施錠の間に打っても PC へ0件。解錠の後は、今の窓の部品が第一応答者になってから打つと届く
    func testMachineLockClosingDetailKeepsKeyRouting() async throws {
        widthBox.width = .regular   // 広い幅（PC の画面と横に並ぶ）
        try await showDecision([decision("d0")])
        let open = sentInputs()
        try await pressWhenReady()
        XCTAssertEqual(sentInputs(), open + 1, "対照: 閉じる前は、届く")
        // 試験が閉じるのではなく、施錠の通知だけで詳細が閉じる
        link.emit(.message(jmsg("operate_expired")))
        try await waitFor { self.models.panel.detail == nil }
        let locked = sentInputs()
        try press()
        XCTAssertEqual(sentInputs(), locked, "施錠の間は、打っても PC へ届かない")
        try await unlockMachineAndReopenScreen()
        try await waitFor { self.currentController()?.isFirstResponder == true }
        let after = sentInputs()
        try await pressWhenReady()
        XCTAssertEqual(sentInputs(), after + 1, "解錠の後、第一応答者になってから打つと届く")
    }

    /// コメントを編集中に機械の鍵がかかり、解かれても、端末を押すまで送らない（選び直しが要る）。端末を押すと届く
    func testLockWhileEditingCommentNeedsTerminalTapAfterUnlock() async throws {
        widthBox.width = .regular   // 広い幅（コメントの編集中は、キーを PC へ送らない）
        try await showDecision([decision("d0")])
        let view = try XCTUnwrap(findCommentView(), "対照: コメントの欄がある")
        window.makeKey()
        XCTAssertTrue(view.becomeFirstResponder(), "前提: コメントの編集を始める")
        try await waitFor { self.app.ui.commentFocused }
        link.emit(.message(jmsg("operate_expired")))
        try await waitFor { self.models.panel.detail == nil }
        try await unlockMachineAndReopenScreen()
        await settle()
        let before = sentInputs()
        try press()
        XCTAssertEqual(sentInputs(), before, "編集の後の解錠では、端末を押すまで届かない")
        currentController()?.takeKeys()
        try await waitFor { self.currentController()?.isFirstResponder == true }
        let tapped = sentInputs()
        try await pressWhenReady()
        XCTAssertEqual(sentInputs(), tapped + 1, "端末を押した後は届く")
    }

    /// 何も出ていない時は、外付けキーを PC へ送る（以降の試験の基準）
    func testHardwareKeySendsWhenNothingIsShown() async throws {
        let before = sentInputs()
        try await pressWhenReady()
        XCTAssertEqual(sentInputs(), before + 1, "何も出ていない画面では、1通送る")
    }

    /// PC 名の一覧（短いシート）が出ている間は送らず、閉じると送る
    func testShortSheetStopsHardwareKeysUntilClosed() async throws {
        app.setMachineListShown(true)
        try await waitFor { app.overlayHost == .waiting }
        await settle()
        let shown = sentInputs()
        try press()
        XCTAssertEqual(sentInputs(), shown, "短いシートが出ている間は、PC へ送らない")

        app.setMachineListShown(false)
        try await waitFor { app.overlayHost == .root }
        controller.takeKeys()
        try await waitFor { self.models.input.terminalChosen }
        await settle()
        let closed = sentInputs()
        try await pressWhenReady()
        XCTAssertEqual(sentInputs(), closed + 1, "閉じたら、また送る")
    }

    /// 設定が出ている間は送らず、閉じると送る
    func testSettingsStopHardwareKeysUntilClosed() async throws {
        app.openSettings()
        try await waitFor { app.overlayHost == .settings }
        await settle()
        let shown = sentInputs()
        try press()
        XCTAssertEqual(sentInputs(), shown, "設定が出ている間は、PC へ送らない")

        app.closeSettings()
        try await waitFor { app.overlayHost == .root }
        controller.takeKeys()
        try await waitFor { self.models.input.terminalChosen }
        await settle()
        let closed = sentInputs()
        try await pressWhenReady()
        XCTAssertEqual(sentInputs(), closed + 1, "設定を閉じたら、また送る")
    }

    /// 写真の選ぶ画面が出ている間は送らない（写真を送る入口と同じ道で出す）
    func testPickerStopsHardwareKeysWhilePresented() async throws {
        models.touch.onPickPhoto?()
        try await waitFor { app.overlayHost == .waiting }
        try await waitFor { self.pickerIsPresented() }
        await settle()
        let shown = sentInputs()
        try press()
        XCTAssertEqual(sentInputs(), shown, "選ぶ画面が出ている間は、PC へ送らない")
    }

    /// 画面に何も出ていなくても、送り先が無い（画面が閉じている）時は送らない（操作できない）
    func testNothingIsSentWhenNoScreenIsOpen() async throws {
        link.emit(.message(jmsg("screen_closed", ["screen": .int(1)])))
        try await waitFor { link.sent.contains { $0["type"]?.stringValue == "screen_open" } && app.screen.screenId == nil }
        await settle()
        let before = sentInputs()
        try press()
        XCTAssertEqual(sentInputs(), before, "画面が開いていない間は、外付けキーを送らない")
    }
}
