import XCTest
import os
import IkesuProtocol
import IkesuCore
import IkesuLink
import IkesuFeatures

// 端末の指・ポインタの操作（設計 3.3 の C6〜C8・7.0・6.7、9.1）の試験。
// 偽の時計（World.clock）で、慣性の1こまを進める（本当の時間では待たない）。

/// 中身を試験が決める端末の偽物（長押しが読む文字）
@MainActor private final class ContentTerminal: TerminalRendering {
    var screen: TerminalScreenData
    private(set) var fontSizeSets: [Double] = []
    var fontSize: Double = 12 { didSet { fontSizeSets.append(fontSize) } }
    init(_ text: String) { screen = TerminalScreenData.fromText(text, cols: 40, rows: 5) }
    func feed(_ data: Data) {}
    var hasWaitingOutput = false
    var outputOverflowed = false
    var gridSize = (cols: 80, rows: 24)
    func reset() {}
    func snapshot() -> TerminalScreenData { screen }
    var cellSize: (width: Double, height: Double) { (8, 16) }
    var cursorKeysApplicationMode = false
    var onReply: ((Data) -> Void)?
    var onSize: ((Int, Int) -> Void)?
    var onCellSize: ((Int, Int) -> Void)?
    var onDisplayable: ((Bool) -> Void)?
}

/// 保存の偽物（値を覚える）。試験が読み戻す
private final class MemPrefs: PreferencesStoring, Sendable {
    private let values = OSAllocatedUnfairLock<[String: Double]>(initialState: [:])
    init(_ initial: [String: Double] = [:]) { values.withLock { $0 = initial } }
    func double(_ key: String) -> Double? { values.withLock { $0[key] } }
    func set(_ value: Double, _ key: String) { values.withLock { $0[key] = value } }
    var all: [String: Double] { values.withLock { $0 } }
}

/// 試験の材料一式。PC A は操作できる画面を開いた状態
@MainActor private struct Rig {
    let app: AppModel
    let w: World
    let link: FakeLink
    let term: ContentTerminal
    let m: TerminalInteractionModel
}

/// 起動した AppModel（World の偽物。保存は、渡したもの）
@MainActor private func startedAppWith(prefs: any PreferencesStoring) -> (AppModel, World) {
    let w = World()
    var d = w.deps()
    d.preferences = prefs
    let app = AppModel(d)
    try? w.key.reset()
    w.key.signing.setOutcome(.signed(Data([1])))
    app.start()
    return (app, w)
}

@MainActor private func rig(_ text: String = "plain", prefs: any PreferencesStoring = MemPrefs()) async throws -> Rig {
    let (app, w) = startedAppWith(prefs: prefs)
    let term = ContentTerminal(text)
    let link = try await addOperableWithScreen(app, w, "A", terminal: term)
    let m = TerminalInteractionModel(app: app)
    return Rig(app: app, w: w, link: link, term: term, m: m)
}

/// 見ている PC を B に替え、B の画面が開いて打てる状態まで進める（B の接続は、先に addOperable で作っておく）
@MainActor private func selectOpenedB(_ r: Rig, _ b: FakeLink) async throws {
    r.app.selectMachine(id: "B")
    try await waitFor { b.sent.contains { $0["type"]?.stringValue == "screen_open" } }
    b.emit(.message(jmsg("screen_opened", ["screen": .int(1), "terminal_reply": .bool(false)])))
    try await waitFor { r.app.screen.screenId == 1 && r.app.screen.currentTarget() != nil }
}

/// 偽の接続へ送られた screen_input の中身（送った順。送れなかった試みも入る）
@MainActor private func inputs(_ link: FakeLink) -> [Data] {
    link.sent.filter { $0["type"]?.stringValue == "screen_input" }
        .map { Data(base64Encoded: $0["data"]?.stringValue ?? "") ?? Data() }
}

private func click(_ col: Int, _ row: Int, button: Int = 0) -> Data { KeyBytes.click(col: col, row: row, button: button) }
private func wheelUp(_ n: Int, _ col: Int, _ row: Int) -> Data {
    var d = Data()
    for _ in 0..<n { d.append(KeyBytes.wheel(up: true, col: col, row: row)) }
    return d
}

/// 偽の時計で、慣性の1こま（16 ミリ秒）を n 回進める。進めるたびに、慣性の待ちが1つ増えたのを確かめてから進める。
/// base は、慣性を始める前の待ちの数（AppModel の1時間ごとの掃除が、常に1つ待っている）
@MainActor private func stepInertia(_ w: World, _ n: Int, base: Int) async throws {
    for _ in 0..<n {
        try await w.clock.untilWaiting(base + 1)
        w.clock.advance(by: .milliseconds(16))
        await settle()
    }
}


/// PC の一覧のメニュー（ikesu の合図）を、画面のバイトとして端末へ流す。出ている間、画面は入力を止める（.held）
@MainActor private func showPCMenu(_ r: Rig) throws {
    let json = String(decoding: try JSONSerialization.data(withJSONObject: [
        "kind": "menu", "title": "pick", "sel": 0, "filterable": false,
        "items": [["label": "a", "detail": "", "separator": false, "disabled": false, "status": ""] as [String: Any]]
    ], options: [.sortedKeys]), as: UTF8.self)
    let signal = Data([0x1B]) + Data("]7767;ikesu-ui;".utf8) + Data(Data(json.utf8).base64EncodedString().utf8) + Data([0x07])
    r.link.emit(.message(jmsg("screen_data", ["screen": .int(1), "data": .string(signal.base64EncodedString())])))
}

// MARK: 計算（IkesuCore）

final class TerminalGesturesTests: XCTestCase {
    func testWheelStepsOnePerThreeRowsKeepingTheRemainder() {
        var s = TerminalGestures.Scroll()
        XCTAssertEqual(TerminalGestures.wheelSteps(dragRows: 10, state: &s), 3)
        XCTAssertEqual(s.remainder, 1, accuracy: 1e-9, "1行ぶんが残る")
        XCTAssertEqual(TerminalGestures.wheelSteps(dragRows: 2, state: &s), 1, "残りの1と合わせて3行")
        XCTAssertEqual(s.remainder, 0, accuracy: 1e-9)
    }

    func testWheelStepsExactlyThreeAndBelowThree() {
        var s = TerminalGestures.Scroll()
        XCTAssertEqual(TerminalGestures.wheelSteps(dragRows: 2.9, state: &s), 0, "3行に届かない")
        XCTAssertEqual(TerminalGestures.wheelSteps(dragRows: 0.1, state: &s), 1, "ちょうど3行で1つ")
        XCTAssertEqual(TerminalGestures.wheelSteps(dragRows: 3, state: &s), 1)
        XCTAssertEqual(s.remainder, 0, accuracy: 1e-9)
    }

    func testWheelStepsNegativeDirectionTruncatesTowardZero() {
        var s = TerminalGestures.Scroll()
        XCTAssertEqual(TerminalGestures.wheelSteps(dragRows: -10, state: &s), -3, "下へのホイールは符号が逆")
        XCTAssertEqual(s.remainder, -1, accuracy: 1e-9)
        XCTAssertEqual(TerminalGestures.wheelSteps(dragRows: .nan, state: &s), 0, "数でない値は何もしない")
        XCTAssertEqual(s.remainder, -1, accuracy: 1e-9, "数でない値は端数を変えない")
    }

    func testInertiaStartsAtTheReleaseSpeed() {
        let v = 100.0
        let early = TerminalGestures.inertia(velocity: v, elapsed: 1e-4)
        XCTAssertEqual(early / 1e-4, v, accuracy: v * 0.01, "離した速さで動き出す（1%以内）")
    }

    func testInertiaTotalMatchesTheAndroidConstants() {
        // 速さ 100 行/秒の総距離。摩擦 0.015・減速の率 ln(0.78)/ln(0.9)・変曲点 0.35・物理係数（160dpi を 1 行 16 点で割った値）から、手で求めた値
        XCTAssertEqual(TerminalGestures.inertia(velocity: 100, elapsed: 1000), 27.4657, accuracy: 0.0005)
        XCTAssertEqual(TerminalGestures.inertia(velocity: 100, elapsed: 0.2), 27.465668 * (1 - pow(1 - 0.2 / 0.784733, 1 / 0.35)), accuracy: 0.001, "途中の値も同じ曲線")
    }

    func testInertiaSignFollowsVelocity() {
        let up = TerminalGestures.inertia(velocity: 80, elapsed: 0.5)
        let down = TerminalGestures.inertia(velocity: -80, elapsed: 0.5)
        XCTAssertGreaterThan(up, 0)
        XCTAssertEqual(down, -up, accuracy: 1e-9)
    }

