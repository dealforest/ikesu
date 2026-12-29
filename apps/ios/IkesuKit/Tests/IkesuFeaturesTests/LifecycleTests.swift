import XCTest
import IkesuLink
import IkesuProtocol
@testable import IkesuFeatures

final class LifecycleTests: XCTestCase {
    /// 覆いが先、片付けは ③ の順（全部の片付け → 閉じる処理の開始 → 終わり）
    @MainActor func testE22_recordOrder_coverSweepBeginEnd() async throws {
        let (app, w) = startedApp()
        let sweeper = FakeSweeper(); sweeper.rec = w.rec
        app.register(sweeper)
        _ = try await addHandshaken(app, w, machineOf("A"))
        w.rec.add("MARK")
        await app.scenePhaseChanged(.background)
        let log = w.rec.log
        let after = Array(log[(log.firstIndex(of: "MARK")! + 1)...])
        let cover = after.firstIndex(of: "cover.show")
        let sweep = after.firstIndex(of: "sweep:all")
        let begin = after.firstIndex(of: "begin")
        let end = after.firstIndex(of: "end:1")
        XCTAssertNotNil(cover)
        XCTAssertLessThan(cover!, sweep!)
        XCTAssertLessThan(sweep!, begin!)
        XCTAssertLessThan(begin!, end!)
    }

    /// .inactive だけでは、接続にも片付けにも触らない
    @MainActor func testE22_inactiveDoesNothingToConnections() async throws {
        let (app, w) = startedApp()
        let sweeper = FakeSweeper(); sweeper.rec = w.rec
        app.register(sweeper)
        await app.scenePhaseChanged(.inactive)
        XCTAssertFalse(w.rec.log.contains("sweep:all"))
        XCTAssertFalse(w.rec.log.contains("begin"))
    }

