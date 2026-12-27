import XCTest
import IkesuProtocol
import IkesuCore
import IkesuLink
import IkesuFeatures

/// 追加のキーの押し方（押す・離す・はじく・くり返す）と、外付けキー、修飾キーの付け外し。時間は FakeClock で進める
@MainActor final class ExtraKeysModelTests: XCTestCase {
    private struct Fixture {
        let app: AppModel
        let w: World
        let link: FakeLink
        let keys: ExtraKeysModel
        let term: FakeTerminal
    }

    /// 画面が開いて操作できる状態
    private func operable() async throws -> Fixture {
        let (app, w) = startedApp()
        let term = FakeTerminal(w.rec)
        let link = try await addOperableWithScreen(app, w, "a", terminal: term)
        return Fixture(app: app, w: w, link: link, keys: ExtraKeysModel(app: app), term: term)
    }

    /// 画面が無い（PC が無い）状態
    /// 試験の間、AppModel を生かしておく（モデルは弱く持つ）
    private var kept: AppModel?
    private func unopened() -> (AppModel, World, ExtraKeysModel) {
        let (app, w) = startedApp()
        kept = app
        return (app, w, ExtraKeysModel(app: app))
    }

    /// 送った screen_input の中身（バイト）の並び
    private func inputs(_ link: FakeLink) -> [Data] {
        link.sent.compactMap { m -> Data? in
            guard m["type"]?.stringValue == "screen_input", let s = m["data"]?.stringValue else { return nil }
            return Data(base64Encoded: s)
        }
    }

    private let a = ExtraKey(label: "a", main: .text("a"))
    private let ctrl = ExtraKey(label: "CTRL", main: .modifier(.ctrl))
    private let popupKey = ExtraKey(label: "a", main: .text("a"), popupLabel: "A", popup: .text("A"))
    private let arrow = ExtraKey(label: "↑", main: .code(.up, mods: []))
    private let plain = ExtraKey(label: "x", main: .bytes(Data([0x78])))   // くり返さない: 離した時に送る

    // MARK: 修飾キー

    func testModifierToggleIsNotSentAndTogglesOnEachTap() async throws {
        let f = try await operable()
        f.keys.touchDown(ctrl, y: 0); f.keys.touchUp()
        XCTAssertEqual(f.keys.pendingMods, .ctrl, "一回目で CTRL が付く")
        XCTAssertTrue(inputs(f.link).isEmpty, "修飾キーの押しては送らない")
        f.keys.touchDown(ctrl, y: 0); f.keys.touchUp()
        XCTAssertEqual(f.keys.pendingMods, [], "もう一回で外れる")
    }

    func testModifiersStackAndNextTextUsesThem() async throws {
        let f = try await operable()
        f.keys.touchDown(ExtraKey(label: "SHIFT", main: .modifier(.shift)), y: 0); f.keys.touchUp()
        f.keys.touchDown(ctrl, y: 0); f.keys.touchUp()
        XCTAssertEqual(f.keys.pendingMods, [.shift, .ctrl], "重ねられる")
        f.keys.touchDown(a, y: 0); f.keys.touchUp()
        XCTAssertEqual(inputs(f.link), [KeyBytes.text("a", mods: [.shift, .ctrl])], "次の一打に付き、外れる")
        XCTAssertEqual(f.keys.pendingMods, [], "送れた時に外れる")
    }

    func testTakeModsReturnsAndClears() async throws {
        let f = try await operable()
        f.keys.touchDown(ctrl, y: 0); f.keys.touchUp()
        XCTAssertEqual(f.keys.takeMods(), .ctrl)
        XCTAssertEqual(f.keys.pendingMods, [], "取り出すと空になる")
    }

    // MARK: 送る

    func testNonRepeatKeySendsOnRelease() async throws {
        let f = try await operable()
        f.keys.touchDown(plain, y: 0)
        XCTAssertTrue(inputs(f.link).isEmpty, "押した時点では送らない")
        f.keys.touchUp()
        XCTAssertEqual(inputs(f.link), [Data([0x78])])
    }