    func testInertiaStopsAtItsTotalAndGrowsBeforeThat() {
        let v = 100.0
        let a = TerminalGestures.inertia(velocity: v, elapsed: 0.2)
        let b = TerminalGestures.inertia(velocity: v, elapsed: 0.4)
        XCTAssertGreaterThan(b, a, "止まる前は増える")
        let end1 = TerminalGestures.inertia(velocity: v, elapsed: 1000)
        let end2 = TerminalGestures.inertia(velocity: v, elapsed: 2000)
        XCTAssertEqual(end1, end2, accuracy: 1e-9, "終わった後は変わらない")
        XCTAssertGreaterThan(end1, b, "総距離は途中の値より大きい")
    }

    func testInertiaIsZeroWithoutSpeedOrTime() {
        XCTAssertEqual(TerminalGestures.inertia(velocity: 0, elapsed: 1), 0)
        XCTAssertEqual(TerminalGestures.inertia(velocity: 100, elapsed: 0), 0)
        XCTAssertEqual(TerminalGestures.inertia(velocity: 100, elapsed: -1), 0)
    }

    func testFontSizeIsKeptBetweenSevenAndTwentyEight() {
        XCTAssertEqual(TerminalGestures.fontSize(base: 13, scale: 0.1), 7, "下は 7")
        XCTAssertEqual(TerminalGestures.fontSize(base: 13, scale: 100), 28, "上は 28")
        XCTAssertEqual(TerminalGestures.fontSize(base: 13, scale: 2), 26)
        XCTAssertEqual(TerminalGestures.fontSize(base: 13, scale: 1), 13)
    }
}

// MARK: 模型（IkesuFeatures）

@MainActor final class TerminalInteractionModelTests: XCTestCase {
    func testSeams() {
        let w = World(); let app = AppModel(w.deps())
        let rec = Recorder(); app.attachTerminal(FakeTerminal(rec))
        let m = TerminalInteractionModel(app: app)
        m.longPress(col: 1, row: 1); m.choose(.openLink)
        XCTAssertEqual(w.urls.opened, []); XCTAssertNil(w.pasteboard.string)
    }

    // PC のメニューが出ている間（.held）

    func testTapWhilePCMenuIsShownSendsNothing() async throws {
        let r = try await rig()
        try showPCMenu(r)
        try await waitFor { r.app.screen.menu != nil }
        var taps = 0
        r.m.onTerminalTapped = { taps += 1 }
        r.m.tap((3, 2))
        r.m.doubleTap()
        XCTAssertEqual(inputs(r.link), [], "PC のメニューの間は、入力を送らない（.held）")
        XCTAssertEqual(taps, 1, "端末の短い押しの知らせは、送れなくても来る")
    }

    func testDraggingWhilePCMenuIsShownEndsTheOperation() async throws {
        let r = try await rig()
        r.m.dragBegan()
        r.m.dragged(rows: 0.5, col: 2, row: 2)   // 送り先を固める（まだ端数だけ）
        try showPCMenu(r)
        try await waitFor { r.app.screen.menu != nil }
        r.m.dragged(rows: 3, col: 2, row: 2)
        XCTAssertEqual(inputs(r.link), [], "メニューの間の動きは .held。その操作は終わる")
        r.app.screen.dismissMenu()   // PC のメニューを閉じると Esc を1つ送る（ScreenSession の決まり）
        let afterDismiss = inputs(r.link)
        XCTAssertEqual(afterDismiss.last, Data([0x1B]), "閉じた時の Esc だけが増える")
        r.m.dragged(rows: 3, col: 2, row: 2)
        XCTAssertEqual(inputs(r.link), afterDismiss, "メニューが消えても、同じ操作は終わったまま")
        r.w.clock.advance(by: .seconds(4))   // 閉じる操作の3秒を過ぎる（PC の返事が無い）→ 画面を開き直す
        await settle()
        r.link.emit(.message(jmsg("screen_opened", ["screen": .int(2), "terminal_reply": .bool(false)])))
        try await waitFor { r.app.screen.screenId == 2 && r.app.screen.acceptsUserInput }
        r.m.dragged(rows: 0, col: 2, row: 2)   // 同じ操作はまだ終わったまま（送り先の番号が替わっても）
        r.m.dragBegan()
        r.m.dragged(rows: 3, col: 2, row: 2)
        XCTAssertEqual(inputs(r.link).last, wheelUp(1, 2, 2), "次の操作では送る")
    }

    func testDoubleTapWhilePCMenuIsShownSendsNothingMore() async throws {
        let r = try await rig()
        r.m.tap((3, 2))
        try showPCMenu(r)
        try await waitFor { r.app.screen.menu != nil }
        r.m.doubleTap()
        XCTAssertEqual(inputs(r.link), [click(3, 2)], "1回目だけ。2回目は .held")
    }

    // タップ・ダブルタップ（C6）

    func testTapSendsOneClickAtTheCell() async throws {
        let r = try await rig()
        var taps = 0
        r.m.onTerminalTapped = { taps += 1 }
        r.m.tap((3, 2))
        XCTAssertEqual(inputs(r.link), [click(3, 2)], "タップはクリックが1つ")
        XCTAssertEqual(taps, 1, "端末の短い押しの知らせは1回")
        XCTAssertEqual(r.app.ui.toast, nil, "成功でも知らせは出さない")
    }

    func testTapOnBlankSendsNothingButStillNotifies() async throws {
        let r = try await rig()
        var taps = 0
        r.m.onTerminalTapped = { taps += 1 }
        r.m.tap(nil)
        XCTAssertEqual(inputs(r.link), [])
        XCTAssertEqual(taps, 1, "余白でも知らせる")
        r.m.doubleTap()
        XCTAssertEqual(inputs(r.link), [], "覚えが無ければ2回目も送らない")
    }

    func testDoubleTapSendsSecondClickOnTheFirstCell() async throws {
        let r = try await rig()
        r.m.tap((3, 2))
        r.m.doubleTap()
        XCTAssertEqual(inputs(r.link), [click(3, 2), click(3, 2)], "合計2つで、どちらも1回目のマス")
    }

    func testDoubleTapUsesTheCellOfTheLastTap() async throws {
        let r = try await rig()
        r.m.tap((3, 2))
        r.m.tap((7, 4))
        r.m.doubleTap()
        XCTAssertEqual(inputs(r.link), [click(3, 2), click(7, 4), click(7, 4)], "2回目は、最後のタップのマス")
    }

    func testBlankTapAfterATapForgetsTheCellForDoubleTap() async throws {
        let r = try await rig()
        r.m.tap((3, 2))
        r.m.tap(nil)
        r.m.doubleTap()
        XCTAssertEqual(inputs(r.link), [click(3, 2)], "余白の後の2回目は何もしない（合計1つのまま）")
    }

    func testDoubleTapAfterPCChangeSendsNothing() async throws {
        let r = try await rig()
        let b = try await addOperable(r.app, r.w, machineOf("B"))
        r.m.tap((3, 2))
        try await selectOpenedB(r, b)
        let before = inputs(r.link).count
        r.m.doubleTap()
        XCTAssertEqual(inputs(r.link).count, before, "PC を替えたら覚えは消えている")
        XCTAssertEqual(inputs(b), [], "替えた先の PC へも送らない")
        r.m.tap((1, 1))
        XCTAssertEqual(inputs(b), [click(1, 1)], "新しいタップは B へ送れる（送れない状態だから送らなかった、ではない）")
    }

    func testDoubleTapAfterTheScreenWasReopenedSendsNothing() async throws {
        let r = try await rig()
        r.m.tap((3, 2))
        r.w.clock.advance(by: .seconds(6))   // 5秒より後の、同じ PC の画面の終わり（手動で開く印は立たない）
        r.link.emit(.message(jmsg("screen_closed", ["screen": .int(1)])))
        try await waitFor { r.link.sent.contains { $0["type"]?.stringValue == "screen_open" } && r.app.screen.screenId == nil }
        r.link.emit(.message(jmsg("screen_opened", ["screen": .int(2), "terminal_reply": .bool(false)])))
        try await waitFor { r.app.screen.screenId == 2 }
        let before = inputs(r.link).count
        r.m.doubleTap()
        XCTAssertEqual(inputs(r.link).count, before, "新しい画面へ、覚えた送り先では送らない")
    }

    func testTapWhileLockedSendsNothingAndShowsNoToast() async throws {
        let r = try await rig()
        r.app.connections.lock(source: "A", reason: .operateExpired)
        // 数える偽物が本当に数えることの確かめ（1回呼べば、数が1つ増える）
        let before = r.w.key.signing.calls
        _ = try await r.w.key.signing.sign(Data(), reason: "確かめ")
        XCTAssertEqual(r.w.key.signing.calls, before + 1, "偽物の数える所が動いている")
        let signs = r.w.key.signing.calls
        r.m.tap((3, 2))
        r.m.doubleTap()
        await settle()   // 認証は、順番を譲った後に始まる
        XCTAssertEqual(inputs(r.link), [], "鍵がかかっている間は何も送らない")
        XCTAssertNil(r.app.ui.toast, "知らせも出さない（設計 6.7）")
        XCTAssertEqual(r.w.key.signing.calls, signs, "認証も始めない（署名の数は増えない）")
        r.app.unlockTapped()
        try await waitFor { r.w.key.signing.calls == signs + 1 }   // 対照: 頼めば認証が始まる状態だった
    }

