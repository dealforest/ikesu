import XCTest
import IkesuCore
import IkesuLink
import IkesuFeatures

/// 端末の入力欄を編集している間の、追加のキーの文字（/ など と「/clear」）。すぐ送らず、欄のカーソルの所へ入れる（ExtraKeysModel の頭の決まりの (3')）
@MainActor final class ExtraKeysIntoFieldTests: XCTestCase {
    /// 欄の作り物。本物と同じく、打つとその場で line.text が変わり、line.text を変えただけでは欄（shown）は変わらない
    private final class FakeField: InputField {
        weak var line: InputLineModel?
        var editing = true
        var cursor: Int?   // nil = 末尾
        var inserted: [String] = []
        var shown = ""
        func show(_ text: String) { shown = text }
        /// 入れる前に、変換を確定する（本物は、確定した知らせが、入れるより先に届く）
        var endsComposition = false
        func insertAtCursor(_ s: String) {
            inserted.append(s)
            guard let line else { return }
            var chars = Array(shown)
            if endsComposition { line.compositionChanged(false) }
            chars.insert(contentsOf: Array(s), at: cursor ?? chars.count)
            shown = String(chars)
            line.text = shown
        }
    }
    private struct Fixture {
        let app: AppModel
        let w: World
        let link: FakeLink
        let keys: ExtraKeysModel
        let line: InputLineModel
        let field: FakeField
    }

    /// 画面が開いて、欄を編集している状態
    private func typing() async throws -> Fixture {
        let (app, w, link) = try await openedScreen()
        let keys = ExtraKeysModel(app: app)
        let line = InputLineModel(app: app, keys: keys)
        let field = FakeField()
        field.line = line
        line.field = field
        return Fixture(app: app, w: w, link: link, keys: keys, line: line, field: field)
    }

    private func sent(_ link: FakeLink) -> [Data] {
        link.sent.compactMap { m -> Data? in
            guard m["type"]?.stringValue == "screen_input", let s = m["data"]?.stringValue else { return nil }
            return Data(base64Encoded: s)
        }
    }

    private func key(_ label: String) throws -> ExtraKey {
        try XCTUnwrap((ExtraKeys.rows.joined() + ExtraKeys.fixedRow).first { $0.label == label }, "キー \(label) がある")
    }
    private func key(_ label: String, in row: [ExtraKey]) throws -> ExtraKey { try XCTUnwrap(row.first { $0.label == label }) }
    private func tap(_ keys: ExtraKeysModel, _ key: ExtraKey) { keys.touchDown(key, y: 0); keys.touchUp() }
    private func flick(_ keys: ExtraKeysModel, _ key: ExtraKey) { keys.touchDown(key, y: 0); keys.touchMoved(y: -40); keys.touchUp() }

    // MARK: 欄へ入る物

    func testEveryTextKeyGoesIntoTheFieldAndNothingIsSent() async throws {
        let f = try await typing()
        for label in ["|", "$", "/", "#", "@", "\\", "!", "~"] { tap(f.keys, try key(label)) }
        flick(f.keys, try key("~"))
        flick(f.keys, try key("/"))
        XCTAssertEqual(f.line.text, "|$/#@\\!~^/clear", "押した順に、欄へ入る")
        XCTAssertEqual(sent(f.link), [], "PC へは、まだ何も送らない")
    }

    func testSlashThenTypingIsSentAsOneLine() async throws {
        let f = try await typing()
        tap(f.keys, try key("/"))
        f.line.changed("/")          // 画面の onChange
        f.line.text = "/compact"
        f.line.changed("/compact")
        XCTAssertEqual(sent(f.link), [], "Return まで送らない")
        f.line.submit()
        XCTAssertEqual(sent(f.link), [Data("/compact".utf8)], "1回で、続きまで届く")
        XCTAssertEqual(f.line.text, "")
    }

    func testKeyIsInsertedAtTheCursor() async throws {
        let f = try await typing()
        f.field.shown = "ab"; f.line.text = "ab"; f.line.changed("ab")
        f.field.cursor = 1
        tap(f.keys, try key("|"))
        XCTAssertEqual(f.line.text, "a|b")
    }

    func testHeldTextKeyRepeatsInTheFieldAndStopsWhenEditingEnds() async throws {
        let f = try await typing()
        f.keys.touchDown(try key("#"), y: 0)
        XCTAssertEqual(f.line.text, "#", "押した時に1つ")
        try await waitFor { f.w.clock.advance(by: .milliseconds(50)); return f.field.inserted.count >= 3 }
        f.field.editing = false   // 押している間に、キーボードが閉じた
        let text = f.line.text
        XCTAssertEqual(text, String(repeating: "#", count: f.field.inserted.count), "前提: 入れた数だけ並ぶ")
        await runClock(f)
        XCTAssertEqual(f.line.text, text, "閉じた後は、欄に増えない")
        XCTAssertEqual(sent(f.link), [], "閉じた後のくり返しが、PC へ流れない")
        f.field.editing = true   // 押したまま、また開いた
        await runClock(f)
        XCTAssertEqual(f.line.text, text, "古い押し続けは、再開しない")
        f.keys.touchUp()
    }

