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
}