    /// メニューとペインの文字は、変わった知らせが届いた時には、もう新しい値（閉じたメニューが画面に残らない。valueWhenNotified の説明）
    func testMenuAndPaneTextAreNewWhenNotified() async throws {
        let r = try await rig()
        let m = r.m
        XCTAssertEqual(valueWhenNotified({ m.menu != nil }, change: { m.longPress(col: 2, row: 1) }), true, "メニューを出す")
        XCTAssertEqual(valueWhenNotified({ m.menu != nil }, change: { m.dismissMenu() }), false, "メニューを閉じる")
        m.longPress(col: 2, row: 1)
        XCTAssertEqual(valueWhenNotified({ m.paneText != nil }, change: { m.choose(.paneText) }), true, "ペインの文字を出す")
        XCTAssertEqual(valueWhenNotified({ m.paneText != nil }, change: { m.closePaneText() }), false, "ペインの文字を閉じる")
    }

    func testRefusedPCItemsSendNothingShowNoToastAndCloseTheMenu() async throws {
        // 偽の接続は、送ろうとした通を sent に記録し、setAccepts(false) の間は false を返す（届いていない）。届いた通は、数えない
        let r = try await rig()
        r.m.longPress(col: 2, row: 1)
        r.link.setAccepts(false)
        let before = inputs(r.link).count
        r.m.choose(.click)
        XCTAssertEqual(inputs(r.link).count, before + 1, "クリックは1回だけ送ろうとした")
        XCTAssertNil(r.m.menu, "選んだら、送れなくてもメニューは閉じる")
        XCTAssertNil(r.app.ui.toast, "送れなかった時は、知らせを出さない")
        r.m.longPress(col: 2, row: 1)
        r.w.pasteboard.setString("keep")
        let beforePaste = inputs(r.link).count
        r.m.choose(.paste)
        XCTAssertEqual(inputs(r.link).count, beforePaste + 1, "貼り付けも1回だけ送ろうとした")
        XCTAssertNil(r.m.menu, "貼り付けも、送れなければメニューは閉じる")
        XCTAssertNil(r.app.ui.toast, "貼り付けの失敗でも知らせは出さない")
    }

    func testTapWhenTheSendIsRefusedShowsNoToast() async throws {
        let r = try await rig()
        r.link.setAccepts(false)
        r.m.tap((3, 2))
        XCTAssertEqual(r.link.sent.filter { $0["type"]?.stringValue == "screen_input" }.count, 1, "送ろうとは試みた")
        XCTAssertNil(r.app.ui.toast, "送れなくても知らせは出さない")
    }

    // 副ボタン・長押し（C8）

    func testSecondaryTapOpensTheMenuWithoutSending() async throws {
        let r = try await rig("plain")
        let before = inputs(r.link).count
        r.m.secondaryTap(col: 2, row: 1)
        XCTAssertNotNil(r.m.menu, "メニューだけを出す")
        XCTAssertEqual(inputs(r.link).count, before, "クリックも送らない")
    }

    func testLongPressWithoutTargetOffersNoPCItems() async throws {
        let r = try await rig("plain")
        r.app.screen.setDisplayable(false)   // 送り先が取れない（表示できない大きさ）
        XCTAssertNil(r.app.screen.currentTarget())
        r.m.longPress(col: 2, row: 1)
        let items = try XCTUnwrap(r.m.menu?.items)
        for pcItem in [LongPressItem.click, .doubleClick, .rightClick, .paste] {
            XCTAssertFalse(items.contains(pcItem), "送り先が無い間は、PC へ送る項目を出さない: \(pcItem)")
        }
        XCTAssertTrue(items.contains(.showKeyboard), "PC へ送らない項目は残る")
    }

    func testLongPressMenuOffersClicksWhileOperable() async throws {
        let r = try await rig("plain")
        r.m.longPress(col: 2, row: 1)
        let items = try XCTUnwrap(r.m.menu?.items)
        XCTAssertTrue(items.contains(.click), "操作できる間は PC へ送る項目を出す")
        XCTAssertTrue(items.contains(.showKeyboard))
    }

    func testClickItemSendsOneClickAndClosesTheMenu() async throws {
        let r = try await rig("plain")
        r.m.longPress(col: 2, row: 1)
        r.m.choose(.click)
        XCTAssertEqual(inputs(r.link), [click(2, 1)])
        XCTAssertNil(r.m.menu, "どの項目を選んでも、メニューは閉じる")
    }

    func testDoubleClickItemSendsTwoClicks() async throws {
        let r = try await rig("plain")
        r.m.longPress(col: 2, row: 1)
        r.m.choose(.doubleClick)
        XCTAssertEqual(inputs(r.link), [click(2, 1) + click(2, 1)])
    }

    func testRightClickItemSendsButtonTwo() async throws {
        let r = try await rig("plain")
        r.m.longPress(col: 2, row: 1)
        r.m.choose(.rightClick)
        XCTAssertEqual(inputs(r.link), [click(2, 1, button: 2)])
    }

    func testPasteItemSendsBracketedPasteWithoutEscape() async throws {
        let r = try await rig("plain")
        r.w.pasteboard.setString("a\u{1B}b")
        r.m.longPress(col: 2, row: 1)
        r.m.choose(.paste)
        XCTAssertEqual(inputs(r.link), [KeyBytes.paste("a\u{1B}b")], "ESC を除いて、囲んで1つにする")
        XCTAssertEqual(inputs(r.link).first?.filter { $0 == 0x1B }.count, 2, "ESC は囲みの2つだけ")
    }

    func testPasteItemWithAnEmptyClipboardSaysSoAndSendsNothing() async throws {
        for empty in [nil, ""] as [String?] {
            let r = try await rig("plain")
            if let empty { r.w.pasteboard.setString(empty) }
            r.m.longPress(col: 2, row: 1)
            r.m.choose(.paste)
            XCTAssertEqual(r.app.ui.toast, "クリップボードが空です", "追加のキーの「貼付」と同じ文を出す")
            XCTAssertNil(r.m.menu, "メニューは閉じる")
            XCTAssertTrue(inputs(r.link).isEmpty, "PC へは何も送らない")
        }
    }

    func testMenuItemAfterStaleTargetSendsNothingAndClosesMenu() async throws {
        let r = try await rig("plain")
        r.m.longPress(col: 2, row: 1)
        r.w.clock.advance(by: .seconds(6))
        r.link.emit(.message(jmsg("screen_closed", ["screen": .int(1)])))
        try await waitFor { r.link.sent.contains { $0["type"]?.stringValue == "screen_open" } && r.app.screen.screenId == nil }
        r.link.emit(.message(jmsg("screen_opened", ["screen": .int(2), "terminal_reply": .bool(false)])))
        try await waitFor { r.app.screen.screenId == 2 }
        let before = inputs(r.link).count
        r.m.choose(.click)
        XCTAssertEqual(inputs(r.link).count, before, "出した時の送り先が今も同じでなければ何も送らない")
        XCTAssertNil(r.m.menu)
    }

    func testChoosingAfterPCChangeDoesNothing() async throws {
        let r = try await rig("https://example.com/x")
        _ = try await addOperable(r.app, r.w, machineOf("B"))
        r.m.longPress(col: 8, row: 1)
        r.app.selectMachine(id: "B")
        XCTAssertNil(r.m.menu, "PC を替えるとメニューは消える")
        r.w.pasteboard.setString("keep")
        r.m.choose(.copyLink)
        XCTAssertEqual(r.w.pasteboard.string, "keep", "消えたメニューの項目は、クリップボードを変えない")
    }

    func testChoosingAfterDismissDoesNothing() async throws {
        let r = try await rig("plain")
        r.m.longPress(col: 2, row: 1)
        r.m.dismissMenu()
        r.m.choose(.click)
        XCTAssertEqual(inputs(r.link), [], "閉じたメニューの項目は、何も送らない")
    }

    func testPhotoItemNeedsTheSameTarget() async throws {
        let r = try await rig("plain")
        var picked = 0
        r.m.onPickPhoto = { picked += 1 }
        r.m.longPress(col: 2, row: 1)
        r.m.choose(.sendPhoto)
        XCTAssertEqual(picked, 1, "送り先が同じなら、写真を選ぶ画面を出す")
        r.m.longPress(col: 2, row: 1)
        r.link.emit(.message(jmsg("screen_closed", ["screen": .int(1)])))
        r.w.clock.advance(by: .seconds(6))
        try await waitFor { r.app.screen.screenId == nil }
        r.m.choose(.sendPhoto)
        XCTAssertEqual(picked, 1, "送り先が無効になっていたら、選ぶ画面を出さない")
    }