    func testRepeatableTextKeySendsOnDown() async throws {
        let f = try await operable()
        f.keys.touchDown(a, y: 0)
        XCTAssertEqual(inputs(f.link), [Data("a".utf8)], "くり返すキーは、押した時に打つ")
        f.keys.touchUp()
        XCTAssertEqual(inputs(f.link).count, 1, "離しても二回は打たない")
    }

    func testFailedSendKeepsModifierAndShowsToast() async throws {
        let (app, _, keys) = unopened()
        keys.touchDown(ctrl, y: 0); keys.touchUp()
        keys.touchDown(a, y: 0); keys.touchUp()
        XCTAssertEqual(keys.pendingMods, .ctrl, "送れなかった時は、修飾キーを残す")
        XCTAssertNotNil(app.ui.toast, "送れなかった時の知らせを出す")
    }

    func testPasteWithEmptyClipboardShowsToastAndSendsNothing() async throws {
        let f = try await operable()
        f.keys.touchDown(ExtraKey(label: "貼", main: .action(.paste)), y: 0); f.keys.touchUp()
        XCTAssertEqual(f.app.ui.toast, "クリップボードが空です")
        XCTAssertTrue(inputs(f.link).isEmpty)
    }

    func testPasteSendsClipboardText() async throws {
        let f = try await operable()
        f.w.pasteboard.string = "xy"
        f.keys.touchDown(ExtraKey(label: "貼", main: .action(.paste)), y: 0); f.keys.touchUp()
        XCTAssertEqual(inputs(f.link), [KeyBytes.paste("xy")])
    }

    func testFileAndVoiceActionsReachCallbackWithoutTarget() async throws {
        let (app, _, keys) = unopened()
        var got: [ExtraKeyAction] = []
        keys.onAction = { got.append($0) }
        keys.touchDown(ExtraKey(label: "📎", main: .action(.pickFile)), y: 0); keys.touchUp()
        keys.touchDown(ExtraKey(label: "🎤", main: .action(.voice)), y: 0); keys.touchUp()
        XCTAssertEqual(got, [.pickFile, .voice], "送り先が無くても、手元の操作は画面へ渡す")
        XCTAssertNil(app.ui.toast)
    }

    func testSubmitWithoutTargetIsForwardedSoInputLineCanReportFailure() async throws {
        let (_, _, keys) = unopened()
        var got: [ExtraKeyAction] = []
        keys.onAction = { got.append($0) }
        keys.touchDown(ExtraKey(label: "⏎", main: .action(.submit)), y: 0); keys.touchUp()
        XCTAssertEqual(got, [.submit], "⏎ は入力欄へ渡す（送れなかった時の知らせは、入力欄の決まり）")
    }

    // MARK: 吹き出しとはじく

    func testBubbleAppearsAfterDelay() async throws {
        let f = try await operable()
        f.keys.touchDown(popupKey, y: 100)
        XCTAssertNil(f.keys.bubble, "押した直後は出ない")
        try await waitFor { f.w.clock.waiting >= 1 }
        f.w.clock.advance(by: .milliseconds(349))
        await settle()
        XCTAssertNil(f.keys.bubble, "350 ms より前は出ない")
        f.w.clock.advance(by: .milliseconds(1))
        try await waitFor { f.keys.bubble != nil }
        XCTAssertEqual(f.keys.bubble?.key, popupKey, "350 ms で出る")
        XCTAssertEqual(f.keys.bubble?.up, false)
    }

    func testBubbleNotShownForKeysWithoutPopup() async throws {
        let f = try await operable()
        f.keys.touchDown(plain, y: 100)
        await settle()
        f.w.clock.advance(by: .milliseconds(400))
        await settle()
        XCTAssertNil(f.keys.bubble, "はじく先が無いキーは吹き出さない")
    }

