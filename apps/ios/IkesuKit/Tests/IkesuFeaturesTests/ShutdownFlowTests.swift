import XCTest
import IkesuProtocol
import IkesuLink
@testable import IkesuFeatures

/// 裏へ回る（E22・③の手順）と、閉じる処理・前面・鍵の順。
/// 閉じる処理の中で止める時は、FakeLink.holdShutdown(true) で shutdown を返さずに止め、releaseShutdown で放す。
/// 期限は FakeBackground.expireNow で起こす。記録は w.rec（偽の境界が呼ばれた順）。
final class ShutdownFlowTests: XCTestCase {
    /// 片付けが呼ばれた時の、一覧と判断待ちの本文の状態を写す（本文が残っていないことを見る）
    @MainActor private final class BodyPeekSweeper: LockSweeping {
        weak var app: AppModel?
        let rec: Recorder
        private(set) var bodyVisibleAtCall: [Bool] = []
        init(rec: Recorder) { self.rec = rec }
        func sweep(_ scope: SweepScope) {
            // 判断待ちの本文が読めない（見出しだけ）か。読める物が1つでもあれば true
            let visible = app?.store.items.contains { !$0.headingOnly } ?? false
            bodyVisibleAtCall.append(visible)
            rec.add("sweep:\(FakeSweeper.name(of: scope))")
        }
    }

