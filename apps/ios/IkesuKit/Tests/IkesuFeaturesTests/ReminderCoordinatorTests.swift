import XCTest
import IkesuProtocol
import IkesuLink
@testable import IkesuFeatures

// 知らせ（10分後）が、Coordinator の道（回答の結果・PC の鍵の失効・PC の登録の削除・一覧の変化）で正しく消えるか・残るかの試験（PR-S1 番号 5 の続き: R11・R12 と、Coordinator の行）。
// 道具は、このファイルの中の private（Fakes.swift・Flows.swift の startedApp・addHandshaken・addOperable・waitFor は共用）。

@MainActor final class ReminderCoordinatorTests: XCTestCase {
    /// 選択肢つきの判断待ち1件（id は d1 など。PC の名前は A の印）
    private func decisionItem(_ id: String) -> JSONValue {
        let option: [String: JSONValue] = ["id": .string("o1"), "label": .string("承認")]
        let fields: [String: JSONValue] = [
            "id": .string(id), "title": .string("題"), "notify": .bool(true), "allow_text": .bool(true),
            "options": .array([.object(option)]), "multi_select": .bool(false), "media_items": .array([]),
            "location": .string("場所"), "kind": .string("agent_prompt"), "locked": .bool(false),
        ]
        return .object(fields)
    }

    private func snapshot(_ ids: [String]) -> JSONValue {
        jmsg("snapshot", ["decisions": .array(ids.map { decisionItem($0) })])
    }

    /// 知らせを1件、予約にする（OS の返事を、準備と足すの両方返す）
    private func setReminder(_ app: AppModel, _ w: World, _ t: ReminderModel.Target) async throws {
        app.reminders.toggle(t)
        try await waitFor { w.reminders.calls.last == "prepare" }
        w.reminders.replyPrepare(0, .allowed(summaryOn: false))
        try await waitFor { w.reminders.calls.contains("add") }
        w.reminders.replyAdd(0, true)
        try await waitFor { app.reminders.isSet(for: t.id) }
    }

    /// 終わるまで、他の Task に順を譲る（起きないことを見る。待つ時間は決めない）
    private func yieldMany() async {
        for _ in 0..<200 { await Task.yield() }
    }

