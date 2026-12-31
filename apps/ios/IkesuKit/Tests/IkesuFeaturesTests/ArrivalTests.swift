import XCTest
import IkesuProtocol
import IkesuLink
@testable import IkesuFeatures

/// 開いている間に来た新しい質問の知らせ（設計 6.7。U7 の部品: 数え方・出す条件・消す・押す）
final class ArrivalTests: XCTestCase {
    /// 一覧（snapshot）を送る。items は (id, notify)。notify が nil の物は、PC が notify を付けていない（真）
    private func list(_ items: [(id: String, notify: Bool?)]) -> JSONValue {
        jmsg("snapshot", ["decisions": .array(items.map { item in
            var o: [String: JSONValue] = ["id": .string(item.id), "raw_title": .string("題 \(item.id)"), "kind": .string("agent_prompt")]
            if let notify = item.notify { o["notify"] = .bool(notify) }
            return .object(o)
        })])
    }

    /// つないで、最初の一覧（基準）を入れた PC A を返す
    @MainActor private func baselineA() async throws -> (AppModel, World, FakeLink) {
        let (app, w) = startedApp()
        await uncovered(app)   // 押せる知らせは、覆いの外（前面にいる）でだけ出す（arrivalAllowed）
        let a = try await addOperable(app, w, machineOf("A"))
        a.emit(.message(list([(id: "x1", notify: nil)])))
        try await waitFor { app.store.ids.contains("A~x1") }
        return (app, w, a)
    }

    /// 基準を入れた後の一覧（x1 は前から、ほかは今届いた物）を入れて、着いたのを待つ
    @MainActor private func deliver(_ a: FakeLink, _ app: AppModel, _ items: [(id: String, notify: Bool?)]) async throws {
        a.emit(.message(list(items)))
        let last = items.last!.id
        try await waitFor { app.store.ids.contains("A~\(last)") }
    }

    /// 一覧を送る。第2の値が真の質問は、PC が鍵をかけている（headingOnly）
    @MainActor private func deliverLocked(_ a: FakeLink, _ app: AppModel, _ items: [(String, Bool)]) async throws {
        let decisions: [JSONValue] = items.map { id, locked in
            .object(["id": .string(id), "raw_title": .string("題 \(id)"), "kind": .string("agent_prompt"), "locked": .bool(locked)])
        }
        a.emit(.message(jmsg("snapshot", ["decisions": .array(decisions)])))
        let last = items.last!.0
        try await waitFor { app.store.ids.contains("A~\(last)") }
    }

    // MARK: 数え方

    @MainActor func testFirstListOnlySetsTheBaseline() async throws {
        let (app, _, _) = try await baselineA()
        XCTAssertNil(app.ui.arrival, "つないだ直後の最初の一覧は、基準を入れるだけ（知らせない）")
    }

