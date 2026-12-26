import XCTest
import IkesuProtocol
import IkesuCore
import IkesuLink
@testable import IkesuFeatures

// MARK: 試験の材料（この4つの試験ファイルで共有する）

/// 登録 ID ごとに別の PC（room|bridge が違う）。同じ room|bridge は、同じ PC の登録し直しになる
@MainActor func machineOf(_ id: String) -> Machine {
    Machine(id: id, name: "PC \(id)", relay: "wss://relay.example", room: "room-\(id)", bridge: "bridge-\(id)", device: "dev", tag: "tag", permissions: [])
}

func jmsg(_ type: String, _ extra: [String: JSONValue] = [:]) -> JSONValue {
    var o = extra
    o["type"] = .string(type)
    return .object(o)
}

/// 他の Task に順を譲る（起きないことを見る時。待つ時間は決めない）
@MainActor func settle() async { for _ in 0..<200 { await Task.yield() } }

/// 条件が成り立つまで、他の Task に順を譲って待つ（上限は回数。成り立てば早く戻る）。成り立たなければ失敗
@MainActor func waitFor(_ cond: () -> Bool) async throws {
    for _ in 0..<200_000 {   // 状態が成り立てば、すぐ戻る。負荷が高い時の順番待ちの余裕
        if cond() { return }
        await Task.yield()
    }
    if !cond() { throw FakeFailure() }
}

/// 起動済みの AppModel（鍵あり・PC は無い）。鍵を作ってから start する
@MainActor func startedApp(key: Bool = true) -> (AppModel, World) {
    let w = World()
    let app = AppModel(w.deps())
    if key { try? w.key.reset() }
    w.key.signing.setOutcome(.signed(Data([1])))   // 空の署名は、接続が「使えない」と返す（CM の決まり）
    app.start()
    return (app, w)
}

/// PC を登録して接続を作らせ、握手まで進める。前面にいて鍵があれば、握手の後に認証が1回出る
@MainActor func addHandshaken(_ app: AppModel, _ w: World, _ m: Machine) async throws -> FakeLink {
    let before = w.links.made.count
    try app.addMachine(m)
    try await waitFor { w.links.made.count > before }
    let link = w.links.made[before]
    link.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
    try await waitFor { app.connections.sources[m.id]?.auth == .headingsOnly || app.connections.sources[m.id]?.auth == .awaitingOperateOK }
    return link
}

/// 握手の後、認証の operate が送られ、operate_ok で操作できる状態まで進める
@MainActor func addOperable(_ app: AppModel, _ w: World, _ m: Machine) async throws -> FakeLink {
    let link = try await addHandshaken(app, w, m)
    app.unlockTapped()   // 2台目以降は、握手だけでは認証が出ない（印が無い）ので、(a) で出す
    try await waitFor { link.sent.contains { $0["type"]?.stringValue == "operate" } }
    link.emit(.message(jmsg("operate_ok")))
    try await waitFor { app.connections.sources[m.id]?.auth == .operable }
    return link
}

final class AppModelTests: XCTestCase {
    // MARK: 一覧の書き換え（forget）

    @MainActor func testRemoveMachineOrder_saveThenSweepThenClose() async throws {
        let (app, w) = startedApp()
        let sweeper = FakeSweeper(); sweeper.rec = w.rec
        app.register(sweeper)
        _ = try await addHandshaken(app, w, machineOf("A"))
        w.rec.add("MARK")   // ここから先の記録だけを見る
        try app.removeMachine(id: "A")
        let log = w.rec.log
        let mark = log.firstIndex(of: "MARK")!
        let after = Array(log[(mark + 1)...])
        let save = after.firstIndex(of: "save")
        let sweep = after.firstIndex(of: "sweep:machine:A:machineRemoved")
        XCTAssertNotNil(save)
        XCTAssertNotNil(sweep)
        XCTAssertLessThan(save!, sweep!, "保存が片付けより先")
        XCTAssertEqual(after.filter { $0.hasPrefix("sweep:machine:A") }.count, 1, "片付けは1回だけ届く")
        XCTAssertTrue(app.machines.isEmpty)
    }