    func testChoosingWithoutAMenuDoesNothing() async throws {
        let r = try await rig("plain")
        r.m.choose(.click)
        XCTAssertEqual(inputs(r.link), [])
        XCTAssertNil(r.m.paneText)
    }

    /// 重い出力の途中では、ペインの範囲だけが先に新しくなっている。その間は、画面の文字から決まる項目を出さない
    func testLongPressReadsNoTextWhileOutputIsWaiting() async throws {
        let r = try await rig("see https://example.com/x")
        r.term.hasWaitingOutput = true
        r.m.longPress(col: 8, row: 1)
        let items = try XCTUnwrap(r.m.menu?.items)
        XCTAssertFalse(items.contains(.openLink))
        XCTAssertFalse(items.contains(.copyLink))
        XCTAssertFalse(items.contains(.paneText))
        XCTAssertTrue(items.contains(.click), "文字を使わない項目は出す")
        r.m.dismissMenu()
        r.term.hasWaitingOutput = false
        r.m.longPress(col: 8, row: 1)
        XCTAssertEqual(r.m.menu?.items.contains(.openLink), true)
    }

    func testDismissMenuKeepsPaneText() async throws {
        let r = try await rig("plain line")
        r.m.longPress(col: 2, row: 1)
        r.m.choose(.paneText)
        XCTAssertNotNil(r.m.paneText)
        r.m.longPress(col: 2, row: 1)
        r.m.dismissMenu()
        XCTAssertNil(r.m.menu)
        XCTAssertNotNil(r.m.paneText, "メニューを閉じても、ペインの文字は残る")
    }

    func testLinkItemsOnlyForHttpAndOpenInBrowser() async throws {
        let r = try await rig("see https://example.com/x")
        r.m.longPress(col: 8, row: 1)
        let items = try XCTUnwrap(r.m.menu?.items)
        XCTAssertTrue(items.contains(.openLink))
        XCTAssertTrue(items.contains(.copyLink))
        r.m.choose(.openLink)
        XCTAssertEqual(r.w.urls.opened, [URL(string: "https://example.com/x")!])
    }

    func testCopyLinkPutsTheURLOnThePasteboard() async throws {
        let r = try await rig("see https://example.com/x")
        r.m.longPress(col: 8, row: 1)
        r.m.choose(.copyLink)
        XCTAssertEqual(r.w.pasteboard.string, "https://example.com/x")
        XCTAssertEqual(r.w.urls.opened, [], "コピーでは開かない")
    }

    func testFtpLinkOffersNoLinkItems() async throws {
        let r = try await rig("see ftp://example.com/x")
        r.m.longPress(col: 8, row: 1)
        let items = try XCTUnwrap(r.m.menu?.items)
        XCTAssertFalse(items.contains(.openLink))
        XCTAssertFalse(items.contains(.copyLink))
    }

    func testPathCopyPutsNormalizedPathOnThePasteboard() async throws {
        let r = try await rig("open /tmp/a.png now")
        r.m.longPress(col: 8, row: 1)
        let items = try XCTUnwrap(r.m.menu?.items)
        let copy = items.first { if case .copyPath = $0 { return true }; return false }
        XCTAssertNotNil(copy, "パスの上には「パスをコピー」")
        r.m.choose(try XCTUnwrap(copy))
        XCTAssertEqual(r.w.pasteboard.string, "/tmp/a.png")
    }

    // ペインの文字（B7）

    func testPaneTextCopiesJoinedOrRawAndCloses() async throws {
        let r = try await rig("  aaa\n  bbb")   // 共通の字下げは、すべてコピーでは外れ、元のままでは残る
        r.m.longPress(col: 2, row: 1)
        r.m.choose(.paneText)
        let p = try XCTUnwrap(r.m.paneText)
        XCTAssertNotEqual(p.joined, p.raw, "二つの文字が違う前提（同じなら、取り違えが見えない）")
        r.m.copyPaneText(raw: false)
        XCTAssertEqual(r.w.pasteboard.string, p.joined, "すべてコピー")
        r.w.pasteboard.setString("")
        r.m.copyPaneText(raw: true)
        XCTAssertEqual(r.w.pasteboard.string, p.raw, "元のままコピー")
        XCTAssertNotNil(r.m.paneText, "コピーでは閉じない")
        r.m.closePaneText()
        XCTAssertNil(r.m.paneText)
    }

    // スクロール（C6・B15）

    func testDraggingTenRowsSendsThreeWheelsInOneInput() async throws {
        let r = try await rig()
        r.m.dragBegan()
        r.m.dragged(rows: 10, col: 4, row: 3)
        XCTAssertEqual(inputs(r.link), [wheelUp(3, 4, 3)], "3つを1通にまとめる")
    }

    func testFirstDraggedCellAndTargetAreKept() async throws {
        let r = try await rig()
        r.m.dragBegan()
        r.m.dragged(rows: 3, col: 2, row: 2)
        r.m.dragged(rows: 3, col: 5, row: 5)
        XCTAssertEqual(inputs(r.link), [wheelUp(1, 2, 2), wheelUp(1, 2, 2)], "ホイールの相手は、引きずり始めたマス")
    }

    func testDragBeganResetsTheRemainder() async throws {
        let r = try await rig()
        r.m.dragBegan()
        r.m.dragged(rows: 2, col: 2, row: 2)
        r.m.dragBegan()
        r.m.dragged(rows: 1, col: 2, row: 2)
        XCTAssertEqual(inputs(r.link), [], "前の操作の端数 2 は持ち越さない（持ち越すと、1 + 2 で 1つ出てしまう）")
        r.m.dragged(rows: 2, col: 2, row: 2)
        XCTAssertEqual(inputs(r.link), [wheelUp(1, 2, 2)], "新しい操作の 1 + 2 で 1つ")
    }

    func testDragWhileLockedSendsNothingAndEndsTheOperation() async throws {
        let r = try await rig()
        r.app.connections.lock(source: "A", reason: .operateExpired)
        r.m.dragBegan()
        r.m.dragged(rows: 9, col: 2, row: 2)
        XCTAssertEqual(inputs(r.link), [])
        XCTAssertNil(r.app.ui.toast)
    }

    func testDragWithoutTargetEndsTheOperation() async throws {
        let r = try await rig()
        r.app.screen.setDisplayable(false)   // 送り先が取れない
        r.m.dragBegan()
        r.m.dragged(rows: 9, col: 2, row: 2)
        r.app.screen.setDisplayable(true)    // 送り先が戻る（同じ操作の続きは、送らない）
        let before = inputs(r.link).count
        r.m.dragged(rows: 9, col: 2, row: 2)
        XCTAssertEqual(inputs(r.link).count, before, "送り先が無かった操作は、戻っても続きを送らない")
        r.m.dragBegan()
        r.m.dragged(rows: 3, col: 2, row: 2)
        XCTAssertEqual(inputs(r.link).last, wheelUp(1, 2, 2), "次の操作からは送る")
    }

    func testDragInertiaSendsWheelsOverTimeAndStopsAtTheEnd() async throws {
        let r = try await rig()
        let base = r.w.clock.waiting
        r.m.dragBegan()
        r.m.dragged(rows: 0.5, col: 2, row: 2)
        r.m.dragEnded(velocityRows: 300, col: 2, row: 2)
        try await stepInertia(r.w, 1, base: base)
        r.w.clock.advance(by: .seconds(60))   // 十分に長い。起こされた1こまが、総距離まで送る
        await settle()
        if r.w.clock.waiting > base {          // 最後の1こま（差が 0 になって止まる）
            r.w.clock.advance(by: .milliseconds(16))
            await settle()
        }
        let total = inputs(r.link).reduce(0) { $0 + $1.count / KeyBytes.wheel(up: true, col: 2, row: 2).count }
        XCTAssertGreaterThan(total, 0, "慣性で、ホイールが出る")
        let expected = Int(TerminalGestures.inertia(velocity: 300, elapsed: 1000) / 3)
        XCTAssertLessThanOrEqual(abs(total - expected), 1, "総距離の 3 行ごとに1つ（端数は 1 つまで違う）")
        let before = inputs(r.link).count
        XCTAssertEqual(r.w.clock.waiting, base, "減り切ったら、慣性の待ちは残らない")
        r.w.clock.advance(by: .seconds(5))
        await settle()
        XCTAssertEqual(inputs(r.link).count, before, "終わった後は何も送らない")
    }

    func testInertiaKeepsTheCellWhereTheDragStarted() async throws {
        let r = try await rig()
        let base = r.w.clock.waiting
        r.m.dragBegan()
        r.m.dragged(rows: 0.5, col: 2, row: 2)
        r.m.dragEnded(velocityRows: 300, col: 9, row: 9)
        try await stepInertia(r.w, 3, base: base)
        r.w.clock.advance(by: .seconds(60))
        await settle()
        let all = inputs(r.link)
        XCTAssertFalse(all.isEmpty)
        let size = wheelUp(1, 2, 2).count
        XCTAssertTrue(all.allSatisfy { !$0.isEmpty && $0 == wheelUp($0.count / size, 2, 2) }, "慣性の分も、始めたマス（2,2）へ送る")
    }