    func testSwipeUpSendsAlternativeAndMarksUp() async throws {
        let f = try await operable()
        f.keys.touchDown(popupKey, y: 100)
        try await waitFor { f.w.clock.waiting >= 1 }
        f.w.clock.advance(by: .milliseconds(350))
        try await waitFor { f.keys.bubble != nil }
        f.keys.touchMoved(y: 60)
        XCTAssertEqual(f.keys.bubble?.up, true, "しきい値より上")
        XCTAssertTrue(inputs(f.link).isEmpty, "吹き出しが出ている間は、動かしただけでは送らない")
        f.keys.touchUp()
        XCTAssertEqual(inputs(f.link), [Data("A".utf8)], "上にはじいて離すと、別のキー")
    }

    /// ESC を素早く上へはじく: 指が上にある間は、吹き出し（exit）を出すだけで、何も送らない。離した時に1回だけ送る
    func testEscapeSwipeSendsExitOnlyOnRelease() async throws {
        let f = try await operable()
        let esc = ExtraKeys.fixedRow[0]
        let press = f.keys.touchDown(esc, y: 100)
        f.keys.touchMoved(y: 60, press: press)
        XCTAssertEqual(f.keys.bubble?.key, esc, "350ms を待たずに、何が打たれるかを出す")
        XCTAssertEqual(f.keys.bubble?.up, true)
        f.keys.touchMoved(y: 20, press: press)
        f.w.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertTrue(inputs(f.link).isEmpty, "指を離すまで、exit を送らない")
        f.keys.touchUp(press: press)
        XCTAssertEqual(inputs(f.link), [Data("exit\r".utf8)])
        XCTAssertNil(f.keys.bubble)
    }

    /// 上へはじいた後、元の位置へ戻して離す・途中で止められる: 何も送らない（exit も Esc も）
    func testEscapeSwipeCanBeTakenBack() async throws {
        let f = try await operable()
        let esc = ExtraKeys.fixedRow[0]
        let press = f.keys.touchDown(esc, y: 100)
        f.keys.touchMoved(y: 60, press: press)
        f.keys.touchMoved(y: 98, press: press)
        XCTAssertEqual(f.keys.bubble?.up, false, "戻すと、吹き出しは「打たない」見た目になる")
        f.keys.touchUp(press: press)
        let second = f.keys.touchDown(esc, y: 100)
        f.keys.touchMoved(y: 60, press: second)
        f.keys.touchCancelled(press: second)
        f.keys.touchUp(press: second)
        XCTAssertTrue(inputs(f.link).isEmpty)
        XCTAssertNil(f.keys.bubble)
    }

    /// ESC でないキーの素早いはじきは、今までどおり、その場で送る
    func testOtherKeysStillSendOnTheSwipe() async throws {
        let f = try await operable()
        let press = f.keys.touchDown(popupKey, y: 100)
        f.keys.touchMoved(y: 60, press: press)
        XCTAssertEqual(inputs(f.link), [Data("A".utf8)])
        f.keys.touchUp(press: press)
        XCTAssertEqual(inputs(f.link), [Data("A".utf8)], "離した時に、もう一度は送らない")
    }

    func testReleaseWithoutSwipeSendsNothingWhenBubbleShown() async throws {
        let f = try await operable()
        f.keys.touchDown(popupKey, y: 100)
        try await waitFor { f.w.clock.waiting >= 1 }
        f.w.clock.advance(by: .milliseconds(350))
        try await waitFor { f.keys.bubble != nil }
        f.keys.touchUp()
        XCTAssertTrue(inputs(f.link).isEmpty, "泡を出して、はじかずに離したら何も打たない")
    }

    func testBubbleGoesAwayWhenReleased() async throws {
        let f = try await operable()
        f.keys.touchDown(popupKey, y: 100)
        try await waitFor { f.w.clock.waiting >= 1 }
        f.w.clock.advance(by: .milliseconds(350))
        try await waitFor { f.keys.bubble != nil }
        f.keys.touchUp()
        XCTAssertNil(f.keys.bubble)
    }

    func testTouchCancelledStopsBubbleTimer() async throws {
        let f = try await operable()
        f.keys.touchDown(popupKey, y: 100)
        try await waitFor { f.w.clock.waiting >= 1 }
        f.keys.touchCancelled()
        f.w.clock.advance(by: .milliseconds(400))
        await settle()
        XCTAssertNil(f.keys.bubble, "取り消されたら吹き出さない")
        XCTAssertTrue(inputs(f.link).isEmpty)
    }

