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
        let (app, _, a) = try await baselineA()
        app.coordinator.sweep(.machine(source: "A", reason: .revoked))   // ②: つながったまま鍵がかかった
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        XCTAssertNil(app.ui.arrival, "② の後の最初の一覧（鍵の間に増えた分）は、知らせない")
    }

    // MARK: 押す（つづき）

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

    /// 回答を送った質問は、鍵の片付けの後に同じ id が戻っても、新着にしない（送信待ちの有無で数えない）
    @MainActor func testSentAnswerComingBackAfterTheLockIsNotNew() async throws {
        let (app, _, a) = try await baselineA()
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        app.answers.setDraft(Draft(options: ["o1"]), for: "A~x2")
        _ = app.answers.submit(decision: try XCTUnwrap(app.store.items.first { $0.id == "A~x2" }))
        app.coordinator.sweep(.machine(source: "A", reason: .operateExpired))   // ②: 送信待ちは残る
        try await deliver(a, app, [(id: "x1", notify: nil)])   // 鍵の間の一覧（基準）
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])   // x2 が戻る
        XCTAssertNil(app.ui.arrival, "送った質問は、戻っても新着にしない")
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
        app.coordinator.sweep(.all)   // ③: 基準からやり直す（この次の一覧は基準だけ）
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil)])
        try await deliver(a, app, [(id: "x1", notify: nil), (id: "x2", notify: nil), (id: "x3", notify: nil)])
        XCTAssertGreaterThan(try XCTUnwrap(app.ui.arrival?.serial), first, "消した後も番号は戻さない")
    }

    // MARK: 押せる行の文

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