    func testInertiaEndsWhenThePCMenuAppears() async throws {
        let r = try await rig()
        let base = r.w.clock.waiting
        r.m.dragBegan()
        r.m.dragged(rows: 0.5, col: 2, row: 2)
        r.m.dragEnded(velocityRows: 300, col: 2, row: 2)
        try await stepInertia(r.w, 1, base: base)
        try showPCMenu(r)
        try await waitFor { r.app.screen.menu != nil }
        let before = inputs(r.link).count
        r.w.clock.advance(by: .seconds(10))
        await settle()
        XCTAssertEqual(inputs(r.link).count, before, "PC のメニューの間の慣性は、続けて送らない（.held で終わる）")
        XCTAssertEqual(r.w.clock.waiting, base)
    }

    func testDragBeganStopsInertia() async throws {
        let r = try await rig()
        let base = r.w.clock.waiting
        r.m.dragBegan()
        r.m.dragged(rows: 0.5, col: 2, row: 2)
        r.m.dragEnded(velocityRows: 300, col: 2, row: 2)
        try await stepInertia(r.w, 3, base: base)
        r.m.dragBegan()
        await settle()
        XCTAssertEqual(r.w.clock.waiting, base, "指を置いたら、慣性の待ちを止める")
        let before = inputs(r.link).count
        r.w.clock.advance(by: .seconds(10))
        await settle()
        XCTAssertEqual(inputs(r.link).count, before, "その後は、ホイールが1つも出ない")
    }

    func testInertiaStopsWhenASendFails() async throws {
        let r = try await rig()
        let base = r.w.clock.waiting
        r.m.dragBegan()
        r.m.dragged(rows: 0.5, col: 2, row: 2)
        r.m.dragEnded(velocityRows: 300, col: 2, row: 2)
        try await stepInertia(r.w, 1, base: base)
        r.link.setAccepts(false)   // 次の送りが届かない（.sent 以外）
        try await stepInertia(r.w, 1, base: base)
        await settle()
        let before = inputs(r.link).count
        r.w.clock.advance(by: .seconds(10))
        await settle()
        XCTAssertEqual(inputs(r.link).count, before, "送れなかった時点で慣性も止まり、以後は送らない")
        XCTAssertEqual(r.w.clock.waiting, base)
    }

    func testInertiaStopsWhenTheCurrentPCIsSwept() async throws {
        let r = try await rig()
        let base = r.w.clock.waiting
        r.m.dragBegan()
        r.m.dragged(rows: 0.5, col: 2, row: 2)
        r.m.dragEnded(velocityRows: 300, col: 2, row: 2)
        try await stepInertia(r.w, 1, base: base)
        r.m.sweep(.transportLost(source: "A"))
        await settle()
        let before = inputs(r.link).count
        r.w.clock.advance(by: .seconds(10))
        await settle()
        XCTAssertEqual(inputs(r.link).count, before, "今の PC の切れた片付けの後は、ホイールが1つも出ない")
        XCTAssertEqual(r.w.clock.waiting, base)
    }

    func testInertiaStopsWhenTheConnectionDrops() async throws {
        let r = try await rig()
        let base = r.w.clock.waiting
        r.m.dragBegan()
        r.m.dragged(rows: 0.5, col: 2, row: 2)
        r.m.dragEnded(velocityRows: 300, col: 2, row: 2)
        try await stepInertia(r.w, 1, base: base)
        r.link.close()
        try await waitFor { r.app.connections.sources["A"]?.auth != .operable }
        let before = inputs(r.link).count
        r.w.clock.advance(by: .seconds(10))
        await settle()
        XCTAssertEqual(inputs(r.link).count, before, "切れた後は、ホイールが1つも出ない")
        XCTAssertEqual(r.w.clock.waiting, base)
    }

    func testInertiaStopsWhenTheTerminalIsNotDisplayable() async throws {
        let r = try await rig()
        let base = r.w.clock.waiting
        r.m.dragBegan()
        r.m.dragged(rows: 0.5, col: 2, row: 2)
        r.m.dragEnded(velocityRows: 300, col: 2, row: 2)
        try await stepInertia(r.w, 1, base: base)
        r.app.screen.setDisplayable(false)   // 表示できない大きさ（E24）
        try await stepInertia(r.w, 1, base: base)
        await settle()
        let before = inputs(r.link).count
        r.w.clock.advance(by: .seconds(10))
        await settle()
        XCTAssertEqual(inputs(r.link).count, before, "表示できない間は、慣性も送らない")
        XCTAssertEqual(r.w.clock.waiting, base)
    }

    func testSelectingAnotherPCStopsInertia() async throws {
        let r = try await rig()
        let b = try await addOperable(r.app, r.w, machineOf("B"))
        r.m.dragBegan()
        r.m.dragged(rows: 0.5, col: 2, row: 2)
        let base = r.w.clock.waiting
        r.m.dragEnded(velocityRows: 300, col: 2, row: 2)
        try await stepInertia(r.w, 1, base: base)
        let before = inputs(r.link).count
        try await selectOpenedB(r, b)
        for _ in 0..<20 {   // 慣性の1こまずつ進める（一度に進めると、続きが1回しか動かない）
            r.w.clock.advance(by: .milliseconds(16))
            await settle()
        }
        XCTAssertEqual(inputs(r.link).count, before, "PC を替えた後は、A へ1つも送らない")
        XCTAssertEqual(inputs(b), [], "替えた先の PC へも送らない")
        r.m.tap((1, 1))
        XCTAssertEqual(inputs(b), [click(1, 1)], "新しいタップは B へ送れる")
        XCTAssertEqual(r.w.clock.waiting, base, "慣性の待ちも残らない")
    }

    // ピンチ（C7・B12）

    func testPinchLimitsAndSavesTheSize() async throws {
        let prefs = MemPrefs()
        let r = try await rig(prefs: prefs)
        r.m.terminalAttached()
        XCTAssertEqual(r.term.fontSize, 13, "保存値が無ければ 13")
        r.m.pinchChanged(scale: 100)
        r.m.pinchEnded()
        XCTAssertEqual(r.term.fontSize, 28, "上限 28")
        XCTAssertEqual(prefs.double("terminalFontSize"), 28, "確定した値を保存する")
        r.m.pinchChanged(scale: 0.01)
        r.m.pinchEnded()
        XCTAssertEqual(r.term.fontSize, 7, "下限 7")
    }

    /// 指2本の途中で設定が開いて、設定で大きさを変えた後に、離した知らせ（取り消しでも来る）が来ても、設定で選んだ大きさを上書きしない
    func testPinchEndedWhileSettingsShownKeepsTheChosenSize() async throws {
        let prefs = MemPrefs()
        let r = try await rig(prefs: prefs)
        r.m.terminalAttached()          // 13 を当てた
        r.m.pinchChanged(scale: 2)      // 指2本の途中
        r.app.ui.showSettings = true
        let settings = SettingsModel(app: r.app)
        settings.stepFont(by: 5)        // 設定で 18 にする（保存 18）
        r.m.pinchEnded()                // 離した（取り消しでも来る）
        XCTAssertEqual(r.term.fontSize, 13, "設定の間は端末を変えない")
        XCTAssertEqual(settings.terminalFontSize, 18, "見えている値は、設定で選んだ 18")
        XCTAssertEqual(prefs.double("terminalFontSize"), 18, "保存も 18")
        r.app.ui.showSettings = false
        r.m.applySavedTextSize()
        XCTAssertEqual(r.term.fontSize, 18, "閉じた後は、設定で選んだ 18")
    }

    /// ピンチで確定した後に設定を開き直しても、見えている値を読み直し、そこから続けて変えられる
    func testPinchThenReopenSettingsStepsFromTheSavedSize() async throws {
        let prefs = MemPrefs()
        let r = try await rig(prefs: prefs)
        r.m.terminalAttached()
        r.m.pinchChanged(scale: 2)
        r.m.pinchEnded()                // 26 に確定して保存
        XCTAssertEqual(prefs.double("terminalFontSize"), 26)
        let settings = SettingsModel(app: r.app)
        settings.reloadTerminalFontSize()
        XCTAssertEqual(settings.terminalFontSize, 26, "開き直すと、保存の 26 を読む")
        settings.stepFont(by: 1)
        XCTAssertEqual(settings.terminalFontSize, 27)
        XCTAssertEqual(prefs.double("terminalFontSize"), 27, "続けて変えた値を保存する")
    }

    func testPinchEndedAgainDoesNotScaleTwice() async throws {
        let prefs = MemPrefs()
        let r = try await rig(prefs: prefs)
        r.m.terminalAttached()
        r.m.pinchChanged(scale: 2)
        r.m.pinchEnded()
        XCTAssertEqual(r.term.fontSize, 26)
        r.m.pinchEnded()
        XCTAssertEqual(r.term.fontSize, 26, "離した後にもう一度離しても、倍率は掛け直さない")
    }