    @MainActor func testOneNewQuestionAfterTheBaselineShowsItsId() async throws {
        let (app, _, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        XCTAssertEqual(app.ui.arrival?.id, "A~x2")
        XCTAssertEqual(app.ui.arrival?.count, 1)
        XCTAssertEqual(app.ui.arrival?.source, "A")
    }

    @MainActor func testNotifyFalseQuestionDoesNotShow() async throws {
        let (app, _, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: false)])
        XCTAssertNil(app.ui.arrival, "PC が知らせないと付けた質問は、知らせない")
    }

    @MainActor func testTwoNewQuestionsShowACountWithoutAnId() async throws {
        let (app, _, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil), (id: "x3", notify: nil)])
        XCTAssertNil(app.ui.arrival?.id, "2件以上は、件数の文（押すと一覧）")
        XCTAssertEqual(app.ui.arrival?.count, 2)
    }

    // MARK: 出す条件

    @MainActor func testPanelOpenBlocksArrival() async throws {
        let (app, _, a) = try await baselineA()
        app.ui.showDecisions = true   // 広いパネルを出している間（持ち主は .root のまま）
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        XCTAssertNil(app.ui.arrival, "広いパネルを出している間は出さない")
    }

    @MainActor func testSettingsOpenBlocksArrival() async throws {
        let (app, _, a) = try await baselineA()
        app.openSettings()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        XCTAssertNil(app.ui.arrival, "設定が出ている間は出さない")
    }

    // MARK: 押す

    @MainActor func testPressWhileBlockedDoesNothing() async throws {
        let (app, _, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        let serial = try XCTUnwrap(app.ui.arrival?.serial)
        DecisionsPanelModel(app: app).openFromArrival(serial: serial, blocked: true)
        XCTAssertFalse(app.ui.showDecisions, "覆いが出ている間の押しは、通らない")
        XCTAssertNotNil(app.ui.arrival, "通らなかった押しは、知らせを消さない")
    }

    @MainActor func testStaleSerialPressDoesNothing() async throws {
        let (app, _, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        let old = try XCTUnwrap(app.ui.arrival?.serial)
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil), (id: "x3", notify: nil)])
        XCTAssertGreaterThan(try XCTUnwrap(app.ui.arrival?.serial), old, "替わった知らせは、前より大きい番号")
        DecisionsPanelModel(app: app).openFromArrival(serial: old, blocked: false)
        XCTAssertFalse(app.ui.showDecisions, "押しかけた間に別の知らせに替わったら、何もしない")
    }

    @MainActor func testPressOpensThePanelAndTheArrivedQuestion() async throws {
        let (app, _, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        let serial = try XCTUnwrap(app.ui.arrival?.serial)
        let panel = DecisionsPanelModel(app: app)
        panel.openFromArrival(serial: serial, blocked: false)
        XCTAssertTrue(app.ui.showDecisions)
        XCTAssertNil(app.ui.arrival, "押したら、知らせは消える")
        XCTAssertEqual(panel.detail?.decisionId, "A~x2", "1件の知らせは、その判断の詳細を開く")
    }

    // MARK: 消す

    @MainActor func testArrivalExpiresAfterFiveSeconds() async throws {
        let (app, w, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        XCTAssertNotNil(app.ui.arrival)
        w.clock.advance(by: .seconds(5))
        try await waitFor { app.ui.arrival == nil }
    }

    @MainActor func testArrivalStaysAt4999msAndGoesAt5000ms() async throws {
        let (app, w, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        w.clock.advance(by: .milliseconds(4999))
        await w.clock.settle()
        XCTAssertNotNil(app.ui.arrival, "4,999ms では、まだ残る（5秒を1秒に縮めると落ちる）")
        w.clock.advance(by: .milliseconds(1))
        try await waitFor { app.ui.arrival == nil }
    }

    @MainActor func testSweepAllDropsTheArrival() async throws {
        let (app, _, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        app.coordinator.sweep(.all)
        XCTAssertNil(app.ui.arrival, "③ で消える")
    }

    @MainActor func testSweepOfAnotherMachineKeepsTheArrival() async throws {
        let (app, _, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        app.coordinator.sweep(.machine(source: "B", reason: .revoked))
        XCTAssertEqual(app.ui.arrival?.source, "A", "ほかの PC の片付けでは消えない")
        app.coordinator.sweep(.machine(source: "A", reason: .revoked))
        XCTAssertNil(app.ui.arrival, "② で、その PC の知らせは消える")
    }

    // MARK: 基準のやり直し（つなぎ直し・② の後の最初の一覧は、知らせない）

    @MainActor func testReconnectFirstListOnlySetsTheBaseline() async throws {
        let (app, _, a) = try await baselineA()
        app.coordinator.handle(.transportLost(source: "A"))   // 切れた
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        XCTAssertNil(app.ui.arrival, "切れている間に増えた分は、つなぎ直した後の最初の一覧で知らせない")
    }

    @MainActor func testHandshakeDoneFirstListOnlySetsTheBaseline() async throws {
        let (app, _, a) = try await baselineA()
        app.coordinator.handle(.handshakeDone(source: "A"))
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        XCTAssertNil(app.ui.arrival, "つないだ直後の最初の一覧は、基準を入れるだけ")
    }

    @MainActor func testLockedMachineFirstListOnlySetsTheBaseline() async throws {
        let (app, w, a) = try await baselineA()
        a.emit(.message(jmsg("operate_expired")))   // 本物の鍵: PC が認証を切らす（施錠）
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        let signed = w.key.signing.calls
        app.unlockTapped()   // 認証し直す: 署名が1回増え、operate_ok を待つ
        try await waitFor { w.key.signing.calls == signed + 1 && app.connections.sources["A"]?.auth == .awaitingOperateOK }
        a.emit(.message(jmsg("operate_ok")))
        try await waitFor { app.connections.sources["A"]?.auth == .operable }
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])   // 再認証の後の最初の一覧は基準だけ
        XCTAssertNil(app.ui.arrival, "再認証の後の最初の一覧（鍵の間に増えた分）は、知らせない")
    }

    @MainActor func testPressWithThePanelAlreadyOpenDoesNothing() async throws {
        let (app, _, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        let serial = try XCTUnwrap(app.ui.arrival?.serial)
        app.ui.showDecisions = true   // パネルはもう出ている（知らせは出し直さない）
        let panel = DecisionsPanelModel(app: app)
        panel.openFromArrival(serial: serial, blocked: false)
        XCTAssertNil(panel.detail, "パネルがもう出ている時は、押しても詳細へ移らない")
    }

    @MainActor func testPressAfterTheArrivedQuestionIsGoneOpensTheListNotAnotherQuestion() async throws {
        let (app, _, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])   // 知らせ: x2
        let serial = try XCTUnwrap(app.ui.arrival?.serial)
        // 新しい知らせを出さずに、一覧を「x3 だけ（知らせない）」にする。x2 は消える（ベルの件数は1になる）
        try await deliver(a, app, [(id: "x3", notify: false)])
        XCTAssertEqual(app.store.ids, ["A~x3"], "前提: 一覧は x3 だけ（x2 は消えた）")
        XCTAssertEqual(app.ui.arrival?.serial, serial, "前提: 知らせは替わっていない")
        let panel = DecisionsPanelModel(app: app)
        panel.openFromArrival(serial: serial, blocked: false)
        XCTAssertTrue(app.ui.showDecisions, "パネルは開く")
        XCTAssertNil(panel.detail, "知らせの質問は消えたので、一覧を開く（ほかの質問 x3 は開かない）")
    }

    // MARK: 番号

    /// 回答を送った質問（送信待ち・返事は待ち）は、切れて、つなぎ直した後に同じ id が戻っても、新着にしない。
    /// 前提: 基準の一覧（x1 だけ）の後も、送信待ちの状態（idle・failed ではない）が残っている
    @MainActor func testSentAnswerComingBackAfterTheLockIsNotNew() async throws {
        let (app, _, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])   // x2 が知らせに
        app.answers.setDraft(Draft(options: ["o1"]), for: "A~x2")
        _ = app.answers.submit(decision: try XCTUnwrap(app.store.items.first { $0.id == "A~x2" }))
        app.dropArrival()   // x2 の知らせは、ここでは押して開いた事にする（この試験は、戻った時の新着だけを見る）
        app.coordinator.sweep(.machine(source: "A", reason: .operateExpired))   // ②: 基準と、送った質問の中身は消える。送信待ちは残る
        try await deliver(a, app, [(id: "x1", notify: nil)])   // 鍵の後の最初の一覧は x1 だけ（基準）
        let pending: Bool = {
            switch app.answers.status(for: "A~x2") {
            case .idle, .failed: return false
            default: return true
            }
        }()
        XCTAssertTrue(pending, "（前提）送った質問は、まだ送信待ち（idle・failed ではない）")
        // 同じ x2 が戻り、本当に新しい x9 も来る。知らせは x9 だけ（x2 は数えない）。x9 が出た事で、一覧が処理された事も分かる
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil), (id: "x9", notify: nil)])
        try await waitFor { app.ui.arrival?.id == "A~x9" }
        XCTAssertEqual(app.ui.arrival?.count, 1, "送った質問（x2）は、戻っても新着に数えない")
    }

    /// 読めた PC が切れて、つなぎ直した後に、鍵のかかった新しい質問が来ても、見出しは出さず件数の文にする
    @MainActor func testLockedNewQuestionAfterReconnectShowsNoHeading() async throws {
        let (app, _, a) = try await baselineA()
        app.coordinator.handle(.transportLost(source: "A"))
        app.coordinator.handle(.handshakeDone(source: "A"))
        try await deliverLocked(a, app, [("x1", false)])   // つなぎ直した後の最初の一覧は基準
        try await deliverLocked(a, app, [("x1", false), ("x2", true)])   // 鍵のかかった新しい質問
        let arrival = try XCTUnwrap(app.ui.arrival)
        XCTAssertEqual(arrival.heading, "", "鍵のかかった質問の見出しは、保持も表示もしない")
        XCTAssertEqual(arrival.line(readable: true), "判断待ち 1件", "見出しが無いので件数の文")
    }

    @MainActor func testSerialGrowsAfterTheArrivalIsDropped() async throws {
        let (app, _, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        let first = try XCTUnwrap(app.ui.arrival?.serial)
        app.coordinator.sweep(.all)   // ③: 基準からやり直す
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil), (id: "x3", notify: nil)])   // ③直後の基準（新しい x3 を含む）
        XCTAssertNil(app.ui.arrival, "③の後の最初の一覧は基準。新しい x3 も知らせない")
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil), (id: "x3", notify: nil), (id: "x4", notify: nil)])
        XCTAssertGreaterThan(try XCTUnwrap(app.ui.arrival?.serial), first, "消した後も番号は戻さない")
    }

    /// 一時の知らせが待っている間に、同じ質問に鍵がかかった → 一時の知らせが消えた後、見出しは出さず件数の文（番号はそのまま）
    @MainActor func testLockDuringAToastHidesTheHeadingWhenTheRowAppears() async throws {
        let (app, w, a) = try await baselineA()
        app.showToast("一時の知らせ")
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])   // 一時の知らせの間に x2 が来る
        XCTAssertEqual(app.ui.arrival?.id, "A~x2", "（前提）x2 の知らせが待っている")
        XCTAssertFalse(app.ui.arrival?.heading.isEmpty ?? true, "（前提）見出しがある")
        try await deliverLocked(a, app, [("x1", false), ("x2", true)])   // 同じ x2 に鍵がかかる
        w.clock.advance(by: .seconds(3))   // 一時の知らせが消える
        try await waitFor { app.ui.toast == nil }
        XCTAssertEqual(app.ui.arrival?.id, "A~x2", "番号と質問は、そのまま")
        XCTAssertEqual(app.ui.arrival?.heading, "", "鍵がかかった後は、見出しを出さない")
        XCTAssertEqual(app.ui.arrival?.line(readable: true), "判断待ち 1件")
    }

    /// 知らせが出ている最中に鍵がかかっても、見出しは消える
    @MainActor func testLockWhileTheArrivalIsShownHidesTheHeading() async throws {
        let (app, _, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        XCTAssertFalse(app.ui.arrival?.heading.isEmpty ?? true, "（前提）見出しがある")
        try await deliverLocked(a, app, [("x1", false), ("x2", true)])
        try await waitFor { app.ui.arrival?.heading == "" }   // 一覧が処理されて、見出しが消えるまで待つ
        XCTAssertEqual(app.ui.arrival?.id, "A~x2")
        XCTAssertEqual(app.ui.arrival?.line(readable: true), "判断待ち 1件", "鍵がかかったら、見出しを消して件数の文")
    }

    /// 覆いの間は、押せる知らせの5秒を数えない（覆いの裏で消えない）。外れたら、そこから5秒
    @MainActor func testArrivalClockPausesUnderTheCover() async throws {
        let (app, w, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        app.captureStateChanged(.active)   // 収録が始まる: 覆う
        XCTAssertTrue(app.covered, "（前提）覆っている")
        w.clock.advance(by: .seconds(10))
        await w.clock.settle()
        XCTAssertNotNil(app.ui.arrival, "覆いの間は、5秒が過ぎても残る")
        app.captureStateChanged(.inactive)   // 収録が終わる: 覆いが外れる
        XCTAssertFalse(app.covered, "（前提）覆いが外れた")
        w.clock.advance(by: .seconds(4))
        await w.clock.settle()
        XCTAssertNotNil(app.ui.arrival, "外れてから4秒では、まだ残る")
        w.clock.advance(by: .seconds(1))
        try await waitFor { app.ui.arrival == nil }
    }

    /// 描く・読む・押すの共通の値（一時の知らせ・覆い・取得の準備で出さない）と、読み上げの番号は1回だけ
    @MainActor func testVisibleArrivalAndAnnouncementAreOncePerSerial() async throws {
        let (app, _, _) = try await baselineA()
        app.showArrival(source: "A", id: "A~x9", count: 1, heading: "題")
        XCTAssertNil(app.visibleArrival(blocked: true), "覆い・選ぶ画面の間は出さない")
        app.showToast("一時")
        XCTAssertNil(app.visibleArrival(blocked: false), "一時の知らせの間は出さない")
        app.dropToast()
        XCTAssertNotNil(app.visibleArrival(blocked: false), "知らせが消えたら出す")
        let serial = try XCTUnwrap(app.ui.arrival?.serial)
        XCTAssertTrue(app.takeAnnouncement(serial), "初めての番号は、読んでよい")
        XCTAssertFalse(app.takeAnnouncement(serial), "同じ番号は、もう読まない")
    }

    func testLineShowsTheHeadingOnlyForOneReadableQuestion() {
        let one = Arrival(serial: 1, source: "A", id: "A~x2", count: 1, heading: "許可を求めています")
        XCTAssertEqual(one.line(readable: true), "判断待ち: 許可を求めています")
        XCTAssertEqual(one.line(readable: false), "判断待ち 1件", "鍵のかかった一覧は、見出しを出さない（件数だけ）")
        let two = Arrival(serial: 2, source: "A", id: nil, count: 2, heading: "")
        XCTAssertEqual(two.line(readable: true), "判断待ち 2件")
    }

    // MARK: 外から一覧を開いた時（近道・通知）は、知らせを消す

    @MainActor func testOpeningThePanelFromOutsideDropsTheArrival() async throws {
        let (app, _, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        XCTAssertNotNil(app.ui.arrival, "前提: 知らせが出ている")
        app.setDecisionsShown(true, byUser: false)   // 近道・通知から開く
        XCTAssertNil(app.ui.arrival, "外から一覧を開いた時は、知らせを消す（行も消える）")
    }

    // MARK: 一時の知らせと同時に来た時（知らせが消えてから5秒）

    /// 知らせが出ている間、押せる知らせの5秒は数えない（最初の5秒が知らせの中で終わっても、消えない）。知らせが消えてから5秒で消える
    @MainActor func testArrivalClockPausesWhileAToastIsUp() async throws {
        let (app, w, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])   // 押せる知らせは、時計 0 から5秒
        w.clock.advance(by: .seconds(2))
        app.showToast("一時の知らせ")   // 時計 2 から3秒（時計 5 に消える）
        w.clock.advance(by: .seconds(3))   // 時計 5: 押せる知らせの元の5秒と、知らせが消える時が同じ
        try await waitFor { app.ui.toast == nil }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNotNil(app.ui.arrival, "一時の知らせの間は数えない。知らせが消えてから5秒は残る")
        w.clock.advance(by: .seconds(5))
        try await waitFor { app.ui.arrival == nil }
    }

    /// 一時の知らせが出ている間に来た押せる知らせも、知らせが消えてから5秒を数える（出た時からは数えない）
    @MainActor func testArrivalShownDuringAToastCountsFiveSecondsAfterTheToast() async throws {
        let (app, w, a) = try await baselineA()
        app.showToast("一時の知らせ")
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        XCTAssertNotNil(app.ui.arrival, "前提: 知らせが出ている間に、押せる知らせが来た")
        w.clock.advance(by: .seconds(3))   // 一時の知らせが消える
        try await waitFor { app.ui.toast == nil }
        w.clock.advance(by: .seconds(4))   // 消えてから4秒（出た時から数えていれば、もう消えている）
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNotNil(app.ui.arrival, "押せる知らせは、一時の知らせが消えてから5秒残る")
        w.clock.advance(by: .seconds(1))
        try await waitFor { app.ui.arrival == nil }
    }
}