    /// 1秒ぶん時計を進める（くり返しが動いていれば、何回も打つ長さ）
    private func runClock(_ f: Fixture) async {
        for _ in 0..<10 { f.w.clock.advance(by: .milliseconds(100)); for _ in 0..<50 { await Task.yield() } }
    }

    func testHeldTextKeyStopsWhenSomethingCoversTheFieldAndWhenTheMachineChanges() async throws {
        for cover in [true, false] {
            let f = try await typing()
            f.keys.touchDown(try key("#"), y: 0)
            try await waitFor { f.w.clock.advance(by: .milliseconds(50)); return f.field.inserted.count >= 2 }
            if cover { f.line.stopped = true } else { f.keys.selectedMachineChanged(to: "b") }
            let count = f.field.inserted.count
            await runClock(f)
            XCTAssertEqual(f.field.inserted.count, count, "欄への追加が止まる（覆い \(cover)）")
            XCTAssertEqual(sent(f.link), [], "PC へも流れない（覆い \(cover)）")
            f.keys.touchUp()
        }
    }

    /// 送信の指を離す前に、別の指で記号を押す: 前の行だけが送られ、欄には記号だけが残る（送った文字は戻らない）
    func testSymbolPressedOverTheHeldSubmitKeyDoesNotBringTheSentTextBack() async throws {
        let f = try await typing()
        f.keys.onAction = { if $0 == .submit { f.line.submit() } }
        f.field.shown = "abc"; f.line.text = "abc"; f.line.changed("abc")
        f.keys.touchDown(try key("⏎", in: ExtraKeys.fixedRow), y: 0)
        f.keys.touchDown(try key("#"), y: 0)
        f.keys.touchUp()
        XCTAssertEqual(sent(f.link), [Data("abc".utf8)])
        XCTAssertEqual(f.line.text, "#")
        XCTAssertEqual(f.field.shown, "#")
    }

    func testSymbolRightAfterSpokenTextKeepsBoth() async throws {
        let f = try await typing()
        f.line.restore("こえ")
        tap(f.keys, try key("/"))
        XCTAssertEqual(f.line.text, "こえ/")
        XCTAssertEqual(f.field.shown, "こえ/")
    }

    /// つながっていない・鍵がかかっている間も、欄には打てる（キーボードで打つのと同じ）。送れない知らせは出さない
    func testInsertsWithoutASendTargetAndWithoutAToast() async throws {
        let (app, _) = startedApp()
        let keys = ExtraKeysModel(app: app)
        let line = InputLineModel(app: app, keys: keys)
        let field = FakeField()
        field.line = line
        line.field = field
        XCTAssertNil(app.screen.currentTarget(), "前提: 送り先が無い")
        tap(keys, try key("/"))
        XCTAssertEqual(line.text, "/")
        XCTAssertNil(app.ui.toast)
    }

    // MARK: 今までどおり、すぐ送る物

    func testOtherKeysAreStillSentAtOnceWhileEditing() async throws {
        let f = try await typing()
        tap(f.keys, try key("ESC"))
        tap(f.keys, try key("TAB"))
        tap(f.keys, try key("↓"))
        tap(f.keys, try key("BKSP"))
        tap(f.keys, try key("^T"))
        flick(f.keys, try key("CTRL"))
        XCTAssertEqual(sent(f.link), [Data([0x1B]), Data([0x09]), Data("\u{1B}[B".utf8), Data([0x7F]), Data([20]), Data([3])])
        XCTAssertEqual(f.field.inserted, [], "欄には入れない")
    }

    func testTextKeysAreSentAtOnceWhenNotEditing() async throws {
        let f = try await typing()
        f.field.editing = false
        tap(f.keys, try key("/"))
        tap(f.keys, try key("#"))
        flick(f.keys, try key("/"))
        XCTAssertEqual(sent(f.link), ["/", "#", "/clear"].map { Data($0.utf8) })
        XCTAssertEqual(f.line.text, "")
    }

    func testTextKeysAreSentAtOnceWhileSomethingCoversTheField() async throws {
        let f = try await typing()
        f.line.stopped = true
        tap(f.keys, try key("#"))
        XCTAssertEqual(f.field.inserted, [])
        XCTAssertEqual(sent(f.link), [Data("#".utf8)])
    }

    // MARK: 修飾キー

    func testWaitingModifierMakesTheCharacterAShortcut() async throws {
        let f = try await typing()
        tap(f.keys, try key("CTRL"))
        tap(f.keys, try key("\\"))
        XCTAssertEqual(sent(f.link), [Data([0x1C])], "CTRL の後の1文字は、欄に打った時と同じく、付けてすぐ送る")
        XCTAssertEqual(f.keys.pendingMods, [])
        XCTAssertEqual(f.line.text, "")
    }

    /// 1打目は CTRL が付いて PC へ行く。押し続けても、2打目から欄へ流れない
    func testHeldShortcutDoesNotSpillIntoTheField() async throws {
        let f = try await typing()
        tap(f.keys, try key("CTRL"))
        f.keys.touchDown(try key("\\"), y: 0)
        await runClock(f)
        f.keys.touchUp()
        XCTAssertEqual(sent(f.link), [Data([0x1C])])
        XCTAssertEqual(f.field.inserted, [])
    }