    /// 1台を操作できる状態にし、画面を1つ開く（閉じる時の終わりのメッセージが出るように）
    @MainActor private func operableWithScreen(_ app: AppModel, _ w: World, _ id: String) async throws -> FakeLink {
        let link = try await addOperable(app, w, machineOf(id))
        let t = FakeTerminal(w.rec)
        app.attachTerminal(t)
        t.onSize?(80, 24)
        try await waitFor { link.sent.contains { $0["type"]?.stringValue == "screen_open" } }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(1), "terminal_reply": .bool(false)])))
        try await waitFor { app.screen.screenId == 1 }
        return link
    }

    private func sentKinds(_ l: FakeLink) -> [String] { l.sent.map { $0["type"]?.stringValue ?? "?" } }

    // MARK: D1 E22 の順

    /// 覆い → 門を閉じる → 片付け（本文が無い）→ begin → shutdown → end。終わりのメッセージには画面の番号が入っている
    @MainActor func testD1_E22OrderCoverGateSweepBeginShutdownEnd() async throws {
        let (app, w) = startedApp()
        let peek = BodyPeekSweeper(rec: w.rec)
        peek.app = app
        app.register(peek)
        let a = try await operableWithScreen(app, w, "A")
        snapshotOne(a, "d1")
        try await waitFor { app.store.items.contains { $0.id == "A~d1" } }
        let closing = try XCTUnwrap(app.screen.closingMessage())
        XCTAssertEqual(closing.source, "A")
        XCTAssertEqual(closing.message["screen"], .int(1), "終わりのメッセージに画面の番号")
        XCTAssertEqual(closing.message["type"]?.stringValue, "screen_close")
        w.rec.add("MARK")
        await app.scenePhaseChanged(.background)
        let log = w.rec.log
        let after = Array(log[(try XCTUnwrap(log.lastIndex(of: "MARK")) + 1)...])
        XCTAssertEqual(after.filter { $0 == "cover.show" || $0 == "operable:false" || $0.hasPrefix("sweep:") || $0 == "begin" || $0 == "shutdown" || $0.hasPrefix("end:") },
                       ["cover.show", "operable:false", "sweep:all", "begin", "shutdown", "end:1"],
                       "覆い → 門 → 片付け → begin → shutdown → end")
        XCTAssertEqual(peek.bodyVisibleAtCall, [false], "片付けの時点で本文が無い")
        XCTAssertEqual(a.log.filter { $0.hasPrefix("shutdown:") }, ["shutdown:screen_close,operate_end"], "終わりのメッセージは screen_close → operate_end の順")
    }

    /// `.inactive` だけでは、何も送らず、何も片付けない
    @MainActor func testD1_inactiveSendsNothing() async throws {
        let (app, w) = startedApp()
        let a = try await operableWithScreen(app, w, "A")
        let before = sentKinds(a)
        w.rec.add("MARK")
        await app.scenePhaseChanged(.inactive)
        let log = w.rec.log
        let after = Array(log[(try XCTUnwrap(log.lastIndex(of: "MARK")) + 1)...])
        XCTAssertFalse(after.contains { $0.hasPrefix("sweep:") || $0 == "begin" || $0 == "shutdown" })
        XCTAssertEqual(sentKinds(a), before, "何も送らない")
    }

    /// 期限を先に呼ぶと、待たずに閉じる（閉じる処理を止めたまま、期限を起こすと、接続は閉じられる。放すと終わる）
    @MainActor func testD1_expirationClosesFrozenConnectionWithoutWaiting() async throws {
        let (app, w) = startedApp()
        let a = try await operableWithScreen(app, w, "A")
        a.holdShutdown(true)   // shutdown を返さない（期限が来るまで）
        let bg = Task { @MainActor in await app.scenePhaseChanged(.background) }
        try await waitFor { w.rec.log.contains("begin") }
        w.background.expireNow()   // 期限
        try await waitFor { a.log.contains("close") }
        XCTAssertTrue(a.log.contains("close"), "期限で、固めた接続を閉じる")
        a.releaseShutdown()
        await bg.value
        let log = w.rec.log
        XCTAssertLessThan(try XCTUnwrap(log.firstIndex(of: "close")), try XCTUnwrap(log.lastIndex(of: "end:1")))
    }

    // MARK: D2 閉じる処理と前面・裏・鍵の順

    /// (1) 裏 → 前面 → 裏（2回目）→ shutdown を返す: shutdown はちょうど1回、終わりのメッセージは1組、接続は作られない。前面に戻ると PC ごとに1つ
    @MainActor func testD2_1_secondBackgroundDuringClosingShutsDownOnce() async throws {
        let (app, w) = startedApp()
        let a = try await operableWithScreen(app, w, "A")
        a.holdShutdown(true)
        let first = Task { @MainActor in await app.scenePhaseChanged(.background) }
        try await waitFor { a.log.contains { $0.hasPrefix("shutdown") } }
        await app.scenePhaseChanged(.active)
        let second = Task { @MainActor in await app.scenePhaseChanged(.background) }
        await w.clock.settle()
        let linksWhileClosing = w.links.made.count
        a.releaseShutdown()
        await first.value
        await second.value
        XCTAssertEqual(a.log.filter { $0.hasPrefix("shutdown") }.count, 1, "shutdown はちょうど1回")
        XCTAssertEqual(a.log.filter { $0.hasPrefix("shutdown:") }, ["shutdown:screen_close,operate_end"], "終わりのメッセージは1組")
        XCTAssertEqual(w.links.made.count, linksWhileClosing, "閉じている間に、接続は作られない")
        await app.scenePhaseChanged(.active)
        XCTAssertEqual(w.links.made.count, linksWhileClosing + 1, "前面に戻ると PC ごとに1つ")
    }

    /// (2) 裏 → 前面 → 鍵の作り直しが失敗 → shutdown を返す: 接続は作られない。作り直しが成功すると PC ごとに1つ
    @MainActor func testD2_2_failedKeyRegenWhileClosingBlocksConnectUntilSuccess() async throws {
        let (app, w) = startedApp()
        _ = try await operableWithScreen(app, w, "A")
        let a = w.links.made[0]
        a.holdShutdown(true)
        let bg = Task { @MainActor in await app.scenePhaseChanged(.background) }
        try await waitFor { a.log.contains { $0.hasPrefix("shutdown") } }
        await app.scenePhaseChanged(.active)
        w.key.setFailures(publicSPKI: nil, reset: .failed)
        app.regenerateOperateKey()
        XCTAssertEqual(app.ui.keyError, "鍵を作れませんでした。もう一度")
        a.releaseShutdown()
        await bg.value
        await w.clock.settle()
        XCTAssertEqual(w.links.made.count, 1, "鍵の変更による禁止の間は、つながない")
        w.key.setFailures(publicSPKI: nil, reset: nil)
        app.regenerateOperateKey()
        XCTAssertEqual(w.links.made.count, 2, "作り直しが成功すると、PC ごとに1つ")
        XCTAssertNil(app.ui.keyError)
    }

    /// (3) 裏 → 前面 → 鍵の作り直しが成功（まだ閉じ終わっていない）→ shutdown を返す: 作り直しの時点では、固めた接続に close を足さず、つながない。返すと PC ごとに1つ
    @MainActor func testD2_3_successfulKeyRegenWhileClosingConnectsOnlyAfterShutdown() async throws {
        let (app, w) = startedApp()
        _ = try await operableWithScreen(app, w, "A")
        let a = w.links.made[0]
        a.holdShutdown(true)
        let bg = Task { @MainActor in await app.scenePhaseChanged(.background) }
        try await waitFor { a.log.contains { $0.hasPrefix("shutdown") } }
        await app.scenePhaseChanged(.active)
        app.regenerateOperateKey()
        XCTAssertFalse(a.log.contains("close"), "固めた接続には、作り直しで close を足さない")
        await w.clock.settle()
        XCTAssertEqual(w.links.made.count, 1, "閉じ終わるまではつながない")
        a.releaseShutdown()
        await bg.value
        await w.clock.settle()
        XCTAssertEqual(w.links.made.count, 2, "shutdown を返すと PC ごとに1つ")
    }

    // MARK: D3 裏と前面の順

    /// 閉じる処理の途中で .active → 新しい接続は作られない。shutdown を返すと、PC ごとに1つだけ作られ、その後で end（記録の順）
    @MainActor func testD3_activeDuringClosingCreatesNothingUntilShutdownReturns() async throws {
        let (app, w) = startedApp()
        _ = try await operableWithScreen(app, w, "A")
        let a = w.links.made[0]
        a.holdShutdown(true)
        w.rec.add("MARK")
        let bg = Task { @MainActor in await app.scenePhaseChanged(.background) }
        try await waitFor { a.log.contains { $0.hasPrefix("shutdown") } }
        await app.scenePhaseChanged(.active)
        await w.clock.settle()
        XCTAssertEqual(w.links.made.count, 1, "閉じている途中は、新しい接続を作らない")
        a.releaseShutdown()
        await bg.value
        let log = w.rec.log
        let after = Array(log[(try XCTUnwrap(log.lastIndex(of: "MARK")) + 1)...])
        XCTAssertEqual(w.links.made.count, 2, "PC ごとに1つ")
        XCTAssertLessThan(try XCTUnwrap(after.firstIndex(of: "makeLink:A")), try XCTUnwrap(after.firstIndex(of: "end:1")), "新しい接続の makeLink → end の順")
    }

    /// 裏にいる間の回線の知らせ（false → true）では、接続を作らない。前面へ戻ると1回
    @MainActor func testD3_pathChangesWhileBackgroundCreateNothing() async throws {
        let (app, w) = startedApp()
        _ = try await operableWithScreen(app, w, "A")
        await app.scenePhaseChanged(.background)
        let before = w.links.made.count
        w.path.emit(false)
        w.path.emit(true)
        await w.clock.settle()
        XCTAssertEqual(w.links.made.count, before, "裏にいる間は、回線が戻っても接続を作らない")
        await app.scenePhaseChanged(.active)
        XCTAssertEqual(w.links.made.count, before + 1, "前面へ戻ると1回")
    }

    /// 裏 → 前面 → 裏（1回目の shutdown を止めたまま）→ 1回目を返す: end は1回目の id で1回、2回目の id で1回。shutdown は1回のまま
    @MainActor func testD3_backgroundActiveBackgroundEndsEachIdOnce() async throws {
        let (app, w) = startedApp()
        let a = try await operableWithScreen(app, w, "A")
        a.holdShutdown(true)
        let first = Task { @MainActor in await app.scenePhaseChanged(.background) }
        try await waitFor { a.log.contains { $0.hasPrefix("shutdown") } }
        await app.scenePhaseChanged(.active)
        let second = Task { @MainActor in await app.scenePhaseChanged(.background) }
        await w.clock.settle()
        a.releaseShutdown()
        await first.value
        await second.value
        let ends = w.rec.log.filter { $0.hasPrefix("end:") }
        XCTAssertEqual(ends.filter { $0 == "end:1" }.count, 1, "1回目の id で1回")
        XCTAssertEqual(ends.filter { $0 == "end:2" }.count, 1, "2回目の id で1回")
        XCTAssertEqual(a.log.filter { $0.hasPrefix("shutdown") }.count, 1, "偽の接続の shutdown は1回のまま")
    }

    // MARK: D4 組み合わせの表の キ・ク・サ × 署名・接続・閉じる処理・回答の送信

    /// キ（裏へ回った）× 回答の送信: 送信待ちは「切れた・鍵がかかった」の行で残り、前面に戻って認証が通ると、同じ回答がちょうど1通送り直される
    @MainActor func testD4_backgroundKeepsAnswerThenResendsOnceAfterAuth() async throws {
        let (app, w) = startedApp()
        let a = try await operableWithScreen(app, w, "A")
        snapshotOne(a, "d1")
        try await waitFor { app.store.items.contains { $0.id == "A~d1" } }
        var d = Draft(); d.options = ["はい"]
        app.answers.setDraft(d, for: "A~d1")
        let item = try XCTUnwrap(app.store.items.first { $0.id == "A~d1" })
        XCTAssertNotNil(app.answers.submit(decision: item))
        XCTAssertEqual(sentKinds(a).filter { $0 == "answer" }.count, 1)
        await app.scenePhaseChanged(.background)
        XCTAssertEqual(app.answers.pendingCount, 1, "裏へ回っても、送信待ちは残る（再接続待ち）")
        await app.scenePhaseChanged(.active)
        try await waitFor { w.links.made.count == 2 }
        let a2 = w.links.made[1]
        a2.emit(.ready(handshakeHash: Data(repeating: 2, count: 64)))
        try await waitFor { sentKinds(a2).contains("operate") }
        a2.emit(.message(jmsg("operate_ok")))
        try await waitFor { sentKinds(a2).contains("answer") }
        await w.clock.settle()
        XCTAssertEqual(sentKinds(a2).filter { $0 == "answer" }.count, 1, "同じ回答がちょうど1通送り直される")
    }

    /// ク（鍵を作り直した）× 回答の送信: 送信待ちは残り（再接続待ち）、E12・登録し直し・取り消し・PC を消す、のどれでもなければ捨てない
    @MainActor func testD4_keyRegenKeepsAnswerAsReconnectWait() async throws {
        let (app, w) = startedApp()
        let a = try await operableWithScreen(app, w, "A")
        snapshotOne(a, "d1")
        try await waitFor { app.store.items.contains { $0.id == "A~d1" } }
        var d = Draft(); d.options = ["はい"]
        app.answers.setDraft(d, for: "A~d1")
        let item = try XCTUnwrap(app.store.items.first { $0.id == "A~d1" })
        XCTAssertNotNil(app.answers.submit(decision: item))
        app.regenerateOperateKey()
        XCTAssertEqual(app.answers.pendingCount, 1, "鍵の作り直しでは、送信待ちを捨てない")
        XCTAssertNil(app.answers.submittedDecision(for: "A~d1"), "送った時の中身は、鍵の片付けで残さない（待ちの回答は残す）")
    }

    /// キ（裏へ回った）× 接続: つなぎ中のものも閉じ、遅れて来た握手では何も起きない（認証を出さない・つながった扱いにしない）。前面へ戻ると、1回だけつなぐ
    @MainActor func testD4_backgroundClosesConnectingPCAndIgnoresLateHandshake() async throws {
        let (app, w) = startedApp()
        try app.addMachine(machineOf("A"))   // つなぎ中（握手は、まだ）
        try await waitFor { w.links.made.count == 1 }
        XCTAssertEqual(app.connections.sources["A"]?.auth, .connecting, "前提: つなぎ中")
        let old = w.links.made[0]
        await app.scenePhaseChanged(.background)
        XCTAssertEqual(old.log.filter { $0.hasPrefix("shutdown") || $0 == "close" }.count, 1, "つなぎ中の接続も、1回だけ閉じる: \(old.log)")
        old.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))   // 遅れて来た握手
        await w.clock.settle()
        XCTAssertEqual(app.connections.sources["A"]?.auth, .disconnected)
        XCTAssertEqual(w.links.made.count, 1, "裏にいる間は、つながない")
        await app.scenePhaseChanged(.active)
        old.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        await w.clock.settle()
        XCTAssertEqual(w.links.made.count, 2, "前面へ戻ると、1回だけつなぐ")
        XCTAssertEqual(app.connections.sources["A"]?.auth, .connecting, "古い接続の握手では、つながった扱いにしない")
        XCTAssertEqual(w.key.signing.calls, 0)
        XCTAssertEqual(old.sent.count, 0)
    }

    /// サ（前面へ戻った・回線が戻った）× 接続: つなぎ中のものは、二重に始めない
    @MainActor func testD4_foregroundReturnDoesNotDoubleConnectConnectingPC() async throws {
        let (app, w) = startedApp()
        try app.addMachine(machineOf("A"))   // つなぎ中（握手は、まだ）
        try await waitFor { w.links.made.count == 1 }
        await app.scenePhaseChanged(.inactive)
        await app.scenePhaseChanged(.active)   // 前面にいるままの .inactive → .active
        w.path.emit(false)
        w.path.emit(true)
        await w.clock.settle()
        XCTAssertEqual(w.links.made.count, 1, "つなぎ中のものは二重に始めない")
    }

    /// サ（前面へ戻った）× 署名: 署名を続ける（前面へ戻っても、止めている署名の印は立て直さない）。ここでは、署名の数が増えない
    @MainActor func testD4_foregroundReturnWhileSigningKeepsSignatureSingle() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.pendingCount == 1 }
        await app.scenePhaseChanged(.inactive)
        await app.scenePhaseChanged(.active)
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 1, "署名の最中は、前面へ戻っても、署名を重ねない")
        w.key.signing.resolveNext(.cancelled)
        await w.clock.settle()
    }

    // MARK: 覆いの文・出る・隠れる、回線、回答と前面（取り込み後の確認）

    /// 覆いの窓を、文ごとに記録する（FakeCover は文を残さないので、試験の側で持つ）
    @MainActor private final class TextCover: PrivacyCovering {
        private(set) var isShown = false
        private(set) var messages: [String?] = []
        func show(message: String?) { isShown = true; messages.append(message) }
        func hide() { isShown = false }
    }

    /// 覆いの窓だけを TextCover に替えたアプリ（ほかは World の偽物）
    @MainActor private func appWithTextCover() -> (AppModel, World, TextCover) {
        let w = World()
        let cover = TextCover()
        var d = w.deps()
        d.cover = cover
        let app = AppModel(d)
        app.start()
        return (app, w, cover)
    }

    /// 前面で、収録の状態が .active になった → 「画面の収録中は表示しません」（captureStateChanged の道）
    @MainActor func testA3_activeCaptureShowsRecordingTextWhenFront() async throws {
        let (app, _, cover) = appWithTextCover()
        await app.scenePhaseChanged(.active)
        app.captureStateChanged(.active)
        XCTAssertTrue(cover.isShown, "収録中は覆う")
        let last = try XCTUnwrap(cover.messages.last)
        XCTAssertEqual(last, "画面の収録中は表示しません")
    }

    /// 前面で、収録の状態がまだ分からない（.unknown）→ 「画面の状態を確かめています」
    @MainActor func testA3_unknownCaptureShowsCheckingTextWhenFront() async throws {
        let (app, _, cover) = appWithTextCover()
        await app.scenePhaseChanged(.active)
        XCTAssertTrue(cover.isShown, "分からない間は覆う")
        let last = try XCTUnwrap(cover.messages.last)
        XCTAssertEqual(last, "画面の状態を確かめています")
    }

    /// 前面でない（場面が .inactive）で収録の状態が .active → 覆いは出て、文は無い（文は前面の時だけ）
    @MainActor func testA3_inactiveSceneCoversWithoutTextEvenWhenCapturing() async throws {
        let (app, _, cover) = appWithTextCover()
        await app.scenePhaseChanged(.inactive)
        app.sceneAttached(capture: .active)
        XCTAssertTrue(cover.isShown)
        let last = try XCTUnwrap(cover.messages.last)
        XCTAssertNil(last, "前面でないので文は出さない")
    }

    /// 前面から外れる（.inactive）と覆いが出て、前面へ戻る（収録は .inactive）と隠れる。何度繰り返しても同じ
    @MainActor func testA4_inactiveCoversAndActiveHides() async throws {
        let (app, _, cover) = appWithTextCover()
        app.sceneAttached(capture: .inactive)
        XCTAssertTrue(cover.isShown, "前面か分からない間は覆う")
        await app.scenePhaseChanged(.active)
        XCTAssertFalse(cover.isShown, "前面で収録していなければ隠れる")
        await app.scenePhaseChanged(.inactive)
        XCTAssertTrue(cover.isShown, "前面から外れたら覆う")
        await app.scenePhaseChanged(.active)
        XCTAssertFalse(cover.isShown, "前面へ戻ると隠れる")
    }

    /// 回線の知らせが false → false: つながっていない PC があっても、つなぎ直さない。true になった時に、1回だけつなぐ
    @MainActor func testA6_pathFalseTwiceConnectsNothingThenTrueConnectsOnce() async throws {
        let (app, w) = startedApp()
        try app.addMachine(machineOf("A"))
        try await waitFor { w.links.made.count == 1 }
        w.links.made[0].finish(LinkClose(kind: .timeout))
        try await waitFor { app.connections.sources["A"]?.auth == .disconnected }
        await w.clock.settle()
        let before = w.links.made.count
        w.path.emit(false)
        w.path.emit(false)
        await w.clock.settle()
        XCTAssertEqual(w.links.made.count, before, "回線が戻っていないなら、つなぎ直さない")
        w.path.emit(true)
        try await waitFor { w.links.made.count == before + 1 }
        await w.clock.settle()
        XCTAssertEqual(w.links.made.count, before + 1, "戻った時に1回だけ")
    }

    /// サ（前面へ戻った・回線が戻った）× 回答の送信: 続ける。結果を待っている間に前面と回線が戻っても、回答は1通のまま、結果で終わる
    @MainActor func testD4_foregroundAndPathReturnKeepAnswerSendingOnce() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        snapshotOne(a, "d1")
        try await waitFor { app.store.items.contains { $0.id == "A~d1" } }
        var d = Draft(); d.options = ["はい"]
        app.answers.setDraft(d, for: "A~d1")
        let item = try XCTUnwrap(app.store.items.first { $0.id == "A~d1" })
        XCTAssertNotNil(app.answers.submit(decision: item))
        let links = w.links.made.count
        await app.scenePhaseChanged(.inactive)
        await app.scenePhaseChanged(.active)
        w.path.emit(false)
        w.path.emit(true)
        await w.clock.settle()
        XCTAssertEqual(w.links.made.count, links, "つながっている PC は、つなぎ直さない")
        XCTAssertEqual(sentKinds(a).filter { $0 == "answer" }.count, 1, "前面へ戻っても、回答は1通のまま")
        let seq = try XCTUnwrap(a.sent.first { $0["type"]?.stringValue == "answer" }?["sequence"]?.stringValue)
        a.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("answered")])))
        try await waitFor { app.answers.pendingCount == 0 }
        await w.clock.settle()
        XCTAssertEqual(sentKinds(a).filter { $0 == "answer" }.count, 1, "結果を受けても、送り直さない")
    }

    // MARK: 道具

    /// 判断待ちを1件、一覧に出す（snapshot を受けさせる）。id は、PC の中の id（source~ を付けない）
    @MainActor private func snapshotOne(_ link: FakeLink, _ remote: String) {
        link.emit(.message(jmsg("snapshot", ["decisions": .array([.object([
            "id": .string(remote), "title": .string("題 \(remote)"), "notify": .bool(true), "options": .array([.string("はい")]),
        ])])])))
    }
}
