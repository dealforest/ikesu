import XCTest
import IkesuProtocol
import IkesuLink
@testable import IkesuFeatures

/// 自動の認証（設計 7.6「自動の認証」）。
/// 署名の数は、w.key.signing.calls（偽の署名役）で見る。止めて見る時は setHold(true) と resolveNext で、返す結果を選ぶ。
/// 「起きない事」は、数を取る → 操作 → clock.settle() → 数を見る（起きない事を見る手順の ②③）。
final class UnlockFlowTests: XCTestCase {
    /// 偽の接続が送った種類を、送った順に
    private func sentKinds(_ l: FakeLink) -> [String] { l.sent.map { $0["type"]?.stringValue ?? "?" } }

    // MARK: U1 古い署名が、戻った後の認証を消さない

    /// 認証中に裏へ回り、戻り、握手する。止めておいた古い署名が返っても、新しい認証が1回出る（sign の合計2回）。
    /// 古い署名の結果は、3通り（成功・cancelled・keyInvalidated）。ConnectionManager は署名の番号が進んでいたら .invalidated を返すので、
    /// どの結果でも印は残り、regenerateOperateKey は呼ばれない（reset は 0 回）。
    /// 返すのは、古い接続と新しい接続へ送った種類
    @MainActor private func staleSignatureRun(_ outcome: FakeSigner.Outcome, file: StaticString = #filePath, line: UInt = #line) async throws -> (old: [String], new: [String]) {
        let (app, w) = startedApp()
        let resets0 = w.key.resets   // startedApp が鍵を作った分（作り直しではない）
        w.key.signing.setHold(true)
        let a1 = try await addHandshaken(app, w, machineOf("A"))   // 1回目の署名を止めたまま待たせる
        try await waitFor { w.key.signing.pendingCount == 1 }
        XCTAssertEqual(w.key.signing.calls, 1, file: file, line: line)

        await app.scenePhaseChanged(.background)   // 裏へ回る（古い署名は、まだ返っていない）
        await app.scenePhaseChanged(.active)       // (b): 裏から戻った
        try await waitFor { w.links.made.count == 2 }   // A の作り直し（2本目）
        let a2 = w.links.made[1]
        a2.emit(.ready(handshakeHash: Data(repeating: 2, count: 64)))   // (c): 見ている PC の握手
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 1, "古い署名が返るまでは、新しい認証を始めない", file: file, line: line)