    @MainActor func testForgetSaveFailureChangesNothing() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        let before = app.connections.sources["A"]?.auth   // 握手の後は、自動の認証で待ち方が替わるので、前の値と比べる
        w.machines.setFails(save: true)
        XCTAssertThrowsError(try app.removeMachine(id: "A"))
        XCTAssertEqual(app.machines.map(\.id), ["A"])
        XCTAssertEqual(app.connections.sources["A"]?.auth, before, "接続は変えない")
    }

    @MainActor func testStartLoadFailureBannerNoConnect() throws {
        let w = World()
        let app = AppModel(w.deps())
        try? w.key.reset()
        w.machines.setFails(load: true)
        app.start()
        XCTAssertTrue(app.machines.isEmpty)
        XCTAssertEqual(app.ui.banner?.kind, .machineList)
        XCTAssertEqual(app.ui.banner?.text, "PC の一覧を読めませんでした。設定で、PC を登録し直してください。")
        XCTAssertEqual(w.links.made.count, 0)
    }

    @MainActor func testLoadRetriedOnForegroundThenConnects() async throws {
        let w = World()
        let app = AppModel(w.deps())
        try? w.key.reset()
        try w.machines.save([machineOf("A")])
        w.machines.setFails(load: true)
        app.start()
        XCTAssertTrue(app.machines.isEmpty)
        w.machines.setFails(load: false)
        await app.scenePhaseChanged(.inactive)
        await app.scenePhaseChanged(.active)   // コントロールセンターを閉じただけ
        XCTAssertTrue(app.machines.isEmpty, "裏へ回っていなければ、読み直さない")
        XCTAssertEqual(app.ui.banner?.kind, .machineList)
        XCTAssertEqual(w.links.made.count, 0)
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        XCTAssertEqual(app.machines.map(\.id), ["A"])
        XCTAssertNil(app.ui.banner)
        try await waitFor { w.links.made.count == 1 }
    }

    @MainActor func testAddWhileUnreadablePreservesFirst() throws {
        let w = World()
        let app = AppModel(w.deps())
        w.machines.setFails(load: true)
        app.start()
        try app.addMachine(machineOf("N"))
        XCTAssertEqual(w.machines.preserved, 1)
        XCTAssertEqual(w.machines.stored.map(\.id), ["N"])
        XCTAssertNil(app.ui.banner)
    }

    @MainActor func testPreserveFailureAddThrows() throws {
        let w = World()
        let app = AppModel(w.deps())
        w.machines.setFails(load: true, preserve: true)
        app.start()
        XCTAssertThrowsError(try app.addMachine(machineOf("N")))
        XCTAssertTrue(w.machines.stored.isEmpty)
    }

    // MARK: 選んでいる PC

    @MainActor func testSelectionObserverOnlyOnChange() throws {
        let (app, w) = startedApp()
        let sel = FakeSelection(); sel.rec = w.rec
        app.register(selection: sel)
        try app.addMachine(machineOf("A"))
        try app.addMachine(machineOf("B"))
        XCTAssertEqual(sel.seen, ["A"], "最初の PC だけ知らせる（同じ値では呼ばない）")
        app.selectMachine(id: "A")
        XCTAssertEqual(sel.seen, ["A"], "同じ PC では呼ばない")
        app.selectMachine(id: "B")
        XCTAssertEqual(sel.seen, ["A", "B"])
    }

    @MainActor func testSelectionObserverNilWhenLastRemoved() throws {
        let (app, _) = startedApp()
        let sel = FakeSelection()
        app.register(selection: sel)
        try app.addMachine(machineOf("A"))
        try app.removeMachine(id: "A")
        XCTAssertEqual(sel.seen.last, .some(nil))
    }

    // MARK: 一時の知らせ（3秒・1秒の窓・裏）

    @MainActor func testToast_threeSecondsThenNil() async throws {
        let (app, w) = startedApp()
        app.showToast("a")
        try await w.clock.untilWaiting(2)   // 1時間ごとの掃除の待ち + 知らせの待ち
        w.clock.advance(by: .milliseconds(1000) + .nanoseconds(1))
        try await w.clock.untilWaiting(2)
        w.clock.advance(by: .seconds(2) - .nanoseconds(2))   // 合計 3秒 - 1ns
        await settle()
        XCTAssertEqual(app.ui.toast, "a", "3秒の直前はまだ出ている")
        w.clock.advance(by: .nanoseconds(1))   // 合計 3秒
        try await waitFor { app.ui.toast == nil }
        XCTAssertNil(app.ui.toast, "3秒で消える")
    }

    @MainActor func testToast_secondWithinOneSecondJoins() async throws {
        let (app, w) = startedApp()
        app.showToast("a")
        try await w.clock.untilWaiting(2)
        w.clock.advance(by: .seconds(1))   // ちょうど1秒は「以内」
        app.showToast("b")
        XCTAssertEqual(app.ui.toast, "a\nb")
    }

    @MainActor func testToast_afterOneSecondReplaces() async throws {
        let (app, w) = startedApp()
        app.showToast("a")
        try await w.clock.untilWaiting(2)
        w.clock.advance(by: .milliseconds(1000) + .nanoseconds(1))   // ほかの Task を1つも走らせずに比べる（時計の Task の順に左右されない）
        app.showToast("b")
        XCTAssertEqual(app.ui.toast, "b")
    }

    @MainActor func testToast_sameLineNotAppendedAgainButRestartsThree() async throws {
        let (app, w) = startedApp()
        app.showToast("a")
        try await w.clock.untilWaiting(2)
        app.showToast("a")
        XCTAssertEqual(app.ui.toast, "a")
    }

    @MainActor func testToast_backgroundBufferedThenShownOnceOnForeground() async throws {
        let (app, _) = startedApp()
        await app.scenePhaseChanged(.background)
        app.showToast("x")
        app.showToast("y")
        app.showToast("x")
        XCTAssertNil(app.ui.toast)
        await app.scenePhaseChanged(.active)
        XCTAssertEqual(app.ui.toast, "x\ny", "前面へ戻った時に、同じ文は1つにまとめて出す")
    }

    // MARK: 帯

    @MainActor func testBanner_clearOnlyMatchingKindAndSource() {
        let (app, _) = startedApp()
        app.showBanner("t", source: "A", kind: .screenOpen)
        app.clearBanner(source: "B", kind: .screenOpen)
        XCTAssertNotNil(app.ui.banner, "別の PC の帯は消さない")
        app.clearBanner(source: "A", kind: .auth)
        XCTAssertNotNil(app.ui.banner, "種類が違えば消さない")
        app.clearBanner(source: "A", kind: .screenOpen)
        XCTAssertNil(app.ui.banner)
    }

    @MainActor func testBanner_dismiss() {
        let (app, _) = startedApp()
        app.showBanner("t", source: nil, kind: .key)
        app.dismissBanner()
        XCTAssertNil(app.ui.banner)
    }

    // MARK: 鍵の作り直し（E23）

    @MainActor func testRegenerateSuccessClearsKeyErrorAndBanner() {
        let (app, _) = startedApp()
        app.ui.keyError = "前の文"
        app.regenerateOperateKey()
        XCTAssertNil(app.ui.keyError)
        XCTAssertEqual(app.ui.banner?.text, "鍵を作り直しました。各 PC に登録し直してください")
        XCTAssertEqual(app.ui.banner?.kind, .key)
    }

    @MainActor func testRegenerateFailureKeyErrorTwoTexts() {
        let (app, w) = startedApp()
        w.key.setFailures(publicSPKI: nil, reset: .notEnrolled)
        app.regenerateOperateKey()
        XCTAssertEqual(app.ui.keyError, "設定アプリで Face ID / Touch ID を登録してください")
        w.key.setFailures(publicSPKI: nil, reset: .failed)
        app.regenerateOperateKey()
        XCTAssertEqual(app.ui.keyError, "鍵を作れませんでした。もう一度")
    }

    @MainActor func testRegenerateResetsAllPCsAndSuppressesAll() async throws {
        let (app, w) = startedApp()
        _ = try await addOperable(app, w, machineOf("A"))
        app.regenerateOperateKey()
        XCTAssertEqual(w.key.resets, 2, "起動時の作成 1 + 作り直し 1")
        XCTAssertEqual(app.connections.sources["A"]?.autoUnlockSuppressed, true)
        XCTAssertNotEqual(app.connections.sources["A"]?.auth, .operable, "鍵を変えた後は、操作できる接続が残らない")
    }

    // MARK: 設定・パネル・端末

    /// パネルを開いた (a) は、止めた署名が終わった後の握手済みの PC に、1回だけ認証を出す。同じ値では増えない
    @MainActor func testSetDecisionsShownTrueRaisesUserTappedOnce() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.pendingCount == 1 }
        w.key.signing.resolveNext(.cancelled)   // 最初の認証は取り消し。PC は見出しのまま残る
        try await waitFor { w.key.signing.pendingCount == 0 }
        await settle()   // 取り消しの結果が、認証の終わりの処理まで届くのを待つ
        let baseline = w.key.signing.calls
        app.setDecisionsShown(true)
        try await waitFor { w.key.signing.calls == baseline + 1 }
        app.setDecisionsShown(true)
        await settle()
        XCTAssertEqual(w.key.signing.calls, baseline + 1, "同じ値では増えない")
    }

    @MainActor func testOpenSettingsClosesPanelAtOnce() {
        let (app, _) = startedApp()
        app.setDecisionsShown(true)
        app.setMachineListShown(true)
        app.openSettings()
        XCTAssertFalse(app.ui.showDecisions)
        XCTAssertFalse(app.ui.showMachines)
        XCTAssertTrue(app.ui.showSettings)
    }

    @MainActor func testAttachTerminal_swapClosesOldScreenOpensNewOnce() {
        let (app, w) = startedApp()
        let t1 = FakeTerminal(w.rec)
        let t2 = FakeTerminal(w.rec)
        app.attachTerminal(t1)
        XCTAssertTrue(app.terminal === t1)
        app.attachTerminal(t2)
        XCTAssertNil(t1.onReply, "外した端末の閉包は nil に戻す")
        XCTAssertNil(t1.onSize)
        XCTAssertTrue(app.terminal === t2)
    }

    @MainActor func testAttachTerminal_sameOrNilIsNoop() {
        let (app, w) = startedApp()
        let t1 = FakeTerminal(w.rec)
        app.attachTerminal(t1)
        app.attachTerminal(t1)
        XCTAssertNotNil(t1.onReply, "同じ端末は配線を変えない")
        app.attachTerminal(nil)
        XCTAssertNil(app.terminal)
        XCTAssertNil(t1.onReply)
    }

    @MainActor func testE24_displayableFalseClearsDisplayable() {
        let (app, w) = startedApp()
        let t = FakeTerminal(w.rec)
        app.attachTerminal(t)
        t.onDisplayable?(false)
        XCTAssertFalse(app.screen.displayable)
        t.onDisplayable?(true)
        XCTAssertTrue(app.screen.displayable)
    }

    // MARK: 通しの流れ

    @MainActor func testNormalPath_authOperableOnce() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        XCTAssertEqual(link.sent.filter { $0["type"]?.stringValue == "operate" }.count, 1, "認証は1回だけ")
        XCTAssertEqual(w.key.signing.calls, 1)
    }

    @MainActor func testCover_initialTrueSceneAttachedHides() async throws {
        let (app, w) = startedApp()
        XCTAssertTrue(app.covered)
        app.sceneAttached(capture: .inactive)
        await app.scenePhaseChanged(.active)
        XCTAssertFalse(app.covered)
        XCTAssertFalse(w.cover.isShown)
    }

    @MainActor func testCover_unknownStaysCovered() async throws {
        let (app, w) = startedApp()
        app.sceneAttached(capture: .unknown)
        await app.scenePhaseChanged(.active)
        XCTAssertTrue(app.covered)
        XCTAssertTrue(w.cover.isShown)
    }

    /// 判断待ちの一覧（store）は、その PC を消すと、その PC の分が消える（forget の (5)）
    @MainActor func testForgetRemovesDecisionsOfThatPC() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        link.emit(.message(jmsg("snapshot", ["decisions": .array([.object(["id": .string("d1"), "title": .string("t"), "notify": .bool(true)])])])))
        try await waitFor { !app.store.items.isEmpty }
        try app.removeMachine(id: "A")
        XCTAssertTrue(app.store.items.isEmpty)
    }

    /// 裏へ回ると、PC 名の一覧は閉じる（③）
    @MainActor func testBackgroundClosesMachineList() async throws {
        let (app, _) = startedApp()
        app.setMachineListShown(true)
        await app.scenePhaseChanged(.background)
        XCTAssertFalse(app.ui.showMachines)
    }

    /// 同じ PC を登録し直すと、今見ている PC は新しい登録になる（古い登録の番号は使わない）
    @MainActor func testSameKeyReRegisterSelectsNewID() throws {
        let (app, _) = startedApp()
        try app.addMachine(Machine(id: "old", name: "PC", relay: "wss://relay.example", room: "r", bridge: "b", device: "d", tag: "t", permissions: []))
        XCTAssertEqual(app.screen.source, "old")
        try app.addMachine(Machine(id: "new", name: "PC", relay: "wss://relay.example", room: "r", bridge: "b", device: "d", tag: "t", permissions: []))
        XCTAssertEqual(app.machines.map(\.id), ["new"])
        XCTAssertEqual(app.screen.source, "new")
    }

    /// 判断待ちのパネルと詳細の知らせ先は、登録された物に届く（詳細を離れた知らせも）
    @MainActor func testRegisterObserversAndDetailLeft() {
        let (app, _) = startedApp()
        let decisions = FakeDecisionsObserver()
        let detail = FakeDetailObserver()
        app.register(decisions: decisions)
        app.register(detail: detail)
        app.setDecisionsShown(true)
        XCTAssertEqual(decisions.panel, [true])
        app.detailLeft(decisionId: "d1")
        XCTAssertEqual(detail.left, ["d1"])
    }

    /// 設定を閉じると、設定のシートが閉じる。重ね方の判定は、ui の値をそのまま使う
    @MainActor func testCloseSettingsAndOverlayHost() {
        let (app, _) = startedApp()
        app.openSettings()
        app.closeSettings()
        XCTAssertFalse(app.ui.showSettings)
        app.setPickerShown(true)
        XCTAssertEqual(app.overlayHost, OverlayHost.resolve(showSettings: false, pickerShown: true, showDecisions: false, compactWidth: false, screenSheet: false))
        app.setCommentFocused(true)
        XCTAssertTrue(app.ui.commentFocused)
    }

    /// 端末に付いた時の画面の知らせ（取り置いたファイルを手放す・返事が無い・保存を確かめられない）が、帯と知らせに届く
    @MainActor func testScreenHooksWiredToTerminalAndBanners() {
        let (app, w) = startedApp()
        let t = FakeTerminal(w.rec)
        app.attachTerminal(t)
        app.screen.onHeldFileDropped?()
        XCTAssertEqual(app.ui.banner?.kind, .fileSend)
        app.screen.onFilesUnconfirmed?()
        XCTAssertEqual(app.ui.toast, "ファイルを PC に保存できたか分かりません。PC で確かめてください")
        app.screen.onProgressTimedOut?()
        XCTAssertTrue(app.ui.toast?.contains("画面を開き直します") ?? false)
        app.screen.onScreenBytes?(Data([65]))
        XCTAssertTrue(w.rec.log.contains("feed"))
        app.screen.onReset?()
        XCTAssertTrue(w.rec.log.contains("reset"))
        t.onReply?(Data())
        t.onSize?(80, 24)
        t.onCellSize?(8, 16)
        t.onDisplayable?(true)
    }

    /// 一覧をまだ読めていない間に保存すると、読めた一覧に足して保存する
    @MainActor func testAddWhileUnreadableUsesLoadedList() throws {
        let w = World()
        let app = AppModel(w.deps())
        try w.machines.save([machineOf("X")])
        w.machines.setFails(load: true)
        app.start()
        w.machines.setFails(load: false)
        try app.addMachine(machineOf("N"))
        XCTAssertEqual(w.machines.stored.map(\.id), ["X", "N"])
    }

    /// 改行を含む文は、2回続けて来ても1つ（つないだ文字ではなく、行の配列で比べる）
    @MainActor func testToast_lineWithNewlineCountedAsOne() {
        let (app, _) = startedApp()
        app.showToast("x\ny")
        app.showToast("x\ny")
        XCTAssertEqual(app.ui.toast, "x\ny")
        app.showToast("z")
        XCTAssertEqual(app.ui.toast, "x\ny\nz")
    }

    /// 同じかどうかは行ごとに比べる。「x\ny」の中に「y」があっても、「y」は別の行として足す
    @MainActor func testToast_compareByLinesNotJoinedText() {
        let (app, _) = startedApp()
        app.showToast("x\ny")
        app.showToast("y")
        XCTAssertEqual(app.ui.toast, "x\ny\ny")
    }

    /// 並べる行は10件まで。超えたら古い文から落とす
    @MainActor func testToast_capsAtTenLinesDroppingOldest() {
        let (app, _) = startedApp()
        for i in 1...11 { app.showToast("\(i)") }
        XCTAssertEqual(app.ui.toast?.split(separator: "\n").map(String.init), (2...11).map(String.init))
    }

    /// 裏で覚える分も10件まで。前面へ戻ってまとめて出した後は、1秒以内に同じ文が来ても足さない
    @MainActor func testToast_pendingCapAndNoRepeatAfterJoin() async throws {
        let (app, _) = startedApp()
        await app.scenePhaseChanged(.background)
        for i in 1...11 { app.showToast("p\(i)") }
        await app.scenePhaseChanged(.active)
        XCTAssertEqual(app.ui.toast?.split(separator: "\n").map(String.init), (2...11).map { "p\($0)" })
        app.showToast("p11")
        XCTAssertEqual(app.ui.toast?.split(separator: "\n").count, 10, "同じ文は足さない")
    }

    /// 文は1件につき先頭 1,000 スカラーまで。ちょうど 1,000 は切らず、切った時だけ「…」
    @MainActor func testClip_exactAndOverAndRepeatedLongText() {
        let (app, _) = startedApp()
        let exact = String(repeating: "a", count: 1000)
        app.showBanner(exact, source: nil, kind: .other)
        XCTAssertEqual(app.ui.banner?.text, exact)
        app.showBanner(String(repeating: "a", count: 1001), source: nil, kind: .other)
        XCTAssertEqual(app.ui.banner?.text, String(repeating: "a", count: 1000) + "…")
        let long = String(repeating: "b", count: 1001)
        app.showToast(long)
        app.showToast(long)
        XCTAssertEqual(app.ui.toast, String(repeating: "b", count: 1000) + "…", "切った後の同じ文は、1つだけ")
    }

    /// 消えた登録の PC の帯は、種類によらず消す。ほかの PC・source が nil の帯は消さない。保存に失敗したら消さない
    @MainActor func testForgetClearsBannerOfRemovedPCOnly() throws {
        let (app, w) = startedApp()
        try app.addMachine(machineOf("A"))
        try app.addMachine(machineOf("B"))
        app.showBanner("PC に登録し直してください", source: "A", kind: .auth)
        try app.removeMachine(id: "A")
        XCTAssertNil(app.ui.banner, "消えた PC の帯は、種類によらず消す")

        app.showBanner("ほかの PC の帯", source: "B", kind: .other)
        w.machines.setFails(save: true)
        XCTAssertThrowsError(try app.removeMachine(id: "B"))
        XCTAssertEqual(app.ui.banner?.text, "ほかの PC の帯", "保存に失敗したら、帯は消さない")

        w.machines.setFails(save: false)
        app.showBanner("鍵の帯", source: nil, kind: .key)
        try app.addMachine(machineOf("C"))
        XCTAssertEqual(app.ui.banner?.text, "鍵の帯", "source が nil の帯は消さない")
    }

    /// 待ちの期限は、知らせを出した時に決まる。Task が走る前に時計を進めても、期限どおりに消える
    @MainActor func testToast_deadlineFixedBeforeTaskRuns() async throws {
        let (app, w) = startedApp()
        app.showToast("a")   // ここでは、まだ Task は走っていない（await しない）
        w.clock.advance(by: .seconds(3) - .nanoseconds(1))
        await settle()
        XCTAssertEqual(app.ui.toast, "a", "3秒の直前はまだ出ている")
        w.clock.advance(by: .nanoseconds(1))
        try await waitFor { app.ui.toast == nil }
        XCTAssertNil(app.ui.toast, "張った時から3秒で消える（Task の遅れを足さない）")
    }

    /// 3秒の待ちが明けた後、消す処理が走る前に次の知らせが出たら、前の時計はその知らせを消さない
    @MainActor func testToast_expiredTimerDoesNotEraseTheNextToast() async throws {
        let (app, w) = startedApp()
        app.showToast("a")
        try await w.clock.untilWaiting(2)
        w.clock.advance(by: .seconds(3))
        app.showToast("b")
        XCTAssertEqual(app.ui.toast, "b")
        await settle()
        XCTAssertEqual(app.ui.toast, "b", "前の時計が、後の知らせを消さない")
    }

    // MARK: 今見ている PC の選び直し

    /// 見ている PC を消したら、握手の済んだ PC を選ぶ。つなぎ中の PC は、一覧で先にあっても選ばない（電源の切れた PC で待たせない）
    @MainActor func testReselectPrefersHandshakenOverConnecting() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)   // 自動の認証を返さない（B は、握手が済んだだけのまま）
        try app.addMachine(machineOf("A"))   // 握手しない = つなぎ中のまま
        XCTAssertEqual(app.connections.sources["A"]?.auth, .connecting)
        _ = try await addHandshaken(app, w, machineOf("B"))
        XCTAssertEqual(app.connections.sources["B"]?.auth, .headingsOnly)
        try app.addMachine(machineOf("C"))
        app.selectMachine(id: "C")
        try app.removeMachine(id: "C")
        XCTAssertEqual(app.screen.source, "B")
    }

    /// 認証の返事を待っている PC も「つながっている」。操作できる PC があれば、そちらが先
    @MainActor func testReselectOrderAwaitingThenOperable() async throws {
        let (app, w) = startedApp()
        try app.addMachine(machineOf("A"))
        _ = try await addHandshaken(app, w, machineOf("B"))
        app.unlockTapped()
        try await waitFor { app.connections.sources["B"]?.auth == .awaitingOperateOK }
        try app.addMachine(machineOf("C"))
        app.selectMachine(id: "C")
        try app.removeMachine(id: "C")
        XCTAssertEqual(app.screen.source, "B", "認証の返事待ちも、握手は済んでいる")
        _ = try await addOperable(app, w, machineOf("D"))
        try app.removeMachine(id: "B")
        XCTAssertEqual(app.screen.source, "D", "操作できる PC が先")
        try app.removeMachine(id: "D")
        XCTAssertEqual(app.screen.source, "A", "どれも握手していなければ、一覧の最初")
    }
}

/// 判断待ちの知らせを記録する（試験用）
@MainActor final class FakeDecisionsObserver: DecisionsObserving {
    var panel: [Bool] = []
    var changes: [Bool] = []
    func decisionsOrAnswersChanged(answered: Bool) { changes.append(answered) }
    func panelShownChanged(_ shown: Bool) { panel.append(shown) }
}

/// 詳細を離れた知らせを記録する（試験用）
@MainActor final class FakeDetailObserver: DetailObserving {
    var left: [String] = []
    func detailLeft(decisionId: String) { left.append(decisionId) }
}