    // MARK: くり返し

    func testRepeatKeyFiresOnDownThenRepeatsEveryInterval() async throws {
        let f = try await operable()
        f.keys.touchDown(arrow, y: 0)
        XCTAssertEqual(inputs(f.link).count, 1, "押した時に一回")
        try await waitFor { f.w.clock.waiting >= 1 }
        f.w.clock.advance(by: .milliseconds(350))
        try await waitFor { inputs(f.link).count == 2 }
        XCTAssertEqual(inputs(f.link).count, 2, "350 ms の後に一回目のくり返し")
        try await waitFor { f.w.clock.waiting >= 1 }
        f.w.clock.advance(by: .milliseconds(50))
        try await waitFor { inputs(f.link).count == 3 }
        XCTAssertEqual(inputs(f.link).count, 3, "そのあと 50 ms ごと")
        f.keys.touchUp()
        f.w.clock.advance(by: .milliseconds(500))
        await settle()
        XCTAssertEqual(inputs(f.link).count, 3, "離したら止まる")
    }

    func testRepeatKeyCancelledStopsRepeat() async throws {
        let f = try await operable()
        f.keys.touchDown(arrow, y: 0)
        try await waitFor { f.w.clock.waiting >= 1 }
        f.keys.touchCancelled()
        f.w.clock.advance(by: .milliseconds(500))
        await settle()
        XCTAssertEqual(inputs(f.link).count, 1, "取り消しで止まる")
    }

    func testRepeatKeyNotOperableShowsFailureOnce() async throws {
        let (app, _, keys) = unopened()
        keys.touchDown(arrow, y: 0)
        await settle()
        XCTAssertNotNil(app.ui.toast, "送れなかった時の知らせは、最初の一打で出す")
    }

    // MARK: 外付けキー

    func testHardwareDownSendsRepeatsAndStopsOnUp() async throws {
        let f = try await operable()
        f.keys.hardwareDown(usage: 4, bytes: Data([0x61]), repeats: true)
        XCTAssertEqual(inputs(f.link).count, 1)
        try await waitFor { f.w.clock.waiting >= 1 }
        f.w.clock.advance(by: .milliseconds(350))
        try await waitFor { inputs(f.link).count == 2 }
        f.keys.hardwareUp(usage: 4)
        f.w.clock.advance(by: .milliseconds(500))
        await settle()
        XCTAssertEqual(inputs(f.link).count, 2, "離したら止まる")
    }

    func testHardwareUpForOtherUsageDoesNothing() async throws {
        let f = try await operable()
        f.keys.hardwareDown(usage: 4, bytes: Data([0x61]), repeats: true)
        try await waitFor { f.w.clock.waiting >= 1 }
        f.keys.hardwareUp(usage: 5)
        f.w.clock.advance(by: .milliseconds(350))
        try await waitFor { inputs(f.link).count == 2 }
        XCTAssertEqual(inputs(f.link).count, 2, "違うキーの離しては止めない")
    }

    func testHardwareDownWithoutRepeatSendsOnce() async throws {
        let f = try await operable()
        f.keys.hardwareDown(usage: 4, bytes: Data([0x61]), repeats: false)
        await settle()
        f.w.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertEqual(inputs(f.link).count, 1, "くり返さないキーは一回だけ")
    }

    func testHardwareStoppedCancelsRepeat() async throws {
        let f = try await operable()
        f.keys.hardwareDown(usage: 4, bytes: Data([0x61]), repeats: true)
        try await waitFor { f.w.clock.waiting >= 1 }
        f.keys.hardwareStopped()
        f.w.clock.advance(by: .milliseconds(500))
        await settle()
        XCTAssertEqual(inputs(f.link).count, 1)
    }

    // MARK: 片付け