    func testPinchExactlyAQuarterPointIsSaved() async throws {
        let prefs = MemPrefs(["terminalFontSize": 16])
        let r = try await rig(prefs: prefs)
        r.m.terminalAttached()
        r.m.pinchChanged(scale: 1.015625)   // 16 × 1.015625 = 16.25（ちょうど 0.25 ぶん）
        r.m.pinchEnded()
        XCTAssertEqual(prefs.double("terminalFontSize"), 16.25, "0.25 ちょうどは確定する")
    }

    func testPinchSmallChangeIsNotSaved() async throws {
        let prefs = MemPrefs()
        let r = try await rig(prefs: prefs)
        r.m.terminalAttached()
        r.m.pinchChanged(scale: 1.01)
        r.m.pinchEnded()
        XCTAssertNil(prefs.double("terminalFontSize"), "0.25 未満の変化は確定しない")
        XCTAssertEqual(r.term.fontSize, 13)
    }

    func testTerminalAttachedUsesSavedSizeClamped() async throws {
        let r = try await rig(prefs: MemPrefs(["terminalFontSize": 40]))
        r.m.terminalAttached()
        XCTAssertEqual(r.term.fontSize, 28, "保存値は 7〜28 に丸めて入れる")
    }

    func testTerminalAttachedWithoutSavedSizeUsesThirteen() async throws {
        let r = try await rig(prefs: MemPrefs())
        r.m.terminalAttached()
        XCTAssertEqual(r.term.fontSize, 13, "保存値が無ければ 13")
    }

    // 片付け・PC の選び替え（7.6）

    func testSweepTransportLostKeepsMenuButSweepMachineClosesIt() async throws {
        let r = try await rig("plain line")
        r.m.longPress(col: 2, row: 1)
        r.m.choose(.paneText)
        r.m.longPress(col: 2, row: 1)
        r.m.sweep(.transportLost(source: "A"))
        XCTAssertNotNil(r.m.menu, "切れても、長押しのメニューは残る（閲覧のみで使う）")
        XCTAssertNotNil(r.m.paneText, "切れても、ペインの文字は残る")
        r.m.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertNil(r.m.menu, "鍵がかかったら閉じる")
        XCTAssertNil(r.m.paneText, "ペインの文字も閉じる")
    }

    func testSweepAllClosesMenuAndPaneText() async throws {
        let r = try await rig("plain line")
        r.m.longPress(col: 2, row: 1)
        r.m.choose(.paneText)
        r.m.longPress(col: 2, row: 1)
        r.m.sweep(.all)
        XCTAssertNil(r.m.menu)
        XCTAssertNil(r.m.paneText)
    }

    func testSweepOfAnotherPCKeepsTheTapCell() async throws {
        let r = try await rig()
        r.m.tap((3, 2))
        r.m.sweep(.transportLost(source: "B"))
        r.m.doubleTap()
        XCTAssertEqual(inputs(r.link), [click(3, 2), click(3, 2)], "別の PC の片付けでは、今見ている PC のタップの覚えを消さない")
    }

    func testSweepOfAnotherPCKeepsTheMenu() async throws {
        let r = try await rig("plain")
        r.m.longPress(col: 2, row: 1)
        r.m.sweep(.machine(source: "B", reason: .operateExpired))
        XCTAssertNotNil(r.m.menu, "今見ている PC のものでなければ、残す")
    }

    func testSelectingAnotherPCClosesMenuAndPaneText() async throws {
        let r = try await rig("plain line")
        _ = try await addOperable(r.app, r.w, machineOf("B"))
        r.m.longPress(col: 2, row: 1)
        r.m.choose(.paneText)
        r.m.longPress(col: 2, row: 1)
        r.app.selectMachine(id: "B")
        XCTAssertNil(r.m.menu)
        XCTAssertNil(r.m.paneText)
    }

    // メディア（B12・C8）

    func testOpenMediaOnReadOnlyWithoutCacheShowsTheToast() async throws {
        let r = try await rig("open /tmp/a.png now")
        r.m.longPress(col: 8, row: 1)
        r.link.close()
        try await waitFor { r.app.connections.sources["A"]?.auth != .operable }
        r.m.longPress(col: 8, row: 1)
        let items = try XCTUnwrap(r.m.menu?.items)
        XCTAssertFalse(items.contains(.click), "閲覧のみでは PC へ送る項目を出さない")
        XCTAssertFalse(items.contains(.sendPhoto))
        XCTAssertFalse(items.contains(.sendFile))
        XCTAssertTrue(items.contains(.paneText), "この文字は空白だけでないので、ペインの文字がある")
        let open = items.first { if case .openMedia = $0 { return true }; return false }
        r.m.choose(try XCTUnwrap(open))
        XCTAssertEqual(r.app.ui.toast, "顔・指紋で開いて接続中にすると取得できます")
        XCTAssertEqual(r.link.sent.filter { $0["type"]?.stringValue == "media_fetch" }.count, 0)
    }

    func testOpenMediaWhileOperableSendsFetch() async throws {
        let r = try await rig("open /tmp/a.png now")
        r.m.longPress(col: 8, row: 1)
        let open = try XCTUnwrap(r.m.menu?.items.first { if case .openMedia = $0 { return true }; return false })
        r.m.choose(open)
        XCTAssertEqual(r.link.sent.filter { $0["type"]?.stringValue == "media_fetch" }.count, 1, "操作できる間は取得を頼む")
        XCTAssertNil(r.app.ui.toast)
        XCTAssertNil(r.m.menu)
    }

    func testOpenMediaAfterConnectionDroppedShowsSameToast() async throws {
        let r = try await rig("open /tmp/a.png now")
        r.m.longPress(col: 8, row: 1)
        let open = try XCTUnwrap(r.m.menu?.items.first { if case .openMedia = $0 { return true }; return false })
        r.link.close()
        try await waitFor { r.app.connections.sources["A"]?.auth != .operable }
        r.m.choose(open)
        XCTAssertEqual(r.app.ui.toast, "顔・指紋で開いて接続中にすると取得できます", "通信が切れてから選んでも、何もしないにはならない")
    }

    // 文字の大きさ（U13 の a）。設定では、見本と保存だけ。端末へは、設定を閉じた時に当てる

    func testStepFontClampsToSevenAndTwentyEightAndSaves() async throws {
        let prefs = MemPrefs()
        let r = try await rig(prefs: prefs)
        let settings = SettingsModel(app: r.app)
        XCTAssertEqual(settings.terminalFontSize, 13, "保存値が無ければ 13")
        settings.stepFont(by: 100)
        XCTAssertEqual(settings.terminalFontSize, 28, "上限 28")
        XCTAssertEqual(prefs.double("terminalFontSize"), 28, "変えた値を保存する")
        settings.stepFont(by: -100)
        XCTAssertEqual(settings.terminalFontSize, 7, "下限 7")
        XCTAssertEqual(prefs.double("terminalFontSize"), 7)
    }

    func testStepFontDoesNotTouchTheTerminal() async throws {
        let r = try await rig()
        r.m.terminalAttached()
        let before = r.term.fontSizeSets
        let settings = SettingsModel(app: r.app)
        settings.stepFont(by: 5)
        XCTAssertEqual(settings.terminalFontSize, 18)
        XCTAssertEqual(r.term.fontSize, 13, "設定で変えても、端末の文字は変わらない")
        XCTAssertEqual(r.term.fontSizeSets, before, "端末へ、一度も入れていない")
    }

    func testResetFontGoesToThirteenAndSaves() async throws {
        let prefs = MemPrefs(["terminalFontSize": 20])
        let r = try await rig(prefs: prefs)
        let settings = SettingsModel(app: r.app)
        XCTAssertEqual(settings.terminalFontSize, 20, "開いた時に保存値を読む")
        settings.resetFont()
        XCTAssertEqual(settings.terminalFontSize, 13)
        XCTAssertEqual(prefs.double("terminalFontSize"), 13)
    }

    func testApplySavedTextSizeAppliesOnlyWhenCalled() async throws {
        let r = try await rig()
        r.m.terminalAttached()
        let settings = SettingsModel(app: r.app)
        settings.stepFont(by: 5)
        XCTAssertEqual(r.term.fontSize, 13, "閉じるまでは、端末は前のまま")
        r.m.applySavedTextSize()
        XCTAssertEqual(r.term.fontSize, 18, "閉じた時に、保存値を端末へ当てる")
    }