    func testWaitingModifierStaysWhenClearGoesIntoTheField() async throws {
        let f = try await typing()
        tap(f.keys, try key("CTRL"))
        flick(f.keys, try key("/"))
        XCTAssertEqual(f.line.text, "/clear")
        XCTAssertEqual(sent(f.link), [])
        XCTAssertEqual(f.keys.pendingMods, .ctrl, "1文字でない物には付けない。残す")
    }

    /// 欄の知らせ（onChange）が届く前に CTRL を押しても、キーで入れた文字を、打った1文字と取り違えない
    func testInsertedCharacterIsNotTakenAsTypedWhenCtrlIsPressedRightAfter() async throws {
        let f = try await typing()
        tap(f.keys, try key("/"))
        tap(f.keys, try key("CTRL"))
        f.line.changed("/")
        XCTAssertEqual(sent(f.link), [])
        XCTAssertEqual(f.line.text, "/")
        XCTAssertEqual(f.keys.pendingMods, .ctrl)
    }

    /// CTRL の後に打った1文字の知らせ（onChange）が届く前に「/clear」を入れても、その1文字は Ctrl 付きで送られ、CTRL は次の文字へ残らない
    func testCharacterTypedAfterCtrlIsSettledBeforeClearGoesIn() async throws {
        let f = try await typing()
        tap(f.keys, try key("CTRL"))
        f.keys.touchDown(try key("/"), y: 0)
        f.field.shown = "c"; f.line.text = "c"   // 外付けキーで c。画面の onChange はまだ
        f.keys.touchMoved(y: -40)
        f.keys.touchUp()
        f.line.changed(f.line.text)
        XCTAssertEqual(sent(f.link), [Data([3])])
        XCTAssertEqual(f.keys.pendingMods, [])
        XCTAssertEqual(f.line.text, "/clear")
        XCTAssertEqual(f.field.shown, "/clear")
    }

    /// モデルが欄の文字を変えた時は、いつも、その場で欄に写す（送った・CTRL を付けて送った・PC を替えた）
    func testTheFieldFollowsTheModelAtOnce() async throws {
        let f = try await typing()
        tap(f.keys, try key("/"))
        f.line.submit()
        XCTAssertEqual(f.field.shown, "", "送った")
        tap(f.keys, try key("CTRL"))
        f.field.shown = "c"; f.line.text = "c"; f.line.changed("c")
        XCTAssertEqual(f.field.shown, "", "CTRL を付けて送った")
        tap(f.keys, try key("/"))
        f.line.selectedMachineChanged(to: "b")
        XCTAssertEqual(f.field.shown, "", "PC を替えた")
    }

    // MARK: 押している間に、行き先が替わる

    func testKeyboardClosingWhilePressedDropsTheKey() async throws {
        let f = try await typing()
        f.keys.touchDown(try key("/"), y: 0)
        f.field.editing = false
        f.keys.touchUp()
        XCTAssertEqual(sent(f.link), [], "欄へ入れるつもりの文字を、PC へ送らない")
        XCTAssertEqual(f.line.text, "")
    }

    func testKeyboardOpeningWhilePressedDropsTheKey() async throws {
        let f = try await typing()
        f.field.editing = false
        f.keys.touchDown(try key("/"), y: 0)
        f.field.editing = true
        f.keys.touchUp()
        XCTAssertEqual(sent(f.link), [])
        XCTAssertEqual(f.line.text, "")
    }

    // MARK: 声の文字

    func testSpokenTextWaitingForTheCompositionIsKept() async throws {
        let f = try await typing()
        f.field.shown = "へんかん"; f.line.text = "へんかん"; f.line.changed("へんかん")
        f.line.compositionChanged(true)
        f.line.restore("こえ")
        f.field.endsComposition = true
        tap(f.keys, try key("/"))
        XCTAssertEqual(f.line.text, "へんかん/こえ", "声の文字は、消えずに末尾へ足される")
        XCTAssertEqual(f.field.shown, "へんかん/こえ", "欄にも見える")
        f.line.compositionChanged(false)
        XCTAssertEqual(f.line.text, "へんかん/こえ", "2回は足さない")
    }

    func testSpokenTextKeepsWaitingWhenTheCompositionGoesOn() async throws {
        let f = try await typing()
        f.line.compositionChanged(true)
        f.line.restore("こえ")
        tap(f.keys, try key("/"))
        XCTAssertEqual(f.line.text, "/")
        f.line.compositionChanged(false)
        XCTAssertEqual(f.line.text, "/こえ")
    }

    func testInsertingEndsTheSpokenTextNote() async throws {
        let f = try await typing()
        f.line.restore("こえ")
        XCTAssertEqual(f.line.lastSpoken, "こえ", "前提")
        tap(f.keys, try key("/"))
        XCTAssertNil(f.line.lastSpoken, "欄の続きが変わった")
    }
}