    func testSweepAllClearsModsAndStopsRepeat() async throws {
        let f = try await operable()
        f.keys.touchDown(ctrl, y: 0); f.keys.touchUp()
        f.keys.hardwareDown(usage: 4, bytes: Data([0x61]), repeats: true)
        f.keys.sweep(.all)
        XCTAssertEqual(f.keys.pendingMods, [], "全部の片付けで修飾キーは外れる")
        f.w.clock.advance(by: .milliseconds(500))
        await settle()
        XCTAssertEqual(inputs(f.link).count, 1, "くり返しも止まる")
    }

    func testSweepTransportLostKeepsModifier() async throws {
        let f = try await operable()
        f.keys.touchDown(ctrl, y: 0); f.keys.touchUp()
        f.keys.sweep(.transportLost(source: "a"))
        XCTAssertEqual(f.keys.pendingMods, .ctrl, "通信が切れただけでは、修飾キーを残す")
    }

    func testSweepMachineOfCurrentClearsModifier() async throws {
        let f = try await operable()
        f.keys.touchDown(ctrl, y: 0); f.keys.touchUp()
        f.keys.sweep(.machine(source: "a", reason: .revoked))
        XCTAssertEqual(f.keys.pendingMods, [], "今見ている PC を片付けると外れる")
    }

    func testSweepMachineOfOtherSourceKeepsModifier() async throws {
        let f = try await operable()
        f.keys.touchDown(ctrl, y: 0); f.keys.touchUp()
        f.keys.sweep(.machine(source: "other", reason: .revoked))
        XCTAssertEqual(f.keys.pendingMods, .ctrl, "ほかの PC の片付けでは残す")
    }

    func testSelectedMachineChangedCancelsRepeat() async throws {
        let f = try await operable()
        f.keys.hardwareDown(usage: 4, bytes: Data([0x61]), repeats: true)
        f.keys.selectedMachineChanged(to: "b")
        f.w.clock.advance(by: .milliseconds(500))
        await settle()
        XCTAssertEqual(inputs(f.link).count, 1, "PC を替えたら、くり返しを止める")
    }

    /// 画面 1 の上にメニューを出す（送る物が「持っている」になる）
    private func menuOpen(_ f: Fixture) async throws {
        let text = #"{"kind":"menu","title":"pick","sel":0,"filterable":false,"items":[{"label":"a","detail":"","separator":false,"disabled":false,"status":""}]}"#
        let b = Data([0x1B]) + Data("]7767;ikesu-ui;".utf8) + Data(Data(text.utf8).base64EncodedString().utf8) + Data([0x07])
        f.link.emit(.message(jmsg("screen_data", ["screen": .int(1), "data": .string(b.base64EncodedString())])))
        try await waitFor { f.app.screen.menu != nil }
    }

    func testHeldKeyDoesNotRepeatAfterMenuCloses() async throws {
        let f = try await operable()
        try await menuOpen(f)
        let clocksBefore = f.w.clock.waiting
        f.keys.touchDown(arrow, y: 0)
        XCTAssertEqual(inputs(f.link).count, 0, "メニューが出ている間は送れない")
        await settle()
        XCTAssertEqual(f.w.clock.waiting, clocksBefore, "持っている間は、くり返しの時計を張らない")
        f.app.screen.dismissMenu()
        await settle()
        let after = inputs(f.link).count
        f.w.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertEqual(inputs(f.link).count, after, "持っていた時は、くり返しを始めない")
    }

    func testPasteEmptyClipboardIsNotSentEvenIfEmptyString() async throws {
        let f = try await operable()
        f.w.pasteboard.string = ""
        f.keys.touchDown(ExtraKey(label: "貼", main: .action(.paste)), y: 0); f.keys.touchUp()
        XCTAssertEqual(f.app.ui.toast, "クリップボードが空です", "空の文字列も、空として扱う")
        XCTAssertTrue(inputs(f.link).isEmpty)
    }

    func testPasteKeepsPendingModifier() async throws {
        let f = try await operable()
        f.keys.touchDown(ctrl, y: 0); f.keys.touchUp()
        f.w.pasteboard.string = "xy"
        f.keys.touchDown(ExtraKey(label: "貼", main: .action(.paste)), y: 0); f.keys.touchUp()
        XCTAssertEqual(f.keys.pendingMods, .ctrl, "貼り付けは修飾キーを外さない")
    }