    /// 裏と前を往復しても、戻るたびに1回だけつなぐ（.inactive の出入りでは、つなぎ直さない）
    @MainActor func testBackgroundInactiveActiveOnce() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.inactive)
        await app.scenePhaseChanged(.active)
        await app.scenePhaseChanged(.inactive)
        await app.scenePhaseChanged(.active)
        XCTAssertEqual(w.links.made.count, 2, "裏から戻った時の1回だけ")
    }

    /// 回線の変わり目: 同じ値の true は、つなぎ直さない
    @MainActor func testPathTrueRepeatedNoConnect() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        w.path.emit(true)
        w.path.emit(true)
        XCTAssertEqual(w.links.made.count, 1)
    }

    /// 回線が false から true に変わった時だけ、切れている PC をつなぎ直す（取り消された PC も、この時に1回）
    @MainActor func testPathFalseThenTrueOneShotOnce() async throws {
        let (app, w) = startedApp()
        let a = try await addHandshaken(app, w, machineOf("A"))
        a.finish(LinkClose(kind: .revoked))
        try await waitFor { app.connections.sources["A"]?.auth == .disconnected }
        XCTAssertEqual(w.links.made.count, 1)
        w.path.emit(false)
        w.path.emit(true)
        try await waitFor { w.links.made.count == 2 }
        w.path.emit(true)
        XCTAssertEqual(w.links.made.count, 2)
    }

    /// 覆い: 前面で収録中でないと分かった時だけ外す。unknown は覆ったまま
    @MainActor func testCover_inactiveActiveHides() async throws {
        let (app, w) = startedApp()
        app.sceneAttached(capture: .inactive)
        await app.scenePhaseChanged(.active)
        XCTAssertFalse(app.covered)
        XCTAssertFalse(w.cover.isShown)
    }

    @MainActor func testCover_activeWithoutCaptureChangeStaysCoveredWhenCaptured() async throws {
        let (app, w) = startedApp()
        app.sceneAttached(capture: .active)
        await app.scenePhaseChanged(.active)
        XCTAssertTrue(app.covered, "収録中（.active）は覆う")
        XCTAssertTrue(w.cover.isShown)
    }

    @MainActor func testCover_captureInactiveFalseOnlyAfterChange() async throws {
        let (app, _) = startedApp()
        app.sceneAttached(capture: .active)
        await app.scenePhaseChanged(.active)
        app.captureStateChanged(.inactive)
        XCTAssertFalse(app.covered)
    }

    @MainActor func testCover_newModelIsTrue() {
        let (app, _) = startedApp()
        XCTAssertTrue(app.covered)
    }

    /// 裏から戻ると、つなぎ直した PC の握手で認証が1回出る（(b)）
    @MainActor func testForegroundReturnAuthOnce() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.calls == 1 }
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        try await waitFor { w.links.made.count == 2 }
        w.links.made[1].emit(.ready(handshakeHash: Data(repeating: 2, count: 64)))
        try await waitFor { w.key.signing.calls == 2 }
        XCTAssertEqual(w.key.signing.calls, 2)
    }

    /// 裏へ回っている間は、回線が戻っても、つながない（前面に居ない）
    @MainActor func testBackgroundNoConnectOnPathChange() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        await app.scenePhaseChanged(.background)
        w.path.emit(false)
        w.path.emit(true)
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(w.links.made.count, 1)
    }

    /// 裏へ回る片付けの期限が来たら、閉じる処理を待たずに残りを閉じる（A1 の期限）
    @MainActor func testBackgroundExpirationClosesWithoutWaiting() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        await app.scenePhaseChanged(.background)
        w.background.expireNow()
        XCTAssertTrue(w.rec.log.contains("end:1"))
    }

    /// 裏で起動したら、前面にせず、認証の印も立てない。次の .active で1回だけつなぐ
    @MainActor func testStartInBackgroundConnectsOnlyOnActive() async throws {
        let w = World()
        let app = AppModel(w.deps())
        try w.key.reset()
        w.key.signing.setOutcome(.signed(Data([1])))
        try w.machines.save([machineOf("A")])
        await app.scenePhaseChanged(.background)
        app.start()
        await settle()
        XCTAssertEqual(w.links.made.count, 0, "裏で起動したら、つながない")
        XCTAssertEqual(w.key.signing.calls, 0, "裏で起動したら、認証の印を立てない")
        await app.scenePhaseChanged(.active)
        try await waitFor { w.links.made.count == 1 }
        await settle()
        XCTAssertEqual(w.links.made.count, 1, "前面へ戻った時に、1回だけつなぐ")
    }

    /// 起動の順が「.active → start()」でも、接続は1回だけ作られ、認証も1回だけ出る
    @MainActor func testActiveBeforeStartStillConnectsOnce() async throws {
        let w = World()
        let app = AppModel(w.deps())
        try w.key.reset()
        w.key.signing.setOutcome(.signed(Data([1])))
        try w.machines.save([machineOf("A")])
        app.sceneAttached(capture: .inactive)
        await app.scenePhaseChanged(.active)
        XCTAssertEqual(w.links.made.count, 0, "start の前は、一覧も接続も無い")
        app.start()
        try await waitFor { w.links.made.count == 1 }
        w.links.made[0].emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitFor { w.key.signing.calls == 1 }
        await app.scenePhaseChanged(.inactive)   // 認証の表示が出て、閉じた
        await app.scenePhaseChanged(.active)
        await settle()
        XCTAssertEqual(w.links.made.count, 1)
        XCTAssertEqual(w.key.signing.calls, 1)
    }

    /// 裏で起こされた（通知の「もう10分後」など）時は、場面が付いて起動しても、つながない・署名しない。次の .active で、接続が1回・署名が1回
    @MainActor func testC1_launchedInBackgroundConnectsOnlyAtTheNextActive() async throws {
        let w = World()
        try w.machines.save([machineOf("A")])
        let app = AppModel(w.deps())
        try? w.key.reset()
        w.key.signing.setOutcome(.signed(Data([1])))
        app.launchedInBackground()
        app.sceneAttached(capture: .unknown)
        app.start()
        XCTAssertEqual(w.links.made.count, 0, "裏で起こされた: 作った接続は0")
        XCTAssertEqual(w.key.signing.calls, 0, "裏で起こされた: 署名は0")
        await app.scenePhaseChanged(.active)
        try await waitFor { w.links.made.count == 1 }
        w.links.made[0].emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitFor { w.key.signing.calls == 1 }
        XCTAssertEqual(w.links.made.count, 1, "次の .active で接続は1回")
        XCTAssertEqual(w.key.signing.calls, 1, "認証は1回")
    }

    /// 起動した後に「裏で起こされた」を受けても、何もしない（一度つないだ後は、.inactive と .active の出入りで、つなぎ直さない・認証を出し直さない）
    @MainActor func testC2_launchedInBackgroundAfterStartDoesNothing() async throws {
        let (app, w) = startedApp()
        let link = try await addHandshaken(app, w, machineOf("A"))   // 握手だけ（鍵がかかったまま。.active で認証の印が立つと、署名する）
        link.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        for _ in 0..<200 { await Task.yield() }   // 起動の時の認証（非同期）を済ませてから、数える
        let made = w.links.made.count
        let signs = w.key.signing.calls
        app.launchedInBackground()
        XCTAssertFalse(app.inBackground, "起動した後に呼んでも、裏の印は立たない（次の .active で前面へ戻る処理を、走らせない）")
        await app.scenePhaseChanged(.inactive)
        await app.scenePhaseChanged(.active)
        for _ in 0..<200 { await Task.yield() }   // 起きないことを見る（待つ時間は決めず、順番を譲る）
        XCTAssertEqual(w.links.made.count, made, "起動した後は、接続を作らない")
        XCTAssertEqual(w.key.signing.calls, signs, "起動した後は、認証の印を立てず、署名しない")
    }

    // MARK: 外から開く入口（PR-S1 番号 2。E1〜E11・E13）

    /// 前面に出ている（覆いが外れている）、PC 1台の起動済み。収録の状態は inactive
    @MainActor func frontApp(pc: Bool = true) async throws -> (AppModel, World) {
        let (app, w) = startedApp()
        if pc { _ = try await addHandshaken(app, w, machineOf("A")) }
        app.sceneAttached(capture: .inactive)
        await app.scenePhaseChanged(.active)
        return (app, w)
    }

    /// E1: 自動の認証を止めた PC があっても、外から開いた時は認証を出さない。ベル（byUser）と同じ入口では出す
    @MainActor func testE1_outsideOpenSignsNothingButTheBellSignsOnce() async throws {
        let (app, w) = startedApp()
        let link = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.calls == 1 }   // 起動の時の認証（1回）が済んでから、拒否を返す
        link.emit(.message(jmsg("error", ["message": .string("operate rejected")])))
        try await waitFor { app.connections.sources["A"]?.autoUnlockSuppressed == true }
        app.sceneAttached(capture: .inactive)
        await app.scenePhaseChanged(.active)
        let base = w.key.signing.calls
        app.requestDecisionsFromOutside()
        XCTAssertTrue(app.ui.showDecisions, "外から開く")
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(w.key.signing.calls, base, "外から開いても、認証は出ない")
        app.setDecisionsShown(false)
        app.setDecisionsShown(true)   // 対照: ベル（byUser）は、いつもどおり認証を1回出す
        try await waitFor { w.key.signing.calls == base + 1 }
    }

    /// E4: 裏にいる時に外から開く要求は、前面へ戻った（.active）の終わりで開く
    @MainActor func testE4_requestWhileBackgroundOpensAtActive() async throws {
        let (app, _) = try await frontApp()
        await app.scenePhaseChanged(.background)
        app.requestDecisionsFromOutside()
        XCTAssertFalse(app.ui.showDecisions, "裏の間は、まだ出ない")
        await app.scenePhaseChanged(.active)
        XCTAssertTrue(app.ui.showDecisions)
    }

    /// E5: .inactive の間は、まだ出ない。.active で出る。送信は1通も増えない（E13）
    @MainActor func testE5_inactiveWaitsThenActiveOpensWithoutSending() async throws {
        let (app, w) = startedApp()
        let link = try await addHandshaken(app, w, machineOf("A"))
        app.sceneAttached(capture: .inactive)
        await app.scenePhaseChanged(.inactive)
        let sent = link.sent.count
        app.requestDecisionsFromOutside()
        XCTAssertFalse(app.ui.showDecisions, ".inactive では、まだ出ない")
        await app.scenePhaseChanged(.active)
        XCTAssertTrue(app.ui.showDecisions)
        XCTAssertEqual(link.sent.count, sent, "E13: PC へ出た通は 0")
    }

    /// E6: 出た後に閉じて、.inactive と .active を通っても、もう出ない（要求は1回だけ）
    @MainActor func testE6_closedPanelDoesNotReopenOnLaterActive() async throws {
        let (app, _) = try await frontApp()
        app.requestDecisionsFromOutside()
        XCTAssertTrue(app.ui.showDecisions)
        app.setDecisionsShown(false)
        await app.scenePhaseChanged(.inactive)
        await app.scenePhaseChanged(.active)
        XCTAssertFalse(app.ui.showDecisions, "閉じた後は、開き直さない")
    }

    /// E7: だめだった要求は、後から開かない（PC 名の一覧が出ていて、だめ → 閉じて .inactive → .active でも出ない）
    @MainActor func testE7_refusedRequestNeverOpensLater() async throws {
        let (app, _) = try await frontApp()
        app.setMachineListShown(true)
        app.requestDecisionsFromOutside()
        XCTAssertFalse(app.ui.showDecisions, "PC 名の一覧が出ている間は、出ない")
        app.setMachineListShown(false)
        await app.scenePhaseChanged(.inactive)
        await app.scenePhaseChanged(.active)
        XCTAssertFalse(app.ui.showDecisions, "だめだった要求は、後から開かない")
    }

    /// E8: 裏で受けて、31秒たってから戻ると、出ない。その後の .inactive → .active でも出ない
    @MainActor func testE8_requestOlderThan30SecondsIsDropped() async throws {
        let (app, w) = try await frontApp()
        await app.scenePhaseChanged(.background)
        app.requestDecisionsFromOutside()
        w.clock.advance(by: .seconds(31))
        await app.scenePhaseChanged(.active)
        XCTAssertFalse(app.ui.showDecisions, "30秒を過ぎた要求は捨てる")
        await app.scenePhaseChanged(.inactive)
        await app.scenePhaseChanged(.active)
        XCTAssertFalse(app.ui.showDecisions)
    }

    /// E9: 裏へ回っても、30秒以内に戻れば開く（捨てない）
    @MainActor func testE9_requestSurvivesBackgroundWithinThirtySeconds() async throws {
        let (app, w) = try await frontApp()
        await app.scenePhaseChanged(.inactive)
        app.requestDecisionsFromOutside()
        XCTAssertFalse(app.ui.showDecisions)
        await app.scenePhaseChanged(.background)
        w.clock.advance(by: .seconds(10))
        await app.scenePhaseChanged(.active)
        XCTAssertTrue(app.ui.showDecisions, "10秒後に戻れば開く")
    }

    /// E10: 収録の状態が .unknown の間は出ない。決まった時に出る。収録中（.active）は、31秒後の .inactive でも出ない
    @MainActor func testE10_unknownCaptureWaitsAndActiveCaptureDropsAfterThirtySeconds() async throws {
        let (app, w) = try await frontApp()
        // 収録の状態が .unknown のまま前面へ
        let (unknownApp, _) = try await frontApp()
        unknownApp.sceneAttached(capture: .unknown)
        await unknownApp.scenePhaseChanged(.active)
        unknownApp.requestDecisionsFromOutside()
        XCTAssertFalse(unknownApp.ui.showDecisions, ".unknown の間は、まだ出ない")
        unknownApp.captureStateChanged(.inactive)
        XCTAssertTrue(unknownApp.ui.showDecisions, "収録の状態が決まった時に出る")
        // 収録中（.active）。31秒たってから .inactive になっても、捨てている
        app.captureStateChanged(.active)
        app.requestDecisionsFromOutside()
        XCTAssertFalse(app.ui.showDecisions, "収録中は、出ない")
        w.clock.advance(by: .seconds(31))
        app.captureStateChanged(.inactive)
        XCTAssertFalse(app.ui.showDecisions, "30秒を過ぎたら捨てる")
    }

    /// E11: 出す所が塞がっている時は、出ない。塞がりが無くなっても、後から開かない。塞がり 0 の対照は出る
    @MainActor func testE11_eachBlockerKeepsThePanelShut() async throws {
        let blockers: [(String, (AppModel) -> Void)] = [
            ("選ぶ画面", { $0.setPickerShown(true) }),
            ("PC の画面の短いシート", { $0.ui.screenSheet = true }),
            ("PC 名の一覧", { $0.setMachineListShown(true) }),
        ]
        for (name, block) in blockers {
            let (app, _) = try await frontApp()
            block(app)
            app.requestDecisionsFromOutside()
            XCTAssertFalse(app.ui.showDecisions, "\(name) が出ている間は、出ない")
        }
        let (none, _) = try await frontApp(pc: false)
        none.requestDecisionsFromOutside()
        XCTAssertFalse(none.ui.showDecisions, "PC が0台では、出ない")
        let (busy, _) = try await frontApp()
        busy.frontBusy = { true }
        busy.requestDecisionsFromOutside()
        XCTAssertFalse(busy.ui.showDecisions, "端末の前に何かが出ている間は、出ない")
        let (free, _) = try await frontApp()
        free.frontBusy = { false }
        free.requestDecisionsFromOutside()
        XCTAssertTrue(free.ui.showDecisions, "対照: 塞がりが無ければ出る")
    }

    /// E2: 認証を取り消した直後 → 一覧を閉じる → 外から開く。一覧が出て、署名は増えず、PC へ出た通も増えない（E13）
    @MainActor func testE2_outsideOpenAfterACancelledSignStaysQuiet() async throws {
        let (app, w) = startedApp()
        w.key.signing.setOutcome(.cancelled)   // 起動の時の認証は取り消す（A は、止めていない 1台のまま）
        let link = try await addHandshaken(app, w, machineOf("A"))
        app.sceneAttached(capture: .inactive)
        await app.scenePhaseChanged(.active)
        try await waitFor { w.key.signing.calls == 1 }
        for _ in 0..<200 { await Task.yield() }
        w.key.signing.setHold(true)
        app.setDecisionsShown(true)   // 「顔・指紋で開く」（ベル）: 認証を始める
        try await waitFor { w.key.signing.pendingCount == 1 }
        w.key.signing.resolveNext(.cancelled)   // 利用者が取り消す
        for _ in 0..<200 { await Task.yield() }
        app.setDecisionsShown(false)   // 一覧を閉じる
        let base = w.key.signing.calls
        let sent = link.sent.count
        app.requestDecisionsFromOutside()
        XCTAssertTrue(app.ui.showDecisions, "取り消した後でも、外から開けば一覧が出る")
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(w.key.signing.calls, base, "取り消した認証を、外から開いて出し直さない")
        XCTAssertEqual(link.sent.count, sent, "E13: PC へ出た通は 0")
    }

    /// E3: PC が2台。A は認証の最中、B は自動の認証を止めている → 外から開く。B の認証は出ず、署名は A の1回だけ
    @MainActor func testE3_outsideOpenDoesNotSignTheSuppressedSecondMachine() async throws {
        let (app, w) = startedApp()
        w.key.signing.setHold(true)
        let linkA = try await addHandshaken(app, w, machineOf("A"))
        try await waitFor { w.key.signing.pendingCount == 1 }   // A の認証が最中
        let linkB = try await addHandshaken(app, w, machineOf("B"))
        app.connections.suppressAutoUnlock(source: "B")   // B は自動の認証を止めている
        app.sceneAttached(capture: .inactive)
        await app.scenePhaseChanged(.active)
        let base = w.key.signing.calls
        let sentB = linkB.sent.count
        app.requestDecisionsFromOutside()
        XCTAssertTrue(app.ui.showDecisions)
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(w.key.signing.calls, base, "認証の最中に外から開いても、署名は増えない")
        w.key.signing.resolveNext(.signed(Data([1])))   // A の認証が済む
        try await waitFor { linkA.sent.contains { $0["type"]?.stringValue == "operate" } }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(w.key.signing.calls, base, "B の認証は出ない（署名は A の1回だけ）")
        XCTAssertFalse(linkB.sent.contains { $0["type"]?.stringValue == "operate" }, "B へは operate を送らない")
        XCTAssertEqual(linkB.sent.count, sentB, "E13: B へ出た通は 0")
    }

    /// E4 対照: 覚えた知らせが1件ある時も、裏から戻ると外から開いた一覧が出る
    @MainActor func testE4Contrast_aRememberedReminderDoesNotBlockTheOutsideOpen() async throws {
        let (app, w) = try await frontApp()
        app.reminders.toggle(ReminderModel.Target(id: "d1", source: "A"))
        try await waitFor { w.reminders.calls.last == "prepare" }
        w.reminders.replyPrepare(0, .allowed(summaryOn: false))
        try await waitFor { w.reminders.calls.contains("add") }
        w.reminders.replyAdd(0, true)
        try await waitFor { app.reminders.isSet(for: "d1") }
        await app.scenePhaseChanged(.background)
        app.requestDecisionsFromOutside()
        XCTAssertFalse(app.ui.showDecisions, "裏の間は、まだ出ない")
        await app.scenePhaseChanged(.active)
        XCTAssertTrue(app.ui.showDecisions, "覚えた知らせが1件あっても出る")
        XCTAssertTrue(app.reminders.isSet(for: "d1"), "予約は残ったまま")
    }

    /// E4 対照（保留中のトースト）: 短い知らせが出ている間も、裏から戻れば外から開いた一覧が出る
    @MainActor func testE4Contrast_aPendingToastDoesNotBlockTheOutsideOpen() async throws {
        let (app, _) = try await frontApp()
        app.showToast("接続が切れました")
        await app.scenePhaseChanged(.background)
        app.requestDecisionsFromOutside()
        XCTAssertFalse(app.ui.showDecisions, "裏の間は、まだ出ない")
        await app.scenePhaseChanged(.active)
        XCTAssertTrue(app.ui.showDecisions, "保留中の知らせがあっても出る")
    }

    /// E12: 詳細を開いて下書きを入れた後、外から開いても、詳細は同じ実体・下書きは同じまま。1件だけの時は、詳細は開かずに一覧が出る
    @MainActor func testE12_outsideOpenKeepsTheDetailAndTheDraft() async throws {
        func item(_ id: String) -> JSONValue {
            let option: [String: JSONValue] = ["id": .string("o1"), "label": .string("承認")]
            let fields: [String: JSONValue] = [
                "id": .string(id), "title": .string("題"), "notify": .bool(true), "allow_text": .bool(true),
                "options": .array([.object(option)]), "multi_select": .bool(false), "media_items": .array([]),
                "location": .string("場所"), "kind": .string("agent_prompt"), "locked": .bool(false),
            ]
            return .object(fields)
        }
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        app.sceneAttached(capture: .inactive)
        await app.scenePhaseChanged(.active)
        link.emit(.message(jmsg("snapshot", ["decisions": .array([item("d1"), item("d2")])])))
        try await waitFor { app.store.items.count == 2 }
        let panel = DecisionsPanelModel(app: app)
        app.setDecisionsShown(true)
        panel.open(id: "A~d1")
        let detail = try XCTUnwrap(panel.detail)
        var draft = detail.draft
        draft.text = "理由"
        detail.draft = draft
        app.requestDecisionsFromOutside()
        for _ in 0..<200 { await Task.yield() }
        XCTAssertTrue(panel.detail === detail, "外から開いても、詳細は同じ実体")
        XCTAssertEqual(panel.detail?.draft.text, "理由", "下書きは同じ")

        // 1件だけの時: 詳細は開かず、一覧が出る（panel.detail は nil のまま）
        let (one, w1) = startedApp()
        let oneLink = try await addOperable(one, w1, machineOf("B"))
        oneLink.emit(.message(jmsg("snapshot", ["decisions": .array([item("d1")])])))   // 本当に1件を受けてから開く
        try await waitFor { one.store.items.count == 1 }
        one.sceneAttached(capture: .inactive)
        await one.scenePhaseChanged(.active)
        let onePanel = DecisionsPanelModel(app: one)
        one.requestDecisionsFromOutside()
        XCTAssertTrue(one.ui.showDecisions, "一覧が出る")
        XCTAssertNil(onePanel.detail, "1件だけでも、詳細は勝手に開かない")
    }
}