    func testTerminalAttachedWhileSettingsShownKeepsTheAppliedSize() async throws {
        let r = try await rig()
        r.m.terminalAttached()   // 13 を当てた
        r.app.ui.showSettings = true
        let settings = SettingsModel(app: r.app)
        settings.stepFont(by: 5)   // 保存は 18
        r.m.terminalAttached()   // 設定を出したまま、端末が付け直された
        XCTAssertEqual(r.term.fontSize, 13, "設定の間は、当てた大きさを使う（変えた値は閉じた後）")
        r.app.ui.showSettings = false
        r.m.applySavedTextSize()
        XCTAssertEqual(r.term.fontSize, 18)
    }

    func testTerminalAttachedAfterSettingsClosedUsesTheSavedSize() async throws {
        let r = try await rig()
        r.m.terminalAttached()
        r.app.ui.showSettings = true
        SettingsModel(app: r.app).stepFont(by: 5)
        r.app.ui.showSettings = false
        r.m.terminalAttached()
        XCTAssertEqual(r.term.fontSize, 18, "閉じた後に付いたら、保存値を使う")
    }
}

/// キーボードが画面に出ている時の、なぞり・ピンチの始まりで閉じる操作と、その途中で画面の大きさが変わった時の試験
@MainActor final class TerminalKeyboardScrollTests: XCTestCase {
    /// 閉じた回数（画面の側と同じ入口を、試験の中で入れる）
    private final class Counts { var closes = 0 }

    private func scrollRig(keyboardShown: Bool = true) async throws -> (Rig, Counts) {
        let r = try await rig()
        let counts = Counts()
        r.m.keyboardShown = { keyboardShown }
        r.m.onCloseKeyboard = { counts.closes += 1 }
        return (r, counts)
    }

    /// PC へ送った大きさ（送った順）
    private func resizes(_ r: Rig) -> [JSONValue] { r.link.sent.filter { $0["type"]?.stringValue == "screen_resize" } }

    /// 時計を少しずつ進める（慣性の1こまと、大きさの待ちを、本当の順に起こす）
    private func pass(_ r: Rig, _ milliseconds: Int) async {
        var left = milliseconds
        while left > 0 {
            r.w.clock.advance(by: .milliseconds(min(left, 16)))
            left -= 16
            await settle()
        }
    }

    func testScrollBeganClosesTheKeyboard() async throws {
        let (r, c) = try await scrollRig()
        r.m.gestureScrollBegan()
        XCTAssertEqual(c.closes, 1, "キーボードが出ていれば、閉じる")
    }

    func testScrollBeganWithoutTheKeyboardDoesNothing() async throws {
        let (r, c) = try await scrollRig(keyboardShown: false)
        r.m.gestureScrollBegan()
        XCTAssertEqual(c.closes, 0, "キーボードが出ていなければ、閉じる操作（takeKeys の入口）を呼ばない")
    }