    func testCodeKeyTakesPendingModifier() async throws {
        let f = try await operable()
        f.keys.touchDown(ctrl, y: 0); f.keys.touchUp()
        f.keys.touchDown(arrow, y: 0)
        XCTAssertEqual(inputs(f.link), [KeyBytes.code(.up, mods: .ctrl, cursorApp: false)!], "キーにも修飾キーを付ける")
    }

    func testTransportLostStopsHardwareRepeat() async throws {
        let f = try await operable()
        f.keys.hardwareDown(usage: 4, bytes: Data([0x61]), repeats: true)
        try await waitFor { f.w.clock.waiting >= 1 }
        f.keys.sweep(.transportLost(source: "a"))
        f.w.clock.advance(by: .milliseconds(500))
        await settle()
        XCTAssertEqual(inputs(f.link).count, 1, "通信が切れたら、外付けキーのくり返しを止める")
    }

    /// 送れなかった1打で、時計がいくつ始まるか（app の知らせの時計を除くため、同じ失敗の非くり返しキーと比べる）
    private func failedPressClockStarts(_ key: ExtraKey) async -> Int {
        let (_, w, keys) = unopened()
        await settle()
        let before = w.clock.started
        keys.touchDown(key, y: 0); keys.touchUp()
        await settle()
        return w.clock.started - before
    }

    func testFailedRepeatPressStartsNoMoreClocksThanPlainPress() async throws {
        let plainStarts = await failedPressClockStarts(plain)
        let repeatStarts = await failedPressClockStarts(arrow)
        XCTAssertEqual(repeatStarts, plainStarts, "送れなかった最初の一打では、くり返しの時計を始めない")
    }

    /// 指が2本重なって、前のキーを離す前に次を押しても、両方が1回ずつ、押した順に打たれる。前の指を離した知らせは、後のキーに効かない
    func testOverlappingPressesSendBothOnceInOrder() async throws {
        let f = try await operable()
        let slash = try XCTUnwrap(ExtraKeys.rows.joined().first { $0.label == "/" })
        let dollar = try XCTUnwrap(ExtraKeys.rows.joined().first { $0.label == "$" })
        let first = f.keys.touchDown(slash, y: 0)
        XCTAssertEqual(inputs(f.link), [], "前提: 離した時に打つキー")
        let second = f.keys.touchDown(dollar, y: 0)
        XCTAssertEqual(inputs(f.link), [Data("/".utf8)], "次を押したら、前のキーを打つ")
        f.keys.touchMoved(y: -100, press: first)
        f.keys.touchUp(press: first)
        f.keys.touchCancelled(press: first)
        XCTAssertEqual(inputs(f.link), [Data("/".utf8)], "前の指の知らせでは、後のキーを動かさない")
        f.keys.touchUp(press: second)
        XCTAssertEqual(inputs(f.link), [Data("/".utf8), Data("$".utf8)])
        f.keys.touchUp(press: second)
        XCTAssertEqual(inputs(f.link).count, 2, "もう一度離しても打たない")
    }

    /// ESC を上げている（まだ指を離していない）間に、別の指で次のキーを押しても、exit は送らない。上げていない ESC は、ほかのキーと同じに打つ
    func testSecondFingerNeverSendsExit() async throws {
        let f = try await operable()
        let esc = try XCTUnwrap(ExtraKeys.fixedRow.first)
        let slash = try XCTUnwrap(ExtraKeys.rows.joined().first { $0.label == "/" })
        let first = f.keys.touchDown(esc, y: 0)
        f.keys.touchMoved(y: -40, press: first)
        let second = f.keys.touchDown(slash, y: 0)
        XCTAssertNil(f.keys.bubble, "吹き出しも消える")
        f.keys.touchMoved(y: 0, press: first)
        f.keys.touchUp(press: first, y: 0)
        XCTAssertEqual(inputs(f.link), [], "指を離す前に exit が送られた")
        f.keys.touchUp(press: second, y: 0)
        XCTAssertEqual(inputs(f.link), [Data("/".utf8)])
        f.keys.touchDown(esc, y: 0)
        f.keys.touchDown(slash, y: 0)
        XCTAssertEqual(inputs(f.link), [Data("/".utf8), Data([0x1B])], "上げていなければ、次を押した時に ESC を打つ")
    }