        w.key.signing.resolveNext(outcome)   // 止めておいた古い署名が返る
        await w.clock.settle()
        try await waitFor { w.key.signing.calls == 2 }
        XCTAssertEqual(w.key.signing.calls, 2, "印が残っていて、新しい認証が1回出る", file: file, line: line)
        XCTAssertEqual(w.key.resets - resets0, 0, "古い署名の結果で、鍵を作り直さない", file: file, line: line)
        XCTAssertEqual(app.connections.sources["A"]?.autoUnlockSuppressed, false, "止めた印は変わらない", file: file, line: line)
        // 新しい署名の分だけ、operate が出る（古い署名の分は、古い接続へも新しい接続へも出ない）
        XCTAssertEqual(sentKinds(a2).filter { $0 == "operate" }.count, 0, "新しい署名は、まだ返っていない", file: file, line: line)
        w.key.signing.setHold(false)
        w.key.signing.resolveNext(.signed(Data([9])))
        await w.clock.settle()
        try await waitFor { sentKinds(a2).contains("operate") }
        return (sentKinds(a1), sentKinds(a2))
    }

    @MainActor func testU1_staleSignatureSuccessKeepsMarkAndSignsOnce() async throws {
        let sent = try await staleSignatureRun(.signed(Data([1])))
        XCTAssertFalse(sent.old.contains("operate"), "古い署名の分は、古い接続へも出ない")
        XCTAssertEqual(sent.new.filter { $0 == "operate" }.count, 1, "operate は新しい分だけ1回")
    }

    @MainActor func testU1_staleSignatureCancelledKeepsMarkAndSignsOnce() async throws {
        let sent = try await staleSignatureRun(.cancelled)
        XCTAssertFalse(sent.old.contains("operate"), "古い署名の分は、古い接続へも出ない")
        XCTAssertEqual(sent.new.filter { $0 == "operate" }.count, 1, "operate は新しい分だけ1回")
    }

    @MainActor func testU1_staleSignatureKeyInvalidatedKeepsMarkNoReset() async throws {
        let sent = try await staleSignatureRun(.keyInvalidated)
        XCTAssertFalse(sent.old.contains("operate"), "古い署名の分は、古い接続へも出ない")
        XCTAssertEqual(sent.new.filter { $0 == "operate" }.count, 1, "operate は新しい分だけ1回")
    }

    // MARK: U2 正常系（鍵も PC も無い所から、書いてある順に全部）

    @MainActor func testU2_normalPathInOrder() async throws {
        let w = World()
        let app = AppModel(w.deps())
        w.key.signing.setOutcome(.signed(Data([1])))
        app.start()
        XCTAssertEqual(w.key.signing.calls, 0, "鍵も PC も無い起動では署名しない")
        XCTAssertFalse(w.key.exists)
        _ = try w.key.publicSPKI()   // 設計 7.4: 鍵を作る（exists が true になる）
        XCTAssertTrue(w.key.exists)
        let a = try await addHandshaken(app, w, machineOf("A"))   // 登録（今見ている PC になり、接続が1つ作られる）・握手（E1）
        XCTAssertEqual(app.screen.source, "A")
        XCTAssertEqual(w.links.made.count, 1)
        try await waitFor { w.key.signing.calls == 1 }   // (c) で、自動の認証が1回出る
        try await waitFor { sentKinds(a).contains("operate") }   // 署名が返り、operate（E4）
        XCTAssertEqual(sentKinds(a), ["operate"], "握手の後で、送ったのは operate だけ")
        a.emit(.message(jmsg("operate_ok")))   // E5: 門が開く
        try await waitFor { app.connections.sources["A"]?.auth == .operable }
        // 画面を開く（偽の端末の大きさ → screen_open が1つ）
        let t = FakeTerminal(w.rec)
        app.attachTerminal(t)
        t.onSize?(80, 24)
        try await waitFor { sentKinds(a).contains("screen_open") }
        XCTAssertEqual(sentKinds(a).filter { $0 == "screen_open" }.count, 1, "screen_open は1つ")
        a.emit(.message(jmsg("screen_opened", ["screen": .int(1), "terminal_reply": .bool(false)])))   // E17
        a.emit(.message(jmsg("screen_data", ["screen": .int(1), "data": .string("aGVsbG8=")])))
        try await waitFor { w.rec.log.contains("feed") }
        XCTAssertEqual(w.rec.log.filter { $0 == "feed" }.count, 1, "screen_data は端末の feed に1回")
        XCTAssertEqual(app.screen.screenId, 1)
        XCTAssertEqual(w.key.signing.calls, 1, "正常系の途中で、余分な認証を足さない")
    }

    // MARK: U3 PC はあるのに鍵だけが無い起動

    @MainActor func testU3_machineWithoutKeyNoSignUntilKeyExistsThenStillNone() async throws {
        let w = World()
        try w.machines.save([machineOf("A")])
        let app = AppModel(w.deps())
        app.start()   // 鍵が無い（exists false）
        try await waitFor { w.links.made.count == 1 }
        let a = w.links.made[0]
        a.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 0, "鍵が無い間は、握手が済んでも署名しない")
        _ = try w.key.publicSPKI()   // 鍵を作る
        let b = try await addHandshaken(app, w, machineOf("B"))   // A を見たまま、B を足して握手
        _ = b
        await w.clock.settle()
        XCTAssertEqual(app.screen.source, "A", "A を見たまま")
        XCTAssertEqual(w.key.signing.calls, 0, "(b) の印を下ろし忘れると、ここで B の認証が出る")
    }

    // MARK: U4 鍵と PC が既にある起動

    @MainActor func testU4_keyAndMachineAtStartAuthOnce() async throws {
        let w = World()
        try? w.key.reset()
        w.key.signing.setOutcome(.signed(Data([1])))
        try w.machines.save([machineOf("A")])
        let app = AppModel(w.deps())
        app.start()
        try await waitFor { w.links.made.count == 1 }
        let a = w.links.made[0]
        a.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))   // (b) と (c) が重なる
        try await waitFor { w.key.signing.calls == 1 }
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 1, "(b) と (c) が重なっても1回")
    }

    // MARK: U5 認証中に立った印

    /// A を見ていて、B の握手が先に終わる → (b) で B の認証 → 認証中に A の握手（(c)）→ cancelled → sign は増えない（1回）。その後 unlockTapped() で1回。
    @MainActor func testU5_markRaisedWhileSigningIsNotSignedAgainAfterCancel() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        try app.addMachine(machineOf("A"))   // A を見ている
        try await waitFor { w.links.made.count == 1 }
        let b = try await addHandshaken(app, w, machineOf("B"))   // B の握手が先に終わる → (b) の認証が出る
        _ = b
        try await waitFor { w.key.signing.pendingCount == 1 }
        XCTAssertEqual(w.key.signing.calls, 1)
        let a = w.links.made[0]
        a.emit(.ready(handshakeHash: Data(repeating: 3, count: 64)))   // 認証中に A の握手（(c)）
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        w.key.signing.resolveNext(.cancelled)
        await w.clock.settle()
        try await waitFor { w.key.signing.pendingCount == 0 }
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 1, "cancelled の後に、同じ印で sign を重ねない（合計1回）")
        app.unlockTapped()   // 利用者が押した (a)
        try await waitFor { w.key.signing.calls == 2 }
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 2, "unlockTapped() で1回")
    }

    // MARK: U6 やめたら、認証中に立った印も下ろす

    @MainActor func testU6_cancelDropsMarkRaisedWhileSigning() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        try app.addMachine(machineOf("A"))
        try await waitFor { w.links.made.count == 1 }
        _ = try await addHandshaken(app, w, machineOf("B"))
        try await waitFor { w.key.signing.pendingCount == 1 }
        let a = w.links.made[0]
        a.emit(.ready(handshakeHash: Data(repeating: 3, count: 64)))   // 認証中に立つ (c)
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        w.key.signing.resolveNext(.cancelled)   // unlockTapped() は呼ばない
        await w.clock.settle()
        try await waitFor { w.key.signing.pendingCount == 0 }
        // B が切れて、回線を戻してつなぎ直し、握手する
        let bLink = w.links.made[1]
        bLink.finish(LinkClose(kind: .timeout))
        try await waitFor { app.connections.sources["B"]?.auth == .disconnected }
        w.path.emit(false)
        w.path.emit(true)
        try await waitFor { w.links.made.count == 3 }
        w.links.made[2].emit(.ready(handshakeHash: Data(repeating: 4, count: 64)))
        try await waitFor { app.connections.sources["B"]?.auth == .headingsOnly }
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 1, "やめた後に立った印は、残らない（合計1回）")
    }

    // MARK: U7 (a) は、相手が無ければ何もしない

    @MainActor func testU7_userTappedWithoutTargetsStaysQuietAndLeavesNoMark() async throws {
        let (app, w) = startedApp()
        app.setDecisionsShown(true)   // 鍵のかかった接続が無い（(a) は、印を残さずに戻る）
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 0)
        // 後で握手しても、(a) の印は残っていないので、止めた PC 以外でも 0 回
        try app.addMachine(machineOf("A"))
        app.connections.suppressAutoUnlock(source: "A")
        try await waitFor { w.links.made.count == 1 }
        w.links.made[0].emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 0, "相手が無い時の (a) は印を残さない（後の握手でも 0回）")
    }

    // MARK: U8 (c) は、止めている PC では立てない

    @MainActor func testU8_suppressedViewedPCDoesNotRaiseMark() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        try app.addMachine(machineOf("A"))   // A を見ている
        app.connections.suppressAutoUnlock(source: "A")   // A は止めている
        try await waitFor { w.links.made.count == 1 }
        _ = try await addHandshaken(app, w, machineOf("B"))   // 止めていない B の握手が先に終わる → (b)
        try await waitFor { w.key.signing.pendingCount == 1 }
        w.key.signing.resolveNext(.cancelled)
        await w.clock.settle()
        try await waitFor { w.key.signing.pendingCount == 0 }
        await w.clock.settle()
        let before = w.key.signing.calls
        XCTAssertEqual(before, 1)
        w.links.made[0].emit(.ready(handshakeHash: Data(repeating: 5, count: 64)))   // 止めている A の握手
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, before, "止めている A では (c) を立てない（この時点で止めていない B は headingsOnly のまま残っている）")
        XCTAssertEqual(app.connections.sources["B"]?.auth, .headingsOnly)
    }

    // MARK: U9 裏へ回ったら、印を全部下ろす

    @MainActor func testU9_backgroundDropsEveryMarkEvenWhileSigning() async throws {
        let (app, w) = startedApp()
        // A を見ている。署名は即座に返り、A は操作待ち
        let a = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.calls == 1 }
        // A は operate rejected（E12）で止まる（止めている）
        a.emit(.message(jmsg("error", ["message": .string("operate rejected")])))
        try await waitFor { app.connections.sources["A"]?.autoUnlockSuppressed == true }
        // B を足して見る（B の握手では、認証は出ない）
        _ = try await addHandshaken(app, w, machineOf("B"))
        app.selectMachine(id: "B")
        XCTAssertEqual(app.screen.source, "B")
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 1)
        // B の認証中（偽の署名を止める）に (a) を押す → 印が立つ
        w.key.signing.setHold(true)
        app.unlockTapped()
        try await waitFor { w.key.signing.pendingCount == 1 }
        XCTAssertEqual(w.key.signing.calls, 2)
        // 裏へ回って、戻る。接続は作り直される（A・B の順に2本）
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        try await waitFor { w.links.made.count == 4 }
        let a2 = w.links.made[2]
        a2.emit(.ready(handshakeHash: Data(repeating: 6, count: 64)))   // A だけ握手が終わる（止めている）
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        // 止めておいた古い署名が返る（無効になった扱い。確かめ直しは走るが、(a) の印は残っていない）
        w.key.signing.resolveNext(.signed(Data([7])))
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 2, "(a) は裏で下りたので、止めている A にも出ない")
        XCTAssertEqual(app.connections.sources["A"]?.auth, .headingsOnly)
    }

    // MARK: U10 使われなかった (c) は残さない

    @MainActor func testU10_unusedViewedMarkIsNotKept() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        try app.addMachine(machineOf("A"))   // A を見ている
        try await waitFor { w.links.made.count == 1 }
        _ = try await addHandshaken(app, w, machineOf("B"))   // B の握手が先に終わる → (b)
        try await waitFor { w.key.signing.pendingCount == 1 }
        let a = w.links.made[0]
        a.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))   // A の握手（(c) が立つ）
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        a.finish(LinkClose(kind: .timeout))   // A が切れる
        try await waitFor { app.connections.sources["A"]?.auth == .disconnected }
        w.key.signing.resolveNext(.signed(Data([1])))   // B だけ操作できる
        await w.clock.settle()
        try await waitFor { app.connections.sources["B"]?.auth == .awaitingOperateOK }
        _ = try await addHandshaken(app, w, machineOf("C"))   // C の握手が終わる
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 1, "使われなかった (c) は残らず、sign は1回のまま")
    }

    // MARK: U11 自動の認証の全部の例

    @MainActor func testU11_backgroundThenActiveSignsOnceEachWay() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.calls == 1 }
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        try await waitFor { w.links.made.count == 2 }
        w.links.made[1].emit(.ready(handshakeHash: Data(repeating: 2, count: 64)))
        try await waitFor { w.key.signing.calls == 2 }
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 2, "裏から戻ると、接続と認証が1回ずつ")
    }

    @MainActor func testU11_inactiveActiveAfterCancelDoesNotSign() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.pendingCount == 1 }
        w.key.signing.resolveNext(.cancelled)
        await w.clock.settle()
        try await waitFor { w.key.signing.pendingCount == 0 }
        await w.clock.settle()
        let before = w.key.signing.calls
        let links = w.links.made.count
        for _ in 0..<3 {
            await app.scenePhaseChanged(.inactive)
            await app.scenePhaseChanged(.active)
        }
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, before, "やめた後の .inactive → .active を3回くり返しても、sign は呼ばれない")
        XCTAssertEqual(w.links.made.count, links, "前面にいる間の .inactive → .active では、接続を作らない")
    }

    @MainActor func testU11_otherPCHandshakeAfterCancelDoesNotSign() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.pendingCount == 1 }
        w.key.signing.resolveNext(.cancelled)
        await w.clock.settle()
        try await waitFor { w.key.signing.pendingCount == 0 }
        await w.clock.settle()
        _ = try await addHandshaken(app, w, machineOf("B"))   // 別の PC（B）の握手
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 1, "やめた後に別の PC の握手が終わっても、呼ばれない")
        app.unlockTapped()   // 利用者が押せば、1回出る
        try await waitFor { w.key.signing.calls == 2 }
        XCTAssertEqual(w.key.signing.calls, 2)
    }

    @MainActor func testU11_viewedPCReconnectAfterCancelSignsOnce() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        let a = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.pendingCount == 1 }
        w.key.signing.resolveNext(.cancelled)
        await w.clock.settle()
        try await waitFor { w.key.signing.pendingCount == 0 }
        w.key.signing.setHold(false)
        _ = a
        a.finish(LinkClose(kind: .timeout))   // 見ている PC（A）が切れる
        try await waitFor { app.connections.sources["A"]?.auth == .disconnected }
        w.path.emit(false)
        w.path.emit(true)   // つなぎ直す
        try await waitFor { w.links.made.count == 2 }
        w.links.made[1].emit(.ready(handshakeHash: Data(repeating: 9, count: 64)))
        try await waitFor { w.key.signing.calls == 2 }
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 2, "やめた後に、見ている PC がつなぎ直すと1回だけ自動で出る")
    }

    @MainActor func testU11_backgroundActiveAgainSignsOnceMore() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.calls == 1 }
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        try await waitFor { w.links.made.count == 2 }
        w.links.made[1].emit(.ready(handshakeHash: Data(repeating: 2, count: 64)))
        try await waitFor { w.key.signing.calls == 2 }
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        try await waitFor { w.links.made.count == 3 }
        w.links.made[2].emit(.ready(handshakeHash: Data(repeating: 3, count: 64)))
        try await waitFor { w.key.signing.calls == 3 }
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 3, "裏へ回って戻るたびに、また1回出る")
    }

    @MainActor func testU11_onChangeTrueThreeTimesNoConnect() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        let before = w.links.made.count
        w.path.emit(true)
        w.path.emit(true)
        w.path.emit(true)
        await w.clock.settle()
        XCTAssertEqual(w.links.made.count, before, "回線が true のままの知らせは、何もしない（最初の知らせも数えない）")
    }

    // MARK: U12 setDecisionsShown(true) で1回

    @MainActor func testU12_setDecisionsShownTrueRaisesOnceEvenWhenSuppressed() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        let a = try await addHandshaken(app, w, machineOf("A"))   // 見ている PC の握手で、(c)・(b) の認証が1回出る
        try await waitFor { w.key.signing.pendingCount == 1 }
        w.key.signing.resolveNext(.cancelled)
        await w.clock.settle()
        try await waitFor { w.key.signing.pendingCount == 0 }
        app.connections.suppressAutoUnlock(source: "A")   // 止めている PC だけになる
        _ = a
        let before = w.key.signing.calls
        app.setDecisionsShown(true)   // 止めている PC だけでも、パネルを開けば出る
        try await waitFor { w.key.signing.calls == before + 1 }
        XCTAssertEqual(w.key.signing.calls, before + 1)
        w.key.signing.setHold(true)
        // 同じ値・false・setTerminalVisible では増えない（最中のまま）
    }

    @MainActor func testU12_sameValueFalseAndTerminalVisibleDoNotRaise() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.pendingCount == 1 }
        w.key.signing.resolveNext(.cancelled)
        await w.clock.settle()
        try await waitFor { w.key.signing.pendingCount == 0 }
        app.connections.suppressAutoUnlock(source: "A")
        app.setDecisionsShown(true)
        try await waitFor { w.key.signing.pendingCount == 1 }
        w.key.signing.resolveNext(.cancelled)
        await w.clock.settle()
        try await waitFor { w.key.signing.pendingCount == 0 }
        await w.clock.settle()
        let before = w.key.signing.calls
        app.setDecisionsShown(true)   // 同じ値
        await w.clock.settle()
        app.setDecisionsShown(false)
        await w.clock.settle()
        app.setTerminalVisible(true)
        await w.clock.settle()
        app.setTerminalVisible(false)
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, before, "同じ値・false・setTerminalVisible では増えない")
    }

    @MainActor func testU12_noTargetsZeroCalls() async throws {
        let (app, w) = startedApp()
        app.setDecisionsShown(true)
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 0, "相手が無ければ 0回")
    }

    // MARK: U13 署名が使えない・鍵が無効

    @MainActor func testU13_unavailableSignatureShowsTextAndNoReset() async throws {
        let (app, w) = startedApp()
        let resets0 = w.key.resets
        let text = "この端末では、顔・指紋で開けませんでした"
        w.key.signing.setOutcome(.unavailable(text))
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { app.ui.banner != nil }
        await w.clock.settle()
        XCTAssertEqual(app.ui.banner?.text, text, "帯の文")
        XCTAssertEqual(app.ui.banner?.kind, .auth)
        XCTAssertNil(app.ui.banner?.source)
        XCTAssertEqual(w.key.resets - resets0, 0, "使えない時は、鍵を作り直さない")
        XCTAssertEqual(w.key.signing.calls, 1)
    }

    @MainActor func testU13_invalidKeyClosesConnectionsBeforeReset() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)   // 署名を止めてから握手する（すぐ返すと、握手を見る前に作り直しまで進む）
        let resets0 = w.key.resets
        w.rec.add("MARK")   // ここから先の記録だけを見る（起動の時の reset を除く）
        let a = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.pendingCount == 1 }
        w.key.signing.resolveNext(.keyInvalidated)
        try await waitFor { w.key.resets == resets0 + 1 }
        let log = w.rec.log
        let mark = try XCTUnwrap(log.lastIndex(of: "MARK"))
        let after = Array(log[(mark + 1)...])
        let close = try XCTUnwrap(after.firstIndex(of: "close"))
        let reset = try XCTUnwrap(after.firstIndex(of: "key.reset"))
        XCTAssertLessThan(close, reset, "接続を閉じた後に reset")
        XCTAssertEqual(app.ui.banner?.text, "鍵を作り直しました。各 PC に登録し直してください")
        XCTAssertEqual(app.ui.banner?.kind, .key)
        XCTAssertNil(app.ui.keyError)
        _ = a
    }

    @MainActor func testU13_invalidKeyResetFailsShowsKeyError() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        w.key.setFailures(publicSPKI: nil, reset: .failed)
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.pendingCount == 1 }
        w.key.signing.resolveNext(.keyInvalidated)
        try await waitFor { app.ui.keyError != nil }
        XCTAssertEqual(app.ui.keyError, "鍵を作れませんでした。もう一度")
    }

    @MainActor func testU13_invalidKeyResetNotEnrolledShowsEnrollText() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        w.key.setFailures(publicSPKI: nil, reset: .notEnrolled)
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.pendingCount == 1 }
        w.key.signing.resolveNext(.keyInvalidated)
        try await waitFor { app.ui.keyError != nil }
        XCTAssertEqual(app.ui.keyError, "設定アプリで Face ID / Touch ID を登録してください")
    }

    // MARK: U14 署名を待つ間の裏・前後

    /// 署名を待っている間に裏へ回ると、署名が返っても operate が出ない
    @MainActor func testU14_backgroundWhileSigningNoOperateAfterSignatureReturns() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        let a = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.pendingCount == 1 }
        await app.scenePhaseChanged(.background)
        w.key.signing.resolveNext(.signed(Data([1])))
        await w.clock.settle()
        XCTAssertFalse(sentKinds(a).contains("operate"), "署名が返っても、operate は出ない")
    }

    /// 前後: 署名を待つ間に鍵を作り直す → 署名が返っても operate が出ない
    @MainActor func testU14_regenerateWhileSigningNoOperate() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        let a = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.pendingCount == 1 }
        app.regenerateOperateKey()
        w.key.signing.resolveNext(.signed(Data([1])))
        await w.clock.settle()
        XCTAssertFalse(sentKinds(a).contains("operate"), "作り直しの後に返った署名では、operate を出さない")
    }

    /// 前後: operate を送った後・operate_ok の前に鍵を作り直す → 後から届いた古い接続の operate_ok で操作できない
    @MainActor func testU14_regenerateAfterOperateSentOldOperateOKIgnored() async throws {
        let (app, w) = startedApp()   // 署名は即座に返る（operate が送られる）
        let a = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { sentKinds(a).contains("operate") }
        XCTAssertEqual(app.connections.sources["A"]?.auth, .awaitingOperateOK)
        app.regenerateOperateKey()
        a.emit(.message(jmsg("operate_ok")))   // 古い接続からの operate_ok
        await w.clock.settle()
        XCTAssertNotEqual(app.connections.sources["A"]?.auth, .operable, "古い接続の operate_ok で操作できる状態にならない")
    }

    // MARK: 裏で印を下ろす・認証が使えない・裏から戻った時の (b)

    /// 指定の PC へ最後に作った接続（makeLink の記録の順と、作った順は同じ）
    @MainActor private func lastLink(_ w: World, _ id: String) throws -> FakeLink {
        let names = w.rec.log.filter { $0.hasPrefix("makeLink:") }
        let i = try XCTUnwrap(names.lastIndex(of: "makeLink:\(id)"))
        return w.links.made[i]
    }

    /// 利用者が押した (a) の印は、裏へ回ると下りる。止めている B の認証は、古い署名が返った後も出ない（dropMarks・閉じる処理の印）
    @MainActor func testA1_backgroundDropsUserTappedMarkSoOldSignatureDoesNotSignSuppressedPC() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        _ = try await addHandshaken(app, w, machineOf("A"))   // A を見ている。握手で (c) の認証が出て、止めたまま
        try await waitFor { w.key.signing.pendingCount == 1 }
        try app.addMachine(machineOf("B"))
        try await waitFor { w.links.made.count == 2 }
        app.connections.suppressAutoUnlock(source: "B")   // B は止める
        let b1 = w.links.made[1]
        b1.emit(.ready(handshakeHash: Data(repeating: 4, count: 64)))
        try await waitFor { app.connections.sources["B"]?.auth == .headingsOnly }
        app.unlockTapped()   // (a): 止めた B も対象にする（A の署名の最中なので、まだ出ない）
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 1)
        await app.scenePhaseChanged(.background)   // 裏へ回る: (a) の印は下りる
        await app.scenePhaseChanged(.active)       // (b) だけが立つ
        try await waitFor { w.links.made.count == 4 }   // A と B の作り直し
        app.connections.suppressAutoUnlock(source: "B")   // つなぎ直した B も止めたまま
        let b2 = try lastLink(w, "B")
        b2.emit(.ready(handshakeHash: Data(repeating: 5, count: 64)))
        try await waitFor { app.connections.sources["B"]?.auth == .headingsOnly }
        w.key.signing.resolveNext(.signed(Data([9])))   // 古い署名が返る
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 1, "(a) の印は裏で下りたので、止めた B の認証は出ない")
        XCTAssertEqual(sentKinds(b2).filter { $0 == "operate" }.count, 0, "止めた B へ operate は出ない")
    }

    /// 認証の最中に (c) の印が立ち、署名の結果が「使えない」だった時は、印を下ろす。同じ印で、もう1回出ない（U5 と同じ並び）
    @MainActor func testA2_unavailableSignatureDropsMarkAndSignsOnce() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        try app.addMachine(machineOf("A"))   // A を見ている
        try await waitFor { w.links.made.count == 1 }
        _ = try await addHandshaken(app, w, machineOf("B"))   // B の握手で (b) の認証が出る
        try await waitFor { w.key.signing.pendingCount == 1 }
        let a = w.links.made[0]
        a.emit(.ready(handshakeHash: Data(repeating: 3, count: 64)))   // 認証中に A の握手（(c)）
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        let text = "この端末では、顔・指紋で開けませんでした"
        w.key.signing.resolveNext(.unavailable(text))
        try await waitFor { app.ui.banner?.text == text }
        await w.clock.settle()
        XCTAssertEqual(app.ui.banner?.text, text, "帯は使えなかった文")
        XCTAssertEqual(w.key.signing.calls, 1, "使えなかった後に、同じ印で署名を重ねない")
    }

    /// 裏から戻った時の (b) は、見ている PC が握手していなくても立つ。見ていない PC の握手だけで、認証が1回出る（(c) では出ない並び）
    @MainActor func testA5_backgroundReturnMarkSignsOnceWhenOnlyOtherPCHandshakes() async throws {
        let (app, w) = startedApp()
        try app.addMachine(machineOf("A"))   // A を見ている（握手はさせない）
        try await waitFor { w.links.made.count == 1 }
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)   // (b): 対象がまだ無いので、印は残る
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 0, "握手した PC が無いので、まだ出ない")
        _ = try await addHandshaken(app, w, machineOf("B"))   // 見ていない B の握手だけ
        try await waitFor { w.key.signing.calls == 1 }
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 1, "(b) の印で、認証はちょうど1回")
    }

}