    /// PC の画面の、ペインの範囲の知らせ。上3割・下7割に分けてある（1行目は見出し、間に枠の1行。上は 1、下は 2 番）。
    /// 24 行: 上 2〜8行目・下 10〜24行目。48 行: 上 2〜15行目・下 17〜48行目
    private enum Drawn {
        case split
        case stale       // 大きさだけ新しく、範囲は 24 行のまま（PC が、並べ直す前に1度知らせる）
        case covered     // 通知などが重なっていて、範囲が無い
        case upperOnly   // 下のペインが閉じた
    }
    private func drew(_ r: Rig, rows: Int, _ drawn: Drawn = .split) async throws {
        let laid = drawn == .stale ? 24 : rows, upper = laid == 24 ? 7 : 14
        let panes = switch drawn {
        case .split, .stale: #"{"id":1,"x":0,"y":1,"w":80,"h":\#(upper)},{"id":2,"x":0,"y":\#(upper + 2),"w":80,"h":\#(laid - upper - 2)}"#
        case .covered: ""
        case .upperOnly: #"{"id":1,"x":0,"y":1,"w":80,"h":\#(rows - 1)}"#
        }
        try await signal(r, #"{"kind":"panes","cols":80,"rows":\#(rows),"panes":[\#(panes)]}"#)
    }
    /// スペースの一覧が全面に開いている間は、入力欄を隠しているので、「キーボードを出す」を並べない。閉じれば戻る
    func testLongPressOffersNoKeyboardWhileTheSpacesListIsOpen() async throws {
        let r = try await rig("plain")
        try await signal(r, #"{"kind":"panes","cols":80,"rows":24,"panes":[{"id":1,"x":1,"y":3,"w":78,"h":20}],"spaces":false}"#)
        try await signal(r, #"{"kind":"panes","cols":80,"rows":24,"panes":[],"spaces":true}"#)
        XCTAssertTrue(r.app.screen.spacesOpen, "前提: 一覧が開いている")
        r.m.longPress(col: 2, row: 1)
        let items = try XCTUnwrap(r.m.menu?.items)
        XCTAssertFalse(items.contains(.showKeyboard))
        XCTAssertTrue(items.contains(.click), "一覧の行を押す項目は残る")
        try await signal(r, #"{"kind":"panes","cols":80,"rows":24,"panes":[{"id":1,"x":1,"y":3,"w":78,"h":20}],"spaces":false}"#)
        r.m.longPress(col: 2, row: 1)
        XCTAssertEqual(r.m.menu?.items.contains(.showKeyboard), true)
    }

    /// ikesu の合図を1つ届け、受け終わるまで待つ
    private func signal(_ r: Rig, _ json: String) async throws {
        let bytes = Data([0x1B]) + Data("]7767;ikesu-ui;\(Data(json.utf8).base64EncodedString())".utf8) + Data([0x07])
        r.link.emit(.message(jmsg("screen_data", ["screen": .int(1), "data": .string(bytes.base64EncodedString())])))
        await settle()
    }

    /// 24 行の画面で操作を始め、48 行に広げて、PC が並べ直すのを待つ所まで進める
    private func waitingForRedraw() async throws -> Rig {
        let (r, _) = try await scrollRig()
        try await drew(r, rows: 24)
        r.m.dragBegan()
        r.app.screen.viewSize(cols: 80, rows: 48)
        await pass(r, 208)
        XCTAssertEqual(resizes(r).count, 1)
        XCTAssertEqual(r.app.screen.redraw, .pending)
        return r
    }

    /// 指を置いたままでも、広がった大きさを PC へ送る（指を離すのを待たない）。続きのホイールは、同じペインの新しい場所へ送る
    func testResizeIsSentWhileTheFingerIsDownAndTheWheelFollowsThePane() async throws {
        let (r, _) = try await scrollRig()
        try await drew(r, rows: 24)
        r.m.dragBegan()
        r.m.gestureScrollBegan()
        r.m.dragged(rows: 3, col: 20, row: 8)   // 上のペインの、いちばん下
        XCTAssertEqual(inputs(r.link), [wheelUp(1, 20, 8)])
        r.app.screen.viewSize(cols: 80, rows: 48)   // キーボードが閉じて、端末が広がった
        r.m.dragged(rows: 3, col: 20, row: 8)
        XCTAssertEqual(inputs(r.link).last, wheelUp(1, 20, 8), "大きさを送る前は、PC は前の並び")
        await pass(r, 208)
        XCTAssertEqual(resizes(r).count, 1, "指を置いたままでも送る")
        XCTAssertEqual(resizes(r).last?["rows"]?.intValue, 48)
        try await drew(r, rows: 48)
        r.m.dragged(rows: 3, col: 20, row: 8)
        XCTAssertEqual(inputs(r.link).last, wheelUp(1, 20, 15), "上のペインの中（画面全体の比で写すと 16行目 = 枠になる）")
    }

    /// 並べ直すのを待つ間のホイールは溜めて、動かした順のまま、まとめて送る（往復した分を打ち消さない）。大きさだけ新しい知らせでは、まだ送らない
    func testWheelsWaitForTheRedrawAndKeepTheirOrder() async throws {
        let r = try await waitingForRedraw()
        for rows in [3.0, 3, -3] { r.m.dragged(rows: rows, col: 20, row: 10) }   // 下のペインの、いちばん上
        XCTAssertEqual(inputs(r.link), [], "PC がまだ前の並びかもしれないので送らない")
        try await drew(r, rows: 48, .stale)
        r.m.dragged(rows: 3, col: 20, row: 10)
        XCTAssertEqual(inputs(r.link), [], "大きさだけ新しく、ペインはまだ前の場所")
        try await drew(r, rows: 48)
        r.m.dragged(rows: 3, col: 20, row: 10)
        XCTAssertEqual(inputs(r.link), [wheelUp(2, 20, 18) + KeyBytes.wheel(up: false, col: 20, row: 18) + wheelUp(2, 20, 18)])
    }

    /// 溜めたまま指を離しても、並べ直した後に送り、待ちを残さない（速さが無くても）
    func testWaitingWheelsAreSentAfterTheFingerIsLifted() async throws {
        let r = try await waitingForRedraw()
        let base = r.w.clock.waiting
        r.m.dragged(rows: 6, col: 20, row: 10)
        r.m.dragEnded(velocityRows: 0, col: 20, row: 10)
        await settle()
        await pass(r, 160)
        XCTAssertEqual(inputs(r.link), [])
        try await drew(r, rows: 48)
        await pass(r, 32)
        XCTAssertEqual(inputs(r.link), [wheelUp(2, 20, 18)])
        XCTAssertEqual(r.w.clock.waiting, base, "送り終えたら、待ちは残らない")
    }

    /// 並べ直すのを待つ間に始めた次の操作も、見えていたペインへ送る（前の操作の、溜めた分は捨てる = 指を置いたら止まる）
    func testADragStartedBeforeTheRedrawFollowsThePaneItSaw() async throws {
        let r = try await waitingForRedraw()
        r.m.dragged(rows: 6, col: 20, row: 3)
        r.m.dragBegan()
        try await drew(r, rows: 48)   // 最初に動く前に、並びが替わった
        r.m.dragged(rows: 3, col: 20, row: 10)   // 前の画面の下のペイン（新しい画面では、上のペインの場所）
        XCTAssertEqual(inputs(r.link), [wheelUp(1, 20, 18)])
        r.m.dragBegan()
        r.m.dragged(rows: 3, col: 20, row: 10)
        XCTAssertEqual(inputs(r.link).last, wheelUp(1, 20, 10), "並べ直した後に始めた操作は、押したマスのまま")
    }

    /// 待つ間に始めた操作は、知らせが来ないまま時間が切れたら、送らずに終える（PC がもう並べ直していれば、別のペインへ行くため）。その後に始めた操作は送る
    func testADragStartedBeforeTheRedrawIsDroppedWhenTheNoticeNeverComes() async throws {
        let r = try await waitingForRedraw()
        r.m.dragBegan()
        r.m.dragged(rows: 3, col: 20, row: 10)
        await pass(r, 1008)
        r.m.dragged(rows: 3, col: 20, row: 10)
        XCTAssertEqual(inputs(r.link), [])
        r.m.dragBegan()
        r.m.dragged(rows: 3, col: 20, row: 10)
        XCTAssertEqual(inputs(r.link), [wheelUp(1, 20, 10)])
    }

    /// 待つ間に PC のメニューが出たら、操作を終える（メニューが消えた後に、溜めた分を送らない）
    func testAMenuDuringTheWaitEndsTheDrag() async throws {
        let r = try await waitingForRedraw()
        r.m.dragged(rows: 3, col: 20, row: 10)
        try showPCMenu(r)
        try await waitFor { r.app.screen.menu != nil }
        r.m.dragged(rows: 3, col: 20, row: 10)
        try await signal(r, #"{"kind":"none"}"#)
        XCTAssertTrue(r.app.screen.acceptsUserInput)
        try await drew(r, rows: 48)
        r.m.dragged(rows: 3, col: 20, row: 10)
        XCTAssertEqual(inputs(r.link), [])
    }

    /// 送っている途中で通知が重なっても（範囲が無くなる）、大きさが変わらなければ、最後に確かめたマスへ送り続ける。大きさを変えた後でも同じ
    func testANoticeOverTheScreenDoesNotStopTheDrag() async throws {
        let r = try await waitingForRedraw()
        try await drew(r, rows: 48)
        r.m.dragged(rows: 3, col: 20, row: 10)
        try await drew(r, rows: 48, .covered)
        r.m.dragged(rows: 3, col: 20, row: 10)
        try await drew(r, rows: 48)
        r.m.dragged(rows: 3, col: 20, row: 10)
        XCTAssertEqual(inputs(r.link), Array(repeating: wheelUp(1, 20, 18), count: 3))
    }

    /// なぞっているペインが消えたら、大きさが同じでも、操作を終える（同じマスにある別のペインへ送らない）
    func testTheDragEndsWhenItsPaneIsClosed() async throws {
        let (r, _) = try await scrollRig()
        try await drew(r, rows: 24)
        r.m.dragBegan()
        r.m.dragged(rows: 3, col: 20, row: 10)
        try await drew(r, rows: 24, .upperOnly)
        r.m.dragged(rows: 3, col: 20, row: 10)
        XCTAssertEqual(inputs(r.link).count, 1)
        r.m.dragBegan()
        r.m.dragged(rows: 3, col: 20, row: 10)
        XCTAssertEqual(inputs(r.link).count, 2, "次の操作は、見えているペインへ送る")
    }

    /// ペインの範囲が分からないまま大きさが変わったら、送らずに操作を終える（何か重なっている・範囲を知らせない PC）。次の操作は送れる
    func testTheDragEndsWhenThePaneIsUnknownAfterAResize() async throws {
        for knows in [true, false] {
            let (r, _) = try await scrollRig()
            if knows { try await drew(r, rows: 24, .covered) }
            r.m.dragBegan()
            r.m.dragged(rows: 3, col: 20, row: 10)
            XCTAssertEqual(inputs(r.link).count, 1, "大きさが同じなら送る（範囲が来る PC: \(knows)）")
            r.app.screen.viewSize(cols: 80, rows: 48)
            await pass(r, 208)
            r.m.dragged(rows: 3, col: 20, row: 10)
            await pass(r, 1008)
            r.m.dragged(rows: 3, col: 20, row: 10)
            XCTAssertEqual(inputs(r.link).count, 1, "分からない所へは送らない")
            r.m.dragBegan()
            r.m.dragged(rows: 3, col: 20, row: 10)
            XCTAssertEqual(inputs(r.link).count, 2, "次の操作は送れる")
        }
    }

    /// 休まずにはじき続けても、大きさは最初の待ち（0.2秒）の後に送る（はじくたびに先へ延びると、読み進める間ずっと、キーボードのあった所が空く）
    func testFlickingWithoutAPauseDoesNotPostponeTheResize() async throws {
        let (r, _) = try await scrollRig()
        r.m.dragBegan()
        r.m.gestureScrollBegan()
        r.app.screen.viewSize(cols: 80, rows: 48)
        for n in 0..<4 {
            if n > 0 {
                r.m.dragBegan()   // 余韻の途中で、次の指
                r.m.gestureScrollBegan()
            }
            r.m.dragged(rows: 4, col: 20, row: 10)
            r.m.dragEnded(velocityRows: 300, col: 20, row: 10)
            await settle()
            await pass(r, 64)
        }
        XCTAssertEqual(resizes(r).count, 1, "4回はじく間（約0.26秒）に、1通だけ送る")
        XCTAssertEqual(resizes(r).last?["rows"]?.intValue, 48)
    }

    /// (重大2) 慣性の途中で、表示できない大きさになる: ホイールはそれ以上増えない。表示できる大きさに戻して知らせると、その大きさが1通だけ送られる
    func testTooSmallDuringInertiaStopsWheelsAndResizesOnceWhenShownAgain() async throws {
        let (r, _) = try await scrollRig()
        let base = r.w.clock.waiting
        r.m.dragBegan()
        r.m.gestureScrollBegan()
        r.m.dragged(rows: 0.5, col: 2, row: 2)
        r.m.dragEnded(velocityRows: 300, col: 2, row: 2)
        try await stepInertia(r.w, 2, base: base)
        let wheelsBefore = inputs(r.link).count
        XCTAssertGreaterThan(wheelsBefore, 0, "慣性で、ホイールが送られている")

        r.app.screen.setDisplayable(false)   // 20列に足りない（端末の側の知らせ）
        await pass(r, 80)
        XCTAssertEqual(inputs(r.link).count, wheelsBefore, "表示できなくなった後は、慣性がホイールを増やさない")

        r.app.screen.setDisplayable(true)
        r.app.screen.viewSize(cols: 100, rows: 30)
        await pass(r, 208)
        XCTAssertEqual(resizes(r).count, 1, "その大きさは1通だけ")
        XCTAssertEqual(resizes(r).last?["cols"]?.intValue, 100)
        XCTAssertEqual(resizes(r).last?["rows"]?.intValue, 30)
    }

    /// (中1) なぞりの途中で端末を作り直した（画面を開き直した）: 作り直した後は、前のなぞりを続けない（前の画面のマスへ、ホイールを送らない）。作り直す前は、なぞりが続いていた事も見る
    func testDragInProgressDoesNotContinueAfterReset() async throws {
        let (r, _) = try await scrollRig(keyboardShown: false)
        r.m.dragBegan()
        r.m.dragged(rows: 2, col: 2, row: 2)   // 3行未満。まだ送らず、送り先とマスを固める
        r.m.dragged(rows: 4, col: 2, row: 2)   // 続く（ここで送る）
        let beforeReset = inputs(r.link).count
        XCTAssertGreaterThan(beforeReset, 0, "作り直す前は、なぞりが送り先へ続いている")
        r.m.terminalReset()                    // 画面を開き直して、端末を作り直した
        r.m.dragged(rows: 6, col: 2, row: 2)
        XCTAssertEqual(inputs(r.link).count, beforeReset, "作り直した後は、前のなぞりを続けない（ホイールを送らない）")
    }

}