    /// 下へ戻した知らせが来ないまま、下で離した時も、exit は送らない（離した所の高さで決め直す）。取り消した後の指の知らせでは、何も起きない
    func testEscapeUsesTheHeightWhereTheFingerLeaves() async throws {
        let f = try await operable()
        let esc = try XCTUnwrap(ExtraKeys.fixedRow.first)
        let back = f.keys.touchDown(esc, y: 0)
        f.keys.touchMoved(y: -40, press: back)
        f.keys.touchUp(press: back, y: -3)
        XCTAssertEqual(inputs(f.link), [], "戻して離したのに、送られた")
        XCTAssertNil(f.keys.bubble)
        let up = f.keys.touchDown(esc, y: 0)
        f.keys.touchMoved(y: -40, press: up)
        f.keys.touchUp(press: up, y: -41)
        XCTAssertEqual(inputs(f.link), [Data("exit\r".utf8)], "上で離したら、1回だけ送る")
        let gone = f.keys.touchDown(esc, y: 0)
        f.keys.touchMoved(y: -40, press: gone)
        f.keys.touchCancelled(press: gone)
        f.keys.touchUp(press: gone, y: -41)
        XCTAssertEqual(inputs(f.link).count, 1, "取り消した押しは、離しても打たない")
        let late = f.keys.touchDown(esc, y: 100)
        f.keys.touchMoved(y: 80, press: late)
        XCTAssertNil(f.keys.bubble, "前提: まだ上がっていない")
        f.keys.touchUp(press: late, y: 70)
        XCTAssertEqual(inputs(f.link).count, 1, "吹き出しを見せないまま、exit も ESC も送らない")
        // 押し続けて、まだ選ばれていない色の吹き出しが出ている。離した知らせだけが、上がったと言う
        let held = f.keys.touchDown(esc, y: 100)
        f.w.clock.advance(by: .milliseconds(350))
        try await waitFor { f.keys.bubble != nil }
        f.keys.touchMoved(y: 80, press: held)
        XCTAssertEqual(f.keys.bubble?.up, false, "前提: 吹き出しは、まだ選ばれていない色")
        f.keys.touchUp(press: held, y: 70)
        XCTAssertEqual(inputs(f.link).count, 1, "選ばれた色を見せないまま、exit も ESC も送らない")
    }

    /// くり返すキーを押している間に、前の指を離しても・中断しても、くり返しは続く。自分の指が中断したら止まる
    func testEarlierFingerDoesNotStopTheRepeatOfTheLaterKey() async throws {
        let f = try await operable()
        let slash = try XCTUnwrap(ExtraKeys.rows.joined().first { $0.label == "/" })
        let first = f.keys.touchDown(slash, y: 0)
        let second = f.keys.touchDown(arrow, y: 0)
        XCTAssertEqual(inputs(f.link).count, 2)
        f.keys.touchUp(press: first)
        f.keys.touchCancelled(press: first)
        try await waitFor { f.w.clock.waiting >= 1 }
        f.w.clock.advance(by: .milliseconds(350))
        try await waitFor { inputs(f.link).count == 3 }
        try await waitFor { f.w.clock.waiting >= 1 }
        f.keys.touchCancelled(press: second)
        f.w.clock.advance(by: .milliseconds(500))
        await settle()
        XCTAssertEqual(inputs(f.link).count, 3, "自分の指が中断したら止まる")
    }

