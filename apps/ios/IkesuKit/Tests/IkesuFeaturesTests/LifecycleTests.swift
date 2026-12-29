import XCTest
import IkesuLink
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
}