    /// R11: その PC の一覧を、まだ受けていなければ、listChanged は何もしない（一覧に無いように見えても、予約は消さない）
    func testR11_listChangedBeforeAnySnapshotKeepsTheReminder() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await setReminder(app, w, .init(id: "A~d1", source: "A"))
        app.reminders.listChanged(source: "A")
        XCTAssertTrue(app.reminders.isSet(for: "A~d1"), "一覧を受けていない PC では、消さない")
    }

    /// R12: 一覧が変わった時、その判断が一覧に残っていれば予約は残り、無くなったら消える（一覧の受け取りを通す）
    func testR12_snapshotRemovingTheDecisionEndsItsReminder() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        link.emit(.message(snapshot(["d1", "d2"])))
        try await waitFor { app.store.items.count == 2 }
        try await setReminder(app, w, .init(id: "A~d1", source: "A"))
        link.emit(.message(snapshot(["d1"])))   // d2 だけ消えた: d1 の予約は残る
        try await waitFor { app.store.items.count == 1 }
        await yieldMany()
        XCTAssertTrue(app.reminders.isSet(for: "A~d1"), "判断が一覧に残っていれば、予約は残る")
        link.emit(.message(snapshot([])))   // d1 も一覧から消えた
        try await waitFor { !app.reminders.isSet(for: "A~d1") }
        XCTAssertFalse(app.reminders.isSet(for: "A~d1"))
    }

    /// (a) 回答の結果ごと: answered・answeredElsewhere・cancelled・expired は予約を消し、failed・unknown・reauth は残す
    func testCoordinatorAnswerOutcomesEndOrKeepTheReminder() async throws {
        let cases: [(status: String, message: String?, ends: Bool)] = [
            ("answered", nil, true),
            ("answered_elsewhere", nil, true),
            ("cancelled", nil, true),
            ("expired", nil, true),
            ("failed", "回答できませんでした", false),
            ("unknown", nil, false),
            ("reauth", nil, false),
        ]
        for c in cases {
            let (app, w) = startedApp()
            let link = try await addOperable(app, w, machineOf("A"))
            link.emit(.message(snapshot(["d1"])))
            try await waitFor { app.store.items.count == 1 }
            try await setReminder(app, w, .init(id: "A~d1", source: "A"))
            let panel = DecisionsPanelModel(app: app)
            app.setDecisionsShown(true)
            panel.open(id: "A~d1")
            let detail = try XCTUnwrap(panel.detail)
            detail.toggle(option: "o1")
            detail.answer(voiceBusy: false)
            try await waitFor { link.sent.contains { $0["type"]?.stringValue == "answer" } }
            let sequence = link.sent.first { $0["type"]?.stringValue == "answer" }?["sequence"]?.stringValue ?? ""
            var fields: [String: JSONValue] = ["sequence": .string(sequence), "status": .string(c.status)]
            if let message = c.message { fields["message"] = .string(message) }
            link.emit(.message(jmsg("answer_result", fields)))
            if c.ends {
                try await waitFor { !app.reminders.isSet(for: "A~d1") }
            } else {
                await yieldMany()
                XCTAssertTrue(app.reminders.isSet(for: "A~d1"), "\(c.status): 予約は残る")
            }
        }
    }

    /// (b) 鍵の失効の理由ごと: revoked・machineRemoved は、その PC の予約を消す。ただの鍵の理由（operateExpired）は残す
    func testCoordinatorLockReasonsEndOnlyRevokedAndMachineRemoved() async throws {
        let cases: [(reason: LockReason, ends: Bool)] = [
            (.revoked, true),
            (.machineRemoved, true),
            (.operateExpired, false),
        ]
        for c in cases {
            let (app, w) = startedApp()
            _ = try await addOperable(app, w, machineOf("A"))
            try await setReminder(app, w, .init(id: "A~d1", source: "A"))
            app.connections.lock(source: "A", reason: c.reason)
            if c.ends {
                try await waitFor { !app.reminders.isSet(for: "A~d1") }
            } else {
                await yieldMany()
                XCTAssertTrue(app.reminders.isSet(for: "A~d1"), "\(c.reason): 予約は残る")
            }
        }
    }

    /// (c) PC の登録を外す: その PC の予約だけが消える。外さない PC の予約は残る
    func testRemovingAMachineEndsOnlyItsReminder() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        _ = try await addHandshaken(app, w, machineOf("B"))
        try await setReminder(app, w, .init(id: "A~d1", source: "A"))
        try app.removeMachine(id: "B")
        await yieldMany()
        XCTAssertTrue(app.reminders.isSet(for: "A~d1"), "別の PC を外しても、A の予約は残る")
        try app.removeMachine(id: "A")
        XCTAssertFalse(app.reminders.isSet(for: "A~d1"), "外した同じ手順の中で、その PC の予約は消えている（PC の知らせを待たない）")
        try await waitFor { !app.reminders.isSet(for: "A~d1") }
    }

    /// (c) 0台になったら、対象の無い予約も消える。1台を外して0台になる時は、対象の無い予約が残らない
    func testRemovingTheLastMachineEndsTheReminderWithoutATarget() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        let snooze = Task { @MainActor in await app.reminders.snoozed() }   // 「もう10分後」の形（対象の無い予約）
        try await waitFor { w.reminders.calls.last == "prepare" }
        w.reminders.replyPrepare(0, .allowed(summaryOn: false))
        try await waitFor { w.reminders.calls.contains("add") }
        w.reminders.replyAdd(0, true)
        await snooze.value
        guard case .set(nil, _, false) = app.reminders.state else {
            return XCTFail("対象の無い予約になっていない: \(app.reminders.state)")
        }
        try app.removeMachine(id: "A")
        try await waitFor { app.reminders.state == .none }
        XCTAssertEqual(app.reminders.state, .none, "0台になったら、対象の無い予約も消える")
    }

    /// 再起動の後（モデルは予約を知らない）、最後の1台を外すと、OS に残った予約も消える。同じ OS（FakeReminders）を引き継いで AppModel だけ作り直す
    func testRestartThenRemovingTheLastMachineCancelsTheUnknownReminder() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        try await makeTargetlessReminder(app, w)
        XCTAssertTrue(w.reminders.pending, "（前提）OS に予約が残っている")
        let restarted = AppModel(w.deps())
        restarted.start()
        XCTAssertEqual(restarted.reminders.state, .none, "（前提）作り直したモデルは予約を知らない")
        XCTAssertEqual(restarted.machines.map(\.id), ["A"], "（前提）PC は残っている")
        try restarted.removeMachine(id: "A")
        XCTAssertFalse(w.reminders.pending, "最後の1台を外したら、知らない予約も OS から消える")
        _ = app
    }

    /// 再起動の後、最後でない PC を外しても、知らない予約は消さない
    func testRestartRemovingANotLastMachineKeepsTheUnknownReminder() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        _ = try await addHandshaken(app, w, machineOf("B"))
        try await makeTargetlessReminder(app, w)
        let restarted = AppModel(w.deps())
        restarted.start()
        let cancelsBefore = w.reminders.calls.filter { $0 == "cancel" }.count
        try restarted.removeMachine(id: "B")
        XCTAssertEqual(restarted.machines.map(\.id), ["A"], "（前提）B は外れた")
        XCTAssertTrue(w.reminders.pending, "最後の1台ではないので、知らない予約は残る")
        XCTAssertEqual(w.reminders.calls.filter { $0 == "cancel" }.count, cancelsBefore, "取り消しを呼ばない")
        _ = app
    }

    /// 再起動の後に新しく予約を始めると、知らない予約を OS から先に消す。B の prepare を止めた時点で、OS の予約は残っていない（呼ぶ順も見る）
    func testRestartThenStartingANewReminderClearsTheUnknownOneBeforePrepare() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        _ = try await addHandshaken(app, w, machineOf("B"))
        try await makeTargetlessReminder(app, w)
        XCTAssertTrue(w.reminders.pending, "（前提）OS に予約が残っている")
        let restarted = AppModel(w.deps())
        restarted.start()
        XCTAssertEqual(restarted.reminders.state, .none, "（前提）作り直したモデルは予約を知らない")
        let before = w.reminders.calls.count
        restarted.reminders.toggle(.init(id: "B-d1", source: "B"))
        try await waitFor { w.reminders.calls.count > before && w.reminders.calls.last == "prepare" }   // prepare で止めたまま
        XCTAssertFalse(w.reminders.pending, "prepare が止まっている間に、知らない予約は OS から消えている")
        XCTAssertEqual(Array(w.reminders.calls.suffix(2)), ["cancel", "prepare"], "呼ぶ順は、消す → prepare")
        w.reminders.replyPrepare(1, .denied)
        try await waitFor { restarted.reminders.state == .none }
        _ = app
    }

    /// 対象の無い予約（「もう10分後」の形）を、OS に足して成立させる
    private func makeTargetlessReminder(_ app: AppModel, _ w: World) async throws {
        let snooze = Task { @MainActor in await app.reminders.snoozed() }
        try await waitFor { w.reminders.calls.last == "prepare" }
        w.reminders.replyPrepare(0, .allowed(summaryOn: false))
        try await waitFor { w.reminders.calls.contains("add") }
        w.reminders.acceptAdd(0)                                  // OS が受けた（答えの前に、予約が残る）
        w.reminders.replyAdd(0, true)
        await snooze.value
    }
}