    /// 指で押している間に外付けキーを押し、その後で指を離しても・指が中断しても、外付けキーのくり返しは続く
    func testFingerReleasedAfterHardwareKeyDoesNotStopItsRepeat() async throws {
        for cancelled in [false, true] {
            let f = try await operable()
            let finger = f.keys.touchDown(arrow, y: 0)
            f.keys.hardwareDown(usage: 4, bytes: Data([0x61]), repeats: true)
            let before = inputs(f.link).count
            if cancelled { f.keys.touchCancelled(press: finger) } else { f.keys.touchUp(press: finger) }
            XCTAssertEqual(inputs(f.link).count, before, "離した指では打たない")
            await settle()
            guard f.w.clock.waiting >= 1 else {
                XCTFail("離した指の知らせで、外付けキーのくり返しの時計が止まった（中断 = \(cancelled)）")
                continue
            }
            f.w.clock.advance(by: .milliseconds(350))
            try await waitFor { inputs(f.link).count == before + 1 }
            XCTAssertEqual(inputs(f.link).last, Data([0x61]), "続くのは外付けキー（中断 = \(cancelled)）")
            f.keys.hardwareUp(usage: 4)
            f.w.clock.advance(by: .milliseconds(500))
            await settle()
            XCTAssertEqual(inputs(f.link).count, before + 1, "外付けキーを離したら止まる")
        }
    }

    /// 押している間に画面が開き直され、新しい画面へ送れる状態になっていても、押した時の画面でなければ打たない（吹き出しの文字も同じ）
    func testReopenedScreenBeforeReleaseSendsNothing() async throws {
        let f = try await operable()
        f.keys.touchDown(plain, y: 0)
        f.link.emit(.message(jmsg("screen_closed", ["screen": .int(1)])))
        try await waitFor { f.app.screen.screenId == nil }
        f.app.screen.reopen()
        f.link.emit(.message(jmsg("screen_opened", ["screen": .int(2), "terminal_reply": .bool(false)])))
        try await waitFor { f.app.screen.screenId == 2 }
        f.keys.touchUp()
        await settle()
        XCTAssertTrue(inputs(f.link).isEmpty, "別の画面へ打たない")
        XCTAssertNil(f.app.ui.toast)
        f.keys.touchDown(plain, y: 0); f.keys.touchUp()
        XCTAssertEqual(inputs(f.link).count, 1, "対照: 押し直せば、新しい画面へ打つ")
    }

    /// 最初の1打が送れなかった時、認証を始めるのは、見ている PC に鍵がかかっている時だけ
    func testFailedPressAuthenticatesOnlyTheLockedViewedPC() async throws {
        for locked in [false, true] {
            let f = try await operable()
            if locked {
                f.app.connections.lock(source: "a", reason: .operateRequired)
            } else {
                _ = try await addHandshaken(f.app, f.w, machineOf("b"))
                f.link.finish(LinkClose(kind: .other))
                try await waitFor { f.app.connections.sources["a"]?.auth == .disconnected }
            }
            let before = f.w.key.signing.calls
            f.keys.touchDown(plain, y: 0); f.keys.touchUp()
            await settle()
            XCTAssertNotNil(f.app.ui.toast)
            XCTAssertEqual(f.w.key.signing.calls - before, locked ? 1 : 0, "鍵 \(locked)")
        }
    }

    func testRetargetedBeforeReleaseSendsNothing() async throws {
        let f = try await operable()
        f.keys.touchDown(plain, y: 0)
        f.link.emit(.message(jmsg("screen_closed", ["screen": .int(1)])))
        try await waitFor { f.app.screen.screenId == nil }
        f.keys.touchUp()
        await settle()
        XCTAssertTrue(inputs(f.link).isEmpty, "押した後に送り先が替わったら、離しても送らない")
        XCTAssertNil(f.app.ui.toast, "送り先が替わって止めた時は、知らせない")
    }

    func testRepeatFailureIsSilent() async throws {
        let f = try await operable()
        f.keys.touchDown(arrow, y: 0)
        XCTAssertEqual(inputs(f.link).count, 1)
        try await waitFor { f.w.clock.waiting >= 1 }
        f.link.setAccepts(false)
        f.w.clock.advance(by: .milliseconds(350))
        await settle()
        XCTAssertNil(f.app.ui.toast, "くり返しの途中で送れなくても、知らせは出さない")
    }
}
