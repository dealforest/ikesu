import XCTest
import IkesuProtocol
import IkesuCore
import IkesuLink
@testable import IkesuFeatures

// 回答の流れ（設計 7.6 の E5・E10・E12・E13・E13a・E19・E23・E27、片付けの表の回答の行）の試験。
// 道具は、このファイルの中の private（Fakes.swift・AppModelTests.swift の startedApp・addOperable・waitFor は共用）。

/// 判断待ちの一覧（snapshot）の入力。項目は id と題だけ
private func ansSnapshot(_ ids: [String]) -> JSONValue {
    jmsg("snapshot", ["decisions": .array(ids.map { .object(["id": .string($0), "title": .string("題"), "notify": .bool(true), "allow_text": .bool(true), "options": .array([.object(["id": .string("o1"), "label": .string("L1")])])]) })])
}

/// その型の送った通を、送った順に
private func ansSent(_ link: FakeLink, _ type: String) -> [JSONValue] {
    link.sent.filter { $0["type"]?.stringValue == type }
}

/// 判断待ちを、一覧の中から id で取る
@MainActor private func ansItem(_ app: AppModel, _ id: String) throws -> Decision {
    try XCTUnwrap(app.store.items.first { $0.id == id })
}

/// 画面の時計を、進められる所まで進めて、条件が合うまで待つ（起きない事の確かめではない）。作られた物が出るまで、1時間ずつ進める
@MainActor private func ansAdvanceUntil(_ w: World, _ condition: () -> Bool) async throws {
    for _ in 0..<50 {
        if condition() { return }
        w.clock.advance(by: .seconds(3600))
        await w.clock.settle()
    }
    if !condition() { throw FakeFailure() }
}

/// 切れる（E19 の入り口）。状態が切れた所まで待つ
@MainActor private func ansDrop(_ link: FakeLink, _ app: AppModel, _ id: String = "A", kind: LinkCloseKind = .timeout) async throws {
    link.finish(LinkClose(kind: kind))
    try await waitFor { app.connections.sources[id]?.auth == .disconnected }
}

/// つなぎ直す（retry の時計を進めて、新しい接続を1本待つ）。握手まで進める。認証は、止めていなければ、ここから自動で始まる
@MainActor private func ansReconnect(_ app: AppModel, _ w: World, _ id: String = "A") async throws -> FakeLink {
    let before = w.links.made.count
    try await ansAdvanceUntil(w) { w.links.made.count > before }
    let link = w.links.made[before]
    link.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
    try await waitFor { app.connections.sources[id]?.auth == .headingsOnly || app.connections.sources[id]?.auth == .awaitingOperateOK }
    return link
}

/// 認証（operate）が出たのを待って、operate_ok で操作できるまで進める
@MainActor private func ansOperateOK(_ app: AppModel, _ link: FakeLink, _ id: String = "A") async throws {
    try await waitFor { ansSent(link, "operate").count >= 1 }
    link.emit(.message(jmsg("operate_ok")))
    try await waitFor { app.connections.sources[id]?.auth == .operable }
}

/// 偽の DecisionsObserving（呼ばれた順を残す）
@MainActor private final class AnsObserverSpy: DecisionsObserving {
    var changes: [Bool] = []   // 受けた結果が answered だった時だけ true（events の見方を変えた物）
    var events: [AnswerEvent?] = []   // 呼ばれた順の、受け入れた結果（一覧が変わった時は nil）
    var panel: [Bool] = []
    func decisionsOrAnswersChanged(result: AnswerEvent?) {
        events.append(result)
        changes.append(result?.outcome == .answered)
    }
    func panelShownChanged(_ shown: Bool) { panel.append(shown) }
}

/// 画面の番号つきの screen_opened
private func ansScreenOpened(_ n: Int64 = 5) -> JSONValue {
    jmsg("screen_opened", ["screen": .int(n)])
}

/// 回答を押す（U0 の c）。送る中身が無い下書きは、PC へ送る前に止まるので、空の時だけ選択肢 o1 を入れる（中身のある下書きは変えない）
@MainActor private func ansSubmit(_ app: AppModel, _ id: String) throws -> String? {
    if app.answers.draft(for: id).isBlank { app.answers.setDraft(Draft(options: ["o1"]), for: id) }
    return app.answers.submit(decision: try ansItem(app, id))
}

/// 回答の試験の共通の始まり: A を操作できる状態にし、判断待ち A~d1 を一覧に入れる
@MainActor private func ansApp() async throws -> (AppModel, World, FakeLink) {
    let (app, w) = startedApp()
    let link = try await addOperable(app, w, machineOf("A"))
    link.emit(.message(ansSnapshot(["d1"])))
    try await waitFor { app.store.items.count == 1 }
    return (app, w, link)
}

final class AnswerFlowTests: XCTestCase {
    // MARK: A1 E5: 門が開く → 待っていた回答が1通 → 画面の開き直し

    /// 結果を待っている間に切れて、つなぎ直した後の順。門が開いてから、回答が1通だけ、そのあとに画面を開く
    @MainActor func testA1_E5_gateOpensThenHeldAnswerSentOnceThenScreenReopens() async throws {
        let (app, w, link1) = try await ansApp()
        let t = FakeTerminal(w.rec)
        app.attachTerminal(t)
        t.onSize?(80, 24)
        try await waitFor { !ansSent(link1, "screen_open").isEmpty }
        link1.emit(.message(ansScreenOpened(5)))
        try await waitFor { app.screen.screenId == 5 }
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link1, "answer").count == 1 }
        try await ansDrop(link1, app)
        XCTAssertEqual(app.answers.status(for: "A~d1"), .awaitingReconnect)

        let link2 = try await ansReconnect(app, w)
        try await ansOperateOK(app, link2)
        try await waitFor { !ansSent(link2, "screen_open").isEmpty }

        XCTAssertEqual(link2.log, ["start", "send:operate", "operable:true", "send:answer", "send:screen_open"],
                       "門が開く → 回答が1通 → 画面を開き直す、の順")
        let sent = ansSent(link2, "answer")
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?["sequence"]?.stringValue, seq)
        withExtendedLifetime(t) {}
    }

    /// 60,000 バイトを超える回答（画像つき）も、認証の後に1通だけ送り直される
    @MainActor func testA1_E5_answerOver60000BytesResentAfterAuth() async throws {
        let (app, w, link1) = try await ansApp()
        app.answers.setDraft(Draft(text: "大きい", images: [Data(repeating: 7, count: 60_000)]), for: "A~d1")
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link1, "answer").count == 1 }
        let first = try XCTUnwrap(ansSent(link1, "answer").first)
        XCTAssertGreaterThan(first.serialized().count, 60_000, "1通が 60000 バイトを超える（画像入り）")
        try await ansDrop(link1, app)

        let link2 = try await ansReconnect(app, w)
        XCTAssertEqual(ansSent(link2, "answer").count, 0, "認証の前には送らない")
        try await ansOperateOK(app, link2)
        try await waitFor { ansSent(link2, "answer").count == 1 }
        XCTAssertEqual(ansSent(link2, "answer").first?["sequence"]?.stringValue, seq)
        XCTAssertEqual(ansSent(link2, "answer").first?.serialized(), first.serialized(), "送り直した中身は、1バイトも違わない")
    }

    /// A8: 上限（renewal）で閉じた後も、つなぎ直して認証すると、1回だけ送り直す
    @MainActor func testA8_renewalClosedThenReauthResendsOnce() async throws {
        let (app, w, link1) = try await ansApp()
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link1, "answer").count == 1 }
        try await ansDrop(link1, app, kind: .renewal)
        XCTAssertEqual(app.answers.status(for: "A~d1"), .awaitingReconnect)

        let link2 = try await ansReconnect(app, w)
        try await ansOperateOK(app, link2)
        try await waitFor { ansSent(link2, "answer").count == 1 }
        XCTAssertEqual(ansSent(link2, "answer").first?["sequence"]?.stringValue, seq)
    }

    // MARK: A2 E10: operate required（結果待ち・確認待ち）

    /// 結果待ちの回答から始める: 送信待ち・下書きが無くなり、鍵がかかり、帯が出る。一時の知らせは出ない
    @MainActor func testA2_E10_resultWaitingAnswerEndsLockedWithBannerNoToast() async throws {
        let (app, w, link) = try await ansApp()
        app.answers.setDraft(Draft(text: "下書き"), for: "A~d1")
        _ = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }

        link.emit(.message(jmsg("error", ["message": .string("operate required"), "sequence": .string(try XCTUnwrap(ansSent(link, "answer").first?["sequence"]?.stringValue))])))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertEqual(app.answers.pendingCount, 0)
        XCTAssertEqual(app.answers.draft(for: "A~d1"), Draft(), "下書きが残らない")
        XCTAssertEqual(app.ui.banner?.text, "顔・指紋で開いた時間が切れました。開き直してから、もう一度回答してください")
        XCTAssertEqual(app.ui.banner?.kind, .auth)
        XCTAssertEqual(app.ui.banner?.source, "A")
        XCTAssertNil(app.ui.toast, "一時の知らせは出ない")
        _ = w
    }

    /// 確認待ち（unknown）から始めると、送信待ちは unknown のまま残り、鍵・下書き・帯は同じ
    @MainActor func testA2_E10_unknownAnswerStaysUnknownAfterOperateRequired() async throws {
        let (app, _, link) = try await ansApp()
        app.answers.setDraft(Draft(text: "下書き"), for: "A~d1")
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown")])))
        try await waitFor { app.answers.status(for: "A~d1") == .unknown(sequence: seq) }

        link.emit(.message(jmsg("error", ["message": .string("operate required"), "sequence": .string(seq)])))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertEqual(app.answers.status(for: "A~d1"), .unknown(sequence: seq), "unknown のまま残る")
        XCTAssertEqual(app.answers.pendingCount, 1)
        XCTAssertEqual(app.answers.draft(for: "A~d1"), Draft(), "下書きは、鍵の片付けで消える")
        XCTAssertEqual(app.ui.banner?.kind, .auth)
    }

    // MARK: A3 E12: operate rejected

    /// 送信待ちがある時の帯（全文・種類）。送信待ちは 0 になり、その後のつなぎ直しでは認証しない
    @MainActor func testA3_E12_bannerFullTextWithPendingAndPendingZero() async throws {
        let (app, w, link) = try await ansApp()
        _ = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(jmsg("error", ["message": .string("operate rejected")])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.text, "この PC に登録された鍵と合いません。PC に登録し直してください。送信中だった回答は、PC に届いたか分かりません")
        XCTAssertEqual(app.ui.banner?.kind, .auth)
        XCTAssertEqual(app.ui.banner?.source, "A")
        XCTAssertEqual(app.answers.pendingCount, 0)
        XCTAssertEqual(app.connections.sources["A"]?.autoUnlockSuppressed, true)
        _ = w
    }

    /// 送信待ちが無い時の帯は、1つ目の文だけ（最後に「。」は付けない）
    @MainActor func testA3_E12_bannerShortTextWithoutPending() async throws {
        let (app, _, link) = try await ansApp()
        link.emit(.message(jmsg("error", ["message": .string("operate rejected")])))
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.text, "この PC に登録された鍵と合いません。PC に登録し直してください")
        XCTAssertEqual(app.ui.banner?.kind, .auth)
    }

    /// つなぎ直して握手が終わっても、認証は増えない（止めた PC）。unlockTapped() で1回だけ出る
    @MainActor func testA3_E12_reconnectDoesNotSignButUnlockTappedSignsOnce() async throws {
        let (app, w, link) = try await ansApp()
        link.emit(.message(jmsg("error", ["message": .string("operate rejected")])))
        try await waitFor { app.connections.sources["A"]?.autoUnlockSuppressed == true }
        try await ansDrop(link, app)

        let link2 = try await ansReconnect(app, w)
        await w.clock.settle()
        XCTAssertEqual(w.key.signing.calls, 1, "つなぎ直しでは、署名は増えない（最初の1回だけ）")
        XCTAssertEqual(ansSent(link2, "operate").count, 0)

        let before = w.key.signing.calls
        app.unlockTapped()
        try await waitFor { w.key.signing.calls == before + 1 }
        XCTAssertEqual(w.key.signing.calls, before + 1, "unlockTapped() で1回")
        try await waitFor { ansSent(link2, "operate").count == 1 }
    }

    // MARK: A4 E13: 回答の結果の知らせ

    /// answered → 「回答しました」、送信待ちは 0
    @MainActor func testA4_answeredToastExact() async throws {
        let (app, _, link) = try await ansApp()
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("answered")])))
        try await waitFor { app.ui.toast == "回答しました" }
        XCTAssertEqual(app.answers.pendingCount, 0)
        XCTAssertEqual(app.answers.status(for: "A~d1"), .answered)
    }

    /// answered_elsewhere → 「ほかの窓口で回答されました」
    @MainActor func testA4_answeredElsewhereToastExact() async throws {
        let (app, _, link) = try await ansApp()
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("answered_elsewhere")])))
        try await waitFor { app.ui.toast == "ほかの窓口で回答されました" }
    }

    /// sequence 付きの error（message あり）→ その文。message が無ければ「回答できませんでした」
    @MainActor func testA4_seqErrorWithMessageShowsItsText() async throws {
        let (app, _, link) = try await ansApp()
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(jmsg("error", ["message": .string("boom"), "sequence": .string(seq)])))
        try await waitFor { app.ui.toast == "boom" }
        XCTAssertEqual(app.answers.pendingCount, 0)
    }

    @MainActor func testA4_seqErrorWithoutMessageShowsDefaultText() async throws {
        let (app, _, link) = try await ansApp()
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(jmsg("error", ["message": .string(""), "sequence": .string(seq)])))
        try await waitFor { app.ui.toast == "回答できませんでした" }
    }

    /// 合わない sequence の結果は、何も変えない（知らせも送信待ちも）
    @MainActor func testA4_mismatchedSequenceChangesNothing() async throws {
        let (app, _, link) = try await ansApp()
        _ = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string("no-such"), "status": .string("answered")])))
        await w_settle()
        XCTAssertNil(app.ui.toast)
        XCTAssertEqual(app.answers.pendingCount, 1)
    }

    /// 同じ PC でも、別の PC（B）の同じ sequence の結果は受け入れない
    @MainActor func testA4_otherPCSameSequenceIgnored() async throws {
        let (app, w, linkA) = try await ansApp()
        let linkB = try await addOperable(app, w, machineOf("B"))
        linkB.emit(.message(ansSnapshot(["d1"])))
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(linkA, "answer").count == 1 }
        linkB.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("answered")])))
        await w_settle()
        XCTAssertNil(app.ui.toast)
        XCTAssertEqual(app.answers.pendingCount, 1, "A の送信待ちは残る")
    }

    /// 同じ結果を2回受けても、知らせは1回。2回目で3秒を数え直さない（1回目の3秒の後に消える）
    @MainActor func testA4_sameResultTwiceToastOnceNotRestarted() async throws {
        let (app, w, link) = try await ansApp()
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("answered")])))
        try await waitFor { app.ui.toast == "回答しました" }
        w.clock.advance(by: .milliseconds(500))
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("answered")])))
        await w_settle()
        w.clock.advance(by: .milliseconds(2500))
        try await waitFor { app.ui.toast == nil }
    }

    // MARK: A5 reauth

    /// 再承認: 知らせは1回・自動では送り直さない・下書きは残る。一覧から消えたら下書きも消える
    @MainActor func testA5_reauthToastNoResendDraftKeptThenRemovedWithList() async throws {
        let (app, _, link) = try await ansApp()
        app.answers.setDraft(Draft(text: "下書き"), for: "A~d1")
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("reauth"), "message": .string("SSH の再承認が必要です")])))
        try await waitFor { app.ui.toast == "SSH の再承認が必要です" }
        await w_settle()
        XCTAssertEqual(ansSent(link, "answer").count, 1, "自動では送り直さない")
        XCTAssertEqual(app.answers.pendingCount, 0)
        XCTAssertEqual(app.answers.draft(for: "A~d1").text, "下書き", "下書きは残る")

        link.emit(.message(ansSnapshot([])))
        try await waitFor { app.store.items.isEmpty }
        XCTAssertEqual(app.answers.draft(for: "A~d1"), Draft(), "一覧から消えたら下書きも消える")
    }

    // MARK: A6 一覧と回答の、どちらが変わっても同じ2つ（E13a）

    /// 偽の DecisionsObserving の呼ばれ方: snapshot → false 1回、answered → 知らせの後に true 1回、合わない結果 → 0回
    @MainActor func testA6_observerSnapshotFalseOnceThenAnsweredTrueOnceAfterToast() async throws {
        let (app, _, link) = try await ansApp()
        let spy = AnsObserverSpy()
        app.register(decisions: spy)
        link.emit(.message(ansSnapshot(["d1"])))
        try await waitFor { spy.changes.count == 1 }
        XCTAssertEqual(spy.changes, [false])
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string("zz"), "status": .string("answered")])))
        await w_settle()
        XCTAssertEqual(spy.changes, [false], "合わない結果では呼ばれない")
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("answered")])))
        try await waitFor { spy.changes.count == 2 }
        XCTAssertEqual(spy.changes, [false, true])
        XCTAssertEqual(app.ui.toast, "回答しました", "知らせが入った後に呼ばれる")
    }

    /// 観察者に渡る通知の中身（U0 の b）: 一覧が変わった時は nil。受け入れた結果は、表示用の id（PC~id）と、その結果。2台の PC のうち B の結果には B の id が付く。合わない結果・2回目の結果では呼ばれない
    @MainActor func testU0b_observerGetsDisplayIdAndOutcomeOfEachAcceptedResult() async throws {
        let (app, w, linkA) = try await ansApp()
        let linkB = try await addOperable(app, w, machineOf("B"))
        let spy = AnsObserverSpy()
        app.register(decisions: spy)
        linkB.emit(.message(ansSnapshot(["e1"])))
        try await waitFor { spy.events.count == 1 }
        XCTAssertEqual(spy.events, [nil], "一覧が変わった時は nil")

        let seqA = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(linkA, "answer").count == 1 }
        linkA.emit(.message(jmsg("error", ["message": .string("boom"), "sequence": .string(seqA)])))
        try await waitFor { spy.events.count == 2 }
        XCTAssertEqual(spy.events[1], AnswerEvent(decisionId: "A~d1", outcome: .failed("boom")), "失敗も、その id と結果で1回")

        let seqB = try XCTUnwrap(ansSubmit(app, "B~e1"))
        try await waitFor { ansSent(linkB, "answer").count == 1 }
        linkB.emit(.message(jmsg("answer_result", ["sequence": .string("zz"), "status": .string("answered")])))
        await w_settle()
        XCTAssertEqual(spy.events.count, 2, "合わない結果では呼ばれない")
        linkB.emit(.message(jmsg("answer_result", ["sequence": .string(seqB), "status": .string("answered")])))
        try await waitFor { spy.events.count == 3 }
        XCTAssertEqual(spy.events[2], AnswerEvent(decisionId: "B~e1", outcome: .answered), "2台目の PC の結果は、その PC の id")
        linkB.emit(.message(jmsg("answer_result", ["sequence": .string(seqB), "status": .string("answered")])))
        await w_settle()
        XCTAssertEqual(spy.events.count, 3, "同じ結果の2回目では呼ばれない")
        XCTAssertEqual(spy.changes, [false, false, true])
    }

    /// U0 の b の表: 受け入れた、ほかの結果（unknown・reauth・answered_elsewhere・cancelled・expired）も、表示用の id と結果のまま、1件ずつ渡る
    @MainActor func testU0b_otherAcceptedOutcomesPassTheirIdAndOutcome() async throws {
        let (app, _, link) = try await ansApp()
        link.emit(.message(ansSnapshot(["d1", "d2", "d3", "d4", "d5", "d6"])))
        try await waitFor { app.store.items.count == 6 }
        let spy = AnsObserverSpy()
        app.register(decisions: spy)
        let cases: [(id: String, status: String, message: String?, outcome: AnswerOutcome)] = [
            ("d2", "unknown", "届いたか確認できません", .unknown("届いたか確認できません")),
            ("d3", "reauth", "PC固有の再承認文", .reauth("PC固有の再承認文")),
            ("d4", "answered_elsewhere", nil, .answeredElsewhere),
            ("d5", "cancelled", nil, .cancelled),
            ("d6", "expired", nil, .expired),
        ]
        for (n, c) in cases.enumerated() {
            let seq = try XCTUnwrap(ansSubmit(app, "A~\(c.id)"))
            try await waitFor { ansSent(link, "answer").count == n + 1 }
            var extra: [String: JSONValue] = ["sequence": .string(seq), "status": .string(c.status)]
            if let m = c.message { extra["message"] = .string(m) }
            link.emit(.message(jmsg("answer_result", extra)))
            try await waitFor { spy.events.count == n + 1 }
            XCTAssertEqual(spy.events[n], AnswerEvent(decisionId: "A~\(c.id)", outcome: c.outcome), c.status)
        }
        XCTAssertEqual(spy.events.count, cases.count, "受け入れた結果の数だけ、1回ずつ")
    }

    /// 操作の期限切れ（sequence 付きの error・operate required）は、Coordinator が結果として受け入れない。観察者へは何も渡さない（一覧の変化も無い）
    @MainActor func testU0b_operateRequiredErrorNotifiesNoResult() async throws {
        let (app, _, link) = try await ansApp()
        let spy = AnsObserverSpy()
        app.register(decisions: spy)
        app.answers.setDraft(Draft(options: ["o1"]), for: "A~d1")
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        let before = spy.events.count
        link.emit(.message(jmsg("error", ["message": .string("operate required"), "sequence": .string(seq)])))
        try await waitFor { app.connections.sources["A"]?.auth != .operable }
        await w_settle()
        XCTAssertEqual(spy.events.count, before, "operate required では、結果の通知が増えない")
    }

    /// 失敗（sequence 付きの error）の結果も、観察者には answered: false で1回（answered は「回答しました」の時だけ true）
    @MainActor func testA6_failedResultObserverGetsFalseOnce() async throws {
        let (app, _, link) = try await ansApp()
        let spy = AnsObserverSpy()
        app.register(decisions: spy)
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(jmsg("error", ["message": .string("boom"), "sequence": .string(seq)])))
        try await waitFor { spy.changes.count == 1 }
        XCTAssertEqual(spy.changes, [false])
        XCTAssertEqual(app.ui.toast, "boom")
    }

    /// unknown → 一覧から消える: 最初は PC の文、一覧から消えると「判断待ちは終わりました」だけ
    @MainActor func testA6_unknownThenRemovedFromListShowsEndedText() async throws {
        let (app, w, link) = try await ansApp()
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown"), "message": .string("届いたか確認できません")])))
        try await waitFor { app.ui.toast == "届いたか確認できません" }
        w.clock.advance(by: .seconds(3))
        try await waitFor { app.ui.toast == nil }

        link.emit(.message(ansSnapshot([])))
        try await waitFor { app.ui.toast == "判断待ちは終わりました。この端末の回答が使われたかは、PC で確かめてください" }
        XCTAssertEqual(app.answers.pendingCount, 0)
    }

    /// 送信中に一覧から消えて、あとから unknown の結果が来ても、「判断待ちは終わりました」だけ（PC の文は出ない）
    @MainActor func testA6_removedFromListThenUnknownShowsOnlyEndedText() async throws {
        let (app, _, link) = try await ansApp()
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(ansSnapshot([])))
        try await waitFor { app.store.items.isEmpty }
        XCTAssertEqual(app.answers.pendingCount, 1, "送信待ちは残る")
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown"), "message": .string("PC の文")])))
        try await waitFor { app.ui.toast == "判断待ちは終わりました。この端末の回答が使われたかは、PC で確かめてください" }
        XCTAssertEqual(app.answers.pendingCount, 0)
    }

    /// 送信中に一覧から消えて、あとから失敗の結果が来たら、失敗の文を出し、下書きと状態は残さない。一覧に残っているほかの判断待ちの下書きには触らない
    @MainActor func testA6_removedFromListThenFailedClearsOnlyThatDecision() async throws {
        let (app, _, link) = try await ansApp()
        link.emit(.message(ansSnapshot(["d1", "d2"])))
        try await waitFor { app.store.items.count == 2 }
        app.answers.setDraft(Draft(text: "送る"), for: "A~d1")
        app.answers.setDraft(Draft(text: "ほか"), for: "A~d2")
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(ansSnapshot(["d2"])))
        try await waitFor { app.store.ids == ["A~d2"] }
        XCTAssertEqual(app.answers.draft(for: "A~d1").text, "送る", "結果を待つ間は残る")
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("failed"), "message": .string("だめ")])))
        try await waitFor { app.ui.toast == "だめ" }
        XCTAssertEqual(app.answers.status(for: "A~d1"), .idle)
        XCTAssertEqual(app.answers.draft(for: "A~d1"), Draft())
        XCTAssertEqual(app.answers.draft(for: "A~d2").text, "ほか")
    }

    /// 一覧に残っている unknown は解かない（一覧を受けても、残っている限り送信待ちは残る）
    @MainActor func testA6_unknownStillListedIsNotResolved() async throws {
        let (app, _, link) = try await ansApp()
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown")])))
        try await waitFor { app.answers.status(for: "A~d1") == .unknown(sequence: seq) }
        link.emit(.message(ansSnapshot(["d1"])))
        await w_settle()
        XCTAssertEqual(app.answers.status(for: "A~d1"), .unknown(sequence: seq))
        XCTAssertEqual(app.answers.pendingCount, 1)
    }

    /// 送っていない下書きのある判断待ちが一覧から消えると、下書きが消える（知らせは出ない）
    @MainActor func testA6_draftOfRemovedDecisionCleared() async throws {
        let (app, _, link) = try await ansApp()
        app.answers.setDraft(Draft(text: "書きかけ"), for: "A~d1")
        link.emit(.message(ansSnapshot([])))
        try await waitFor { app.store.items.isEmpty }
        XCTAssertEqual(app.answers.draft(for: "A~d1"), Draft())
        XCTAssertNil(app.ui.toast)
    }

    /// 解けた unknown は、retryUnknown → answered で、知らせは「回答しました」
    @MainActor func testA6_retryUnknownThenAnsweredToast() async throws {
        let (app, w, link) = try await ansApp()
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown")])))
        try await waitFor { app.answers.status(for: "A~d1") == .unknown(sequence: seq) }
        w.clock.advance(by: .milliseconds(1500))   // 前の知らせ（確認の文）の1秒の窓を過ぎてから、次を見る
        await w.clock.settle()
        XCTAssertTrue(app.answers.retryUnknown(sequence: seq))
        XCTAssertEqual(ansSent(link, "answer").count, 2, "保存状態の確認で、1通送り直す")
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("answered")])))
        try await waitFor { app.ui.toast == "回答しました" }
        XCTAssertEqual(app.answers.status(for: "A~d1"), .answered)
    }

    /// 確認待ちの間に同じ sequence の結果が来ても、受け入れない（知らせは1回だけ、3秒を数え直さない）
    @MainActor func testA6_unknownDuplicateToastOnceNotRestarted() async throws {
        let (app, w, link) = try await ansApp()
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown"), "message": .string("確認")])))
        try await waitFor { app.ui.toast == "確認" }
        w.clock.advance(by: .milliseconds(2500))
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown"), "message": .string("確認")])))
        await w_settle()
        w.clock.advance(by: .milliseconds(500))
        try await waitFor { app.ui.toast == nil }
    }

    /// notice だけでは解かない（その世代で snapshot をまだ受けていない）。認証の後の snapshot（x が無い）で解く
    @MainActor func testA6_noticeAloneDoesNotResolveUnknownUntilSnapshot() async throws {
        let (app, w, link1) = try await ansApp()
        app.answers.setDraft(Draft(text: "残す"), for: "A~d1")
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link1, "answer").count == 1 }
        link1.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown")])))
        try await waitFor { app.answers.status(for: "A~d1") == .unknown(sequence: seq) }
        try await ansDrop(link1, app)

        let link2 = try await ansReconnect(app, w)
        link2.emit(.message(jmsg("notice", ["decisions": .array([])])))
        await w_settle()
        XCTAssertEqual(app.answers.status(for: "A~d1"), .unknown(sequence: seq), "notice だけでは解かない")
        XCTAssertEqual(app.answers.pendingCount, 1)
        XCTAssertEqual(app.answers.draft(for: "A~d1").text, "残す", "notice では下書きを消さない")
        try await ansOperateOK(app, link2)
        link2.emit(.message(ansSnapshot([])))
        try await waitFor { app.answers.pendingCount == 0 }
        XCTAssertEqual(app.ui.toast, "判断待ちは終わりました。この端末の回答が使われたかは、PC で確かめてください")
    }

    // MARK: A7 再接続待ちの間の結果も受け入れる

    /// 回答を送る → operate_expired → 同じ sequence の answered → 認証 → 送り直さない（合計1通）
    @MainActor func testA7_resultDuringReconnectAcceptedNotResent() async throws {
        let (app, w, link1) = try await ansApp()
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link1, "answer").count == 1 }
        try await ansDrop(link1, app)
        let link2 = try await ansReconnect(app, w)
        link2.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("answered")])))
        try await waitFor { app.answers.pendingCount == 0 }
        try await ansOperateOK(app, link2)
        await w_settle()
        XCTAssertEqual(ansSent(link2, "answer").count, 0, "受けた結果の回答は、送り直さない")
    }

    // MARK: A9 裏へ回って戻る

    /// 裏へ回って前面へ戻り、認証が通ると、同じ回答がちょうど1通送り直される
    @MainActor func testA9_backgroundAndReturnResendsSameAnswerExactlyOnce() async throws {
        let (app, w, link1) = try await ansApp()
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link1, "answer").count == 1 }
        let before = w.links.made.count
        await app.scenePhaseChanged(.background)
        await app.scenePhaseChanged(.active)
        try await waitFor { w.links.made.count > before }
        let link2 = w.links.made[before]
        link2.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await ansOperateOK(app, link2)
        try await waitFor { ansSent(link2, "answer").count == 1 }
        await w_settle()
        XCTAssertEqual(ansSent(link2, "answer").count, 1)
        XCTAssertEqual(ansSent(link2, "answer").first?["sequence"]?.stringValue, seq)
    }

    /// 送信中に一覧から消えて切れ、つなぎ直した後、新しい一覧より先に「失敗」が来た: 下書きの整理は、今の接続の一覧を受けてから（前の接続の一覧では決めない）
    @MainActor func testA9_failedBeforeTheNewListIsTidiedOnlyAfterTheList() async throws {
        let (app, w, link1) = try await ansApp()
        app.answers.setDraft(Draft(text: "書いた文"), for: "A~d1")
        let seq = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link1, "answer").count == 1 }
        link1.emit(.message(ansSnapshot(["d2"])))
        try await waitFor { app.store.ids == ["A~d2"] }
        try await ansDrop(link1, app)
        let link2 = try await ansReconnect(app, w)
        try await ansOperateOK(app, link2)
        try await waitFor { ansSent(link2, "answer").count == 1 }
        link2.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("failed"), "message": .string("だめ")])))
        try await waitFor { app.ui.toast == "だめ" }
        XCTAssertEqual(app.answers.draft(for: "A~d1").text, "書いた文")
        link2.emit(.message(ansSnapshot(["d2"])))
        try await waitFor { app.answers.draft(for: "A~d1") == Draft() }
        XCTAssertEqual(app.answers.status(for: "A~d1"), .idle)
    }

    // MARK: A10 E19 切れた時の知らせ（回答の送信待ちの有無）

    /// 送信中に切れる → 知らせの全文
    @MainActor func testA10_E19_transportLostWithPendingToastExact() async throws {
        let (app, _, link) = try await ansApp()
        _ = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        try await ansDrop(link, app)
        XCTAssertEqual(app.ui.toast, "接続が切れました。つながって認証すると、回答を送り直します")
        XCTAssertEqual(app.answers.status(for: "A~d1"), .awaitingReconnect)
    }

    /// 送信待ちが無い → 知らせは出ない
    @MainActor func testA10_E19_transportLostWithoutPendingNoToast() async throws {
        let (app, _, link) = try await ansApp()
        try await ansDrop(link, app)
        await w_settle()
        XCTAssertNil(app.ui.toast)
    }

    // MARK: A11 E27: 接続を作れなかった（送信待ちの片付け）

    /// 送った時の中身も残らない・送信待ちは 0・帯の全文・ほかの PC の分は残る・直してつないでも回答は 0 通・2回目は帯を出し直さない
    @MainActor func testA11_E27_discardsOnlyThatPCBannerExactAndNoResendAfterRepair() async throws {
        let (app, w, linkA) = try await ansApp()
        let linkB = try await addOperable(app, w, machineOf("B"))
        linkB.emit(.message(ansSnapshot(["d2"])))
        try await waitFor { app.store.items.count == 2 }
        _ = try XCTUnwrap(ansSubmit(app, "A~d1"))
        _ = try XCTUnwrap(ansSubmit(app, "B~d2"))
        try await waitFor { ansSent(linkA, "answer").count == 1 && ansSent(linkB, "answer").count == 1 }

        w.links.makeError = FakeFailure()
        try await ansDrop(linkA, app)
        try await waitFor { app.answers.status(for: "A~d1") == .awaitingReconnect }
        try await ansAdvanceUntil(w) { app.ui.banner != nil }

        XCTAssertEqual(app.ui.banner?.text, "送信中だった回答が PC に届いたか分かりません。PC で確かめてください")
        XCTAssertEqual(app.ui.banner?.kind, .answer)
        XCTAssertEqual(app.answers.pendingCount, 1, "ほかの PC（B）の送信待ちは残る")
        XCTAssertEqual(app.answers.status(for: "B~d2"), .sending)
        XCTAssertEqual(app.answers.draft(for: "A~d1"), Draft())

        w.links.makeError = nil
        app.connections.connectDisconnected()   // 回線が戻った: 準備できなかった PC を、ここでもう一度つなぐ
        let linkA2 = w.links.made[w.links.made.count - 1]
        linkA2.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly || app.connections.sources["A"]?.auth == .awaitingOperateOK }
        try await ansOperateOK(app, linkA2)
        await w_settle()
        XCTAssertEqual(ansSent(linkA2, "answer").count, 0, "直してつないでも、回答は送り直さない")

        // 2回目の E27（送信待ちが無い）は、帯を出し直さない
        app.dismissBanner()
        w.links.makeError = FakeFailure()
        try await ansDrop(linkA2, app)
        try await ansAdvanceUntil(w) { app.connections.sources["A"]?.lastClose == .setupFailed }
        await w_settle()
        XCTAssertNil(app.ui.banner, "送信待ちが無い時は、帯を出さない")
    }

    // MARK: A12 取り消し・PC を消した時

    /// 取り消し: 送信待ちは 0、帯（片付けの後に出る）
    @MainActor func testA12_revokedDiscardsAllAndAnswerBanner() async throws {
        let (app, _, link) = try await ansApp()
        _ = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        try await ansDrop(link, app, kind: .revoked)
        try await waitFor { app.ui.banner != nil }
        XCTAssertEqual(app.ui.banner?.text, "送信中だった回答が PC に届いたか分かりません。PC で確かめてください")
        XCTAssertEqual(app.ui.banner?.kind, .answer)
        XCTAssertNil(app.ui.banner?.source)
        XCTAssertEqual(app.answers.pendingCount, 0)
    }

    /// PC を消した: 送信待ちは 0。消えた PC の古い帯は消え、回答の帯が残る（隠れない）
    @MainActor func testA12_removeMachineDiscardsAndAnswerBannerNotHidden() async throws {
        let (app, _, link) = try await ansApp()
        _ = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        app.showBanner("PC 側: 古い", source: "A", kind: .auth)
        try app.removeMachine(id: "A")
        XCTAssertEqual(app.answers.pendingCount, 0)
        XCTAssertEqual(app.ui.banner?.text, "送信中だった回答が PC に届いたか分かりません。PC で確かめてください")
        XCTAssertEqual(app.ui.banner?.kind, .answer)
    }

    // MARK: 回答のバーの要約（送る中身と同じ値から作る）

    /// 選択肢つきの判断待ちの1件（id d1。選択肢は、id とラベルの組）
    private func ansDetailItem(options: [(id: String, label: String)], allowText: Bool = true, multi: Bool = false, locked: Bool = false) -> JSONValue {
        .object([
            "id": .string("d1"), "title": .string("題"), "notify": .bool(true),
            "options": .array(options.map { .object(["id": .string($0.id), "label": .string($0.label)]) }),
            "allow_text": .bool(allowText), "multi_select": .bool(multi), "media_items": .array([]),
            "location": .string("場所"), "kind": .string("agent_prompt"), "locked": .bool(locked),
        ])
    }

    /// 判断待ちを一覧に入れ、その詳細を開く（PC A は操作できる）
    @MainActor private func ansDetail(_ items: [JSONValue]) async throws -> (AppModel, FakeLink, DecisionDetailModel) {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        link.emit(.message(jmsg("snapshot", ["decisions": .array(items)])))
        try await waitFor { app.store.items.count == 1 }
        let panel = DecisionsPanelModel(app: app)
        app.setDecisionsShown(true)
        panel.open(id: "A~d1")
        return (app, link, try XCTUnwrap(panel.detail))
    }

    /// 下書きのコメント・写真を、詳細から変える
    @MainActor private func ansSetDraft(_ detail: DecisionDetailModel, text: String? = nil, images: Int? = nil) {
        var d = detail.draft
        if let text { d.text = text }
        if let images {
            d = Draft(options: d.options, text: d.text, images: (0..<images).map { Data([UInt8($0)]) }, groupChoice: d.groupChoice)
        }
        detail.draft = d
    }

    /// 選んだ内容が、下書きに変わるたびに出る
    @MainActor func testAnswerSummaryFollowsDraft() async throws {
        let (_, _, detail) = try await ansDetail([ansDetailItem(options: [("o1", "承認"), ("o2", "却下")])])
        XCTAssertEqual(detail.answerSummary, "まだ選んでいません")
        detail.toggle(option: "o1")
        XCTAssertEqual(detail.answerSummary, "選択: 承認")
        ansSetDraft(detail, text: "理由")
        XCTAssertEqual(detail.answerSummary, "選択: 承認 ・ コメントあり")
        ansSetDraft(detail, images: 2)
        XCTAssertEqual(detail.answerSummary, "選択: 承認 ・ コメントあり ・ 写真2枚")
    }

    /// 鍵がかかっている間は、要約を出さない
    @MainActor func testAnswerSummaryIsNilWhileLocked() async throws {
        let (_, _, detail) = try await ansDetail([ansDetailItem(options: [("o1", "承認")], locked: true)])
        XCTAssertTrue(detail.locked)
        XCTAssertNil(detail.answerSummary)
    }

    /// 送信中・確認待ちでは出さず、確認待ちのまま鍵をかけて開き直しても出さない。失敗（.failed）では出る
    @MainActor func testAnswerSummaryIsShownOnlyWhenIdleOrFailed() async throws {
        let (app, link, detail) = try await ansDetail([ansDetailItem(options: [("o1", "承認")])])
        detail.toggle(option: "o1")
        ansSetDraft(detail, text: "理由", images: 1)
        XCTAssertEqual(detail.answerSummary, "選択: 承認 ・ コメントあり ・ 写真1枚")

        detail.answer(voiceBusy: false)
        try await waitFor { ansSent(link, "answer").count == 1 }
        XCTAssertEqual(detail.status, .sending)
        XCTAssertNil(detail.answerSummary)

        let seq = try XCTUnwrap(ansSent(link, "answer").first?.string("sequence"))
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown")])))
        try await waitFor { app.answers.status(for: "A~d1") == .unknown(sequence: seq) }
        XCTAssertNil(detail.answerSummary)

        link.emit(.message(jmsg("snapshot", ["decisions": .array([ansDetailItem(options: [("o1", "承認")], locked: true)])])))
        try await waitFor { detail.locked }
        link.emit(.message(jmsg("snapshot", ["decisions": .array([ansDetailItem(options: [("o1", "承認")])])])))
        try await waitFor { !detail.locked }
        XCTAssertNil(detail.answerSummary, "確認待ちは、鍵を挟んでも出さない")
    }

    /// 確認待ち（unknown）の後に、認証が切れ（operate_expired）、認証し直して（operate_ok）、本文付きの snapshot が戻ってから詳細を開き直すと、
    /// 確認待ちのまま（同じ sequence）・鍵はかからず・要約は出ず・「保存状態を確認」が押せる（DESIGN.md の「回答の状態ごとの操作」の表の unknown の行）。
    /// 施錠の間は、前の詳細と下書きが消えている（開き直した見出しだけの詳細は、下書きが空で、押せない）
    @MainActor func testAnswerSummaryStaysHiddenAfterUnknownThenExpiredThenReauth() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        link.emit(.message(jmsg("snapshot", ["decisions": .array([ansDetailItem(options: [("o1", "承認")])])])))
        try await waitFor { app.store.items.count == 1 }
        let panel = DecisionsPanelModel(app: app)
        app.setDecisionsShown(true)
        panel.open(id: "A~d1")
        let detail = try XCTUnwrap(panel.detail)
        detail.toggle(option: "o1")
        ansSetDraft(detail, text: "理由")
        detail.answer(voiceBusy: false)
        try await waitFor { ansSent(link, "answer").count == 1 }
        let seq = try XCTUnwrap(ansSent(link, "answer").first?.string("sequence"))
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown")])))
        try await waitFor { app.answers.status(for: "A~d1") == .unknown(sequence: seq) }
        XCTAssertNil(detail.answerSummary, "対照: 確認待ちの間は出ない")

        link.emit(.message(jmsg("operate_expired")))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertFalse(panel.detail === detail, "施錠で、前の詳細は閉じている（前の詳細の下書きを、もう使わない）")
        panel.open(id: "A~d1")
        let locked = try XCTUnwrap(panel.detail)
        XCTAssertTrue(locked.locked, "対照: 鍵の間は見出しだけ")
        XCTAssertEqual(locked.draft.text, "", "施錠で、下書きは消えている")
        XCTAssertFalse(locked.canAnswer, "鍵の間は、回答を押せない")

        let signed = w.key.signing.calls
        let operates = ansSent(link, "operate").count
        app.unlockTapped()
        // 認証し直す前の operate が1つ増え、待っている（awaitingOperateOK）になってから、operate_ok を返す
        try await waitFor { w.key.signing.calls == signed + 1 && ansSent(link, "operate").count == operates + 1
            && app.connections.sources["A"]?.auth == .awaitingOperateOK }
        link.emit(.message(jmsg("operate_ok")))
        try await waitFor { app.connections.sources["A"]?.auth == .operable }
        // operate_ok の後は、本文が戻る（snapshot）まで見出しだけ。戻ってから開き直す
        link.emit(.message(jmsg("snapshot", ["decisions": .array([ansDetailItem(options: [("o1", "承認")])])])))
        try await waitFor { !locked.locked }
        // 同じ id の open は何もしないので、一度閉じてから開き直す（別の詳細の実体になる）
        panel.closeDetail()
        panel.open(id: "A~d1")
        let reopened = try XCTUnwrap(panel.detail)
        XCTAssertFalse(reopened === locked, "閉じてから開き直したので、別の詳細（別の実体）")
        XCTAssertFalse(reopened.locked, "本文が戻ったので、鍵はかからない")
        XCTAssertEqual(reopened.status, .unknown(sequence: seq), "確認待ちのまま（同じ sequence）")
        XCTAssertNil(reopened.answerSummary, "確認待ちの要約は出ない")
        XCTAssertTrue(reopened.canAnswer, "確認待ちは、本文が戻れば「保存状態を確認」を押せる（操作できるとき）")
    }

    /// 読み上げの焦点を見出しへ移すかは、扱った鍵の状態との違いで決まる。初回は true。2回目からは、違い・かつ狭い幅の時だけ。
    /// 広い幅で変わった分も扱ったものとして覚える（後で狭い幅へ替えても、読み直さない）
    @MainActor func testHeadingFocusFollowsLastHandledLockState() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        link.emit(.message(jmsg("snapshot", ["decisions": .array([ansDetailItem(options: [("o1", "承認")])])])))
        try await waitFor { app.store.items.count == 1 }
        let panel = DecisionsPanelModel(app: app)
        app.setDecisionsShown(true)
        panel.open(id: "A~d1")
        let detail = try XCTUnwrap(panel.detail)
        XCTAssertTrue(detail.headingFocusRequest(locked: false, compactWidth: false), "初めて呼ばれた時は、広い幅でも true")
        XCTAssertFalse(detail.headingFocusRequest(locked: false, compactWidth: true), "同じ状態のまま狭い幅へ替えても、false")
        XCTAssertFalse(detail.headingFocusRequest(locked: true, compactWidth: false), "広い幅で鍵が変わった時は false")
        XCTAssertFalse(detail.headingFocusRequest(locked: true, compactWidth: true), "広い幅で変わった分は扱ったので、狭い幅へ替えても読み直さない")
        XCTAssertTrue(detail.headingFocusRequest(locked: false, compactWidth: true), "狭い幅で鍵が変わった時は true")
        XCTAssertFalse(detail.headingFocusRequest(locked: false, compactWidth: true), "変わらなければ、狭い幅でも false")
        XCTAssertTrue(detail.headingFocusRequest(locked: true, compactWidth: true), "狭い幅へ移る間に変わった時も true")
        XCTAssertFalse(detail.headingFocusRequest(locked: true, compactWidth: false), "広い幅で変わった分は false")
        XCTAssertFalse(detail.headingFocusRequest(locked: false, compactWidth: false), "広い幅で変わった分は false（扱った状態を覚える）")
    }

    /// 送って結果を待っている間に切れた（再接続待ち）時は、要約を出さない
    @MainActor func testAnswerSummaryIsNilWhileAwaitingReconnect() async throws {
        let (app, link, detail) = try await ansDetail([ansDetailItem(options: [("o1", "承認")])])
        detail.toggle(option: "o1")
        detail.answer(voiceBusy: false)
        try await waitFor { ansSent(link, "answer").count == 1 }
        try await ansDrop(link, app)
        try await waitFor { app.answers.status(for: "A~d1") == .awaitingReconnect }
        XCTAssertNil(detail.answerSummary)
    }

    /// PC から成功の結果が届いた（回答済み）時は、要約を出さない
    @MainActor func testAnswerSummaryIsNilWhenAnswered() async throws {
        let (app, link, detail) = try await ansDetail([ansDetailItem(options: [("o1", "承認")])])
        detail.toggle(option: "o1")
        detail.answer(voiceBusy: false)
        try await waitFor { ansSent(link, "answer").count == 1 }
        let seq = try XCTUnwrap(ansSent(link, "answer").first?.string("sequence"))
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("answered")])))
        try await waitFor { app.answers.status(for: "A~d1") == .answered }
        XCTAssertNil(detail.answerSummary)
    }

    /// 送れなかった（.failed）時は、要約を出す（下書きから送る時に出る）
    @MainActor func testAnswerSummaryIsShownAfterFailure() async throws {
        let (app, link, detail) = try await ansDetail([ansDetailItem(options: [("o1", "承認")])])
        detail.toggle(option: "o1")
        ansSetDraft(detail, text: "理由")
        detail.answer(voiceBusy: false)
        try await waitFor { ansSent(link, "answer").count == 1 }
        let seq = try XCTUnwrap(ansSent(link, "answer").first?.string("sequence"))
        link.emit(.message(jmsg("error", ["message": .string("boom"), "sequence": .string(seq)])))
        try await waitFor { app.answers.status(for: "A~d1") == .failed("boom") }
        XCTAssertEqual(detail.answerSummary, "選択: 承認 ・ コメントあり", "失敗の後は、下書きから送れるので出す")
    }

    /// 選んだ選択肢は、画面でも送る時も、ラベルだけで出す（番号・複数選択の印は付けない）
    @MainActor func testAnswerSummaryUsesPlainLabelsWithoutMarks() async throws {
        let (_, _, detail) = try await ansDetail([ansDetailItem(options: [("o1", "承認"), ("o2", "却下")], multi: true)])
        detail.toggle(option: "o1")
        detail.toggle(option: "o2")
        XCTAssertEqual(detail.answerSummary, "選択: 承認、却下")
    }

    /// 写真を足した後に、一覧で「コメントを書けない」に変わったら、要約からも送る回答からも外れる
    @MainActor func testAnswerSummaryHidesCommentAndPhotosWhenTextBecameNotAllowed() async throws {
        let (app, link, detail) = try await ansDetail([ansDetailItem(options: [("o1", "承認")])])
        detail.toggle(option: "o1")
        ansSetDraft(detail, text: "理由", images: 2)
        XCTAssertEqual(detail.answerSummary, "選択: 承認 ・ コメントあり ・ 写真2枚")

        link.emit(.message(jmsg("snapshot", ["decisions": .array([ansDetailItem(options: [("o1", "承認")], allowText: false)])])))
        try await waitFor { !detail.allowText }
        XCTAssertEqual(detail.answerSummary, "選択: 承認")

        detail.answer(voiceBusy: false)
        try await waitFor { ansSent(link, "answer").count == 1 }
        let sent = try XCTUnwrap(ansSent(link, "answer").first)
        XCTAssertEqual(sent.string("text"), "")
        XCTAssertEqual(sent.array("images").count, 0)
        XCTAssertEqual(app.answers.draft(for: "A~d1").text, "理由", "下書きには残す")
    }

    /// 選んだ後に、その選択肢だけが一覧から消えたら、「まだ選んでいません」ではなく一覧に無い選択として出す。送る回答にも入る
    @MainActor func testAnswerSummaryShowsUnlistedChoiceInsteadOfNothingChosen() async throws {
        let (_, link, detail) = try await ansDetail([ansDetailItem(options: [("o1", "承認"), ("o2", "却下")])])
        detail.toggle(option: "o1")
        link.emit(.message(jmsg("snapshot", ["decisions": .array([ansDetailItem(options: [("o2", "却下")])])])))
        try await waitFor { detail.answerSummary == "選択: 一覧に無い選択1件" }
        detail.answer(voiceBusy: false)
        try await waitFor { ansSent(link, "answer").count == 1 }
        XCTAssertEqual(ansSent(link, "answer").first?.array("options").compactMap { $0.stringValue }, ["o1"])
    }

    /// 選択肢が全部消えても、選んだ分を「一覧に無い選択」として出す
    @MainActor func testAnswerSummaryShowsChoiceWhenAllOptionsDisappeared() async throws {
        let (_, link, detail) = try await ansDetail([ansDetailItem(options: [("o1", "承認")])])
        detail.toggle(option: "o1")
        XCTAssertEqual(detail.answerSummary, "選択: 承認")
        link.emit(.message(jmsg("snapshot", ["decisions": .array([ansDetailItem(options: [])])])))
        try await waitFor { detail.answerSummary != "選択: 承認" }
        XCTAssertEqual(detail.answerSummary, "選択: 一覧に無い選択1件")
    }

    /// 空白だけのコメントは、送る物と同じ判定で「コメントあり」に数える
    @MainActor func testAnswerSummaryCountsWhitespaceOnlyCommentLikeSubmit() async throws {
        let (_, link, detail) = try await ansDetail([ansDetailItem(options: [("o1", "承認")])])
        ansSetDraft(detail, text: "   ")
        XCTAssertEqual(detail.answerSummary, "まだ選んでいません ・ コメントあり")
        detail.answer(voiceBusy: false)
        try await waitFor { ansSent(link, "answer").count == 1 }
        XCTAssertEqual(ansSent(link, "answer").first?.string("text"), "   ")
    }

    /// 見た目が同じでも、UTF-16 の並びが違う id は別の選択肢。選んだ方のラベルだけが出る
    @MainActor func testAnswerSummaryMatchesIdsExactlyByUTF16() async throws {
        let composed = "\u{00E9}"        // 合成済みの é
        let decomposed = "e\u{0301}"     // 結合文字の並びの é
        let (_, _, detail) = try await ansDetail([ansDetailItem(options: [(composed, "合成"), (decomposed, "結合")])])
        detail.toggle(option: composed)
        XCTAssertEqual(detail.answerSummary, "選択: 合成")
    }
    // MARK: U3: 回答の状態を分ける（題・状態の1行・一覧の印・触感の合図）

    /// 再接続待ちの題は「送信待ち」（結果待ちの「送信中」とは別）
    @MainActor func testU3_answerLabelWhileAwaitingReconnectIsSendWait() async throws {
        let (app, link, detail) = try await ansDetail([ansDetailItem(options: [("o1", "承認")])])
        detail.toggle(option: "o1")
        detail.answer(voiceBusy: false)
        try await waitFor { ansSent(link, "answer").count == 1 }
        XCTAssertEqual(detail.answerLabel, "送信中", "前提: 結果を待っている間は送信中")
        try await ansDrop(link, app)
        try await waitFor { app.answers.status(for: "A~d1") == .awaitingReconnect }
        XCTAssertEqual(detail.answerLabel, "送信待ち")
    }

    /// 操作できる PC でも、送る列に積めなかった回答は「送信を待っています」（つながらないのではない）。送る列が通ると、送信中になる
    @MainActor func testU3_refusedSendWhileOperableSaysWaitingToSend() async throws {
        let (app, _, link) = try await ansApp()
        link.setAccepts(false)
        _ = try XCTUnwrap(ansSubmit(app, "A~d1"))
        XCTAssertEqual(app.answers.status(for: "A~d1"), .awaitingReconnect, "前提: 操作できるのに、送る列に積めなかった")
        app.setDecisionsShown(true)
        let panel = DecisionsPanelModel(app: app)
        panel.open(id: "A~d1")
        let detail = try XCTUnwrap(panel.detail)
        XCTAssertEqual(detail.answerStateNote, "送信を待っています")
        XCTAssertEqual(detail.answerLabel, "送信待ち")
        XCTAssertEqual(panel.rows.first?.note, "送信待ち")
    }

    /// 結果待ち・つながっていない間の文（つながると自動で送る、と書く）
    @MainActor func testU3_stateNoteWhileSendingAndWhileOffline() async throws {
        let (app, link, detail) = try await ansDetail([ansDetailItem(options: [("o1", "承認")])])
        XCTAssertNil(detail.answerStateNote, "idle は出さない")
        detail.toggle(option: "o1")
        detail.answer(voiceBusy: false)
        try await waitFor { ansSent(link, "answer").count == 1 }
        XCTAssertEqual(detail.answerStateNote, "PC の返事を待っています")
        try await ansDrop(link, app)
        try await waitFor { app.answers.status(for: "A~d1") == .awaitingReconnect }
        XCTAssertEqual(detail.answerStateNote, "つながって認証すると、同じ回答を自動で送ります")
    }

    /// 保存を確かめられない（確認待ち）の文と題
    @MainActor func testU3_stateNoteWhenUnknown() async throws {
        let (app, link, detail) = try await ansDetail([ansDetailItem(options: [("o1", "承認")])])
        detail.toggle(option: "o1")
        detail.answer(voiceBusy: false)
        let seq = try XCTUnwrap(ansSent(link, "answer").first?["sequence"]?.stringValue)
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown")])))
        await w_settle()
        XCTAssertEqual(app.answers.status(for: "A~d1"), .unknown(sequence: seq), "前提: 確認待ち")
        XCTAssertEqual(detail.answerStateNote, "PC に保存されたか確認できません")
        XCTAssertEqual(detail.answerLabel, "保存状態を確認")
    }

    /// 届いた（回答しました）の文と題
    @MainActor func testU3_stateNoteWhenAnswered() async throws {
        let (app, link, detail) = try await ansDetail([ansDetailItem(options: [("o1", "承認")])])
        detail.toggle(option: "o1")
        detail.answer(voiceBusy: false)
        let seq = try XCTUnwrap(ansSent(link, "answer").first?["sequence"]?.stringValue)
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("answered")])))
        await w_settle()
        XCTAssertEqual(app.answers.status(for: "A~d1"), .answered, "前提: 受け取った")
        XCTAssertEqual(detail.answerStateNote, "PC が受け取りました")
        XCTAssertEqual(detail.answerLabel, "回答しました")
    }

    /// 最初の送りが失敗した時は、下書きが残るので「書いた内容は残っています」
    @MainActor func testU3_failedFirstSendKeepsDraftNote() async throws {
        let (app, link, detail) = try await ansDetail([ansDetailItem(options: [("o1", "承認")])])
        detail.toggle(option: "o1")
        detail.answer(voiceBusy: false)
        let seq = try XCTUnwrap(ansSent(link, "answer").first?["sequence"]?.stringValue)
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("failed"), "message": .string("PC が拒否しました")])))
        try await waitFor { detail.status == .failed("PC が拒否しました") }
        XCTAssertFalse(detail.draft.isBlank, "前提: 下書きは残っている")
        XCTAssertEqual(detail.answerStateNote, "書いた内容は残っています")
    }

    /// つながって送り直して失敗した時も、下書きは残る（届いた結果でだけ消す）ので、「書いた内容は残っています」が出る
    @MainActor func testU3_failedResendAfterReconnectKeepsDraftNote() async throws {
        let (app, w, link1) = try await ansApp()
        app.setDecisionsShown(true)
        let panel = DecisionsPanelModel(app: app)
        panel.open(id: "A~d1")
        let detail = try XCTUnwrap(panel.detail)
        detail.toggle(option: "o1")
        detail.answer(voiceBusy: false)
        try await waitFor { ansSent(link1, "answer").count == 1 }
        try await ansDrop(link1, app)
        let link2 = try await ansReconnect(app, w)
        try await ansOperateOK(app, link2)
        try await waitFor { ansSent(link2, "answer").count == 1 }
        let seq = try XCTUnwrap(ansSent(link2, "answer").first?["sequence"]?.stringValue)
        link2.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("failed"), "message": .string("PC が拒否しました")])))
        try await waitFor { detail.status == .failed("PC が拒否しました") }
        XCTAssertFalse(detail.draft.isBlank, "失敗では下書きを消さない（消すのは answered だけ）")
        XCTAssertEqual(detail.answerStateNote, "書いた内容は残っています")
    }

    /// 下書きが空の失敗（中身の無い回答を止めた時）は、残っている物が無いので「書いた内容は残っています」を出さない
    @MainActor func testU3_failedWithBlankDraftHasNoDraftNote() async throws {
        let (app, _, _) = try await ansApp()
        app.setDecisionsShown(true)
        let panel = DecisionsPanelModel(app: app)
        panel.open(id: "A~d1")
        let detail = try XCTUnwrap(panel.detail)
        XCTAssertTrue(detail.draft.isBlank, "前提: 下書きが空")
        detail.answer(voiceBusy: false)
        XCTAssertNotEqual(detail.status, .idle, "前提: 止まって失敗になった")
        if case .failed = detail.status {} else { XCTFail("前提: 失敗") }
        XCTAssertNil(detail.answerStateNote, "下書きが空の失敗では、文を出さない")
    }

    /// 送信中に鍵がかかり（②の片付けで下書きが消える）、つながって送り直したら失敗した時: 下書きは空なので「書いた内容は残っています」は出ない
    @MainActor func testU3_lockWhileSendingThenFailedResendShowsNoDraftNote() async throws {
        let (app, w, link1) = try await ansApp()
        app.setDecisionsShown(true)
        let panel = DecisionsPanelModel(app: app)
        panel.open(id: "A~d1")
        let detail = try XCTUnwrap(panel.detail)
        detail.toggle(option: "o1")
        detail.draft.text = "理由"
        detail.answer(voiceBusy: false)
        try await waitFor { ansSent(link1, "answer").count == 1 }
        link1.emit(.message(jmsg("operate_expired")))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertTrue(app.answers.draft(for: "A~d1").isBlank, "前提: 鍵の片付けで下書きが消えている")
        try await ansDrop(link1, app)
        let link2 = try await ansReconnect(app, w)
        try await ansOperateOK(app, link2)
        try await waitFor { ansSent(link2, "answer").count == 1 }
        let seq = try XCTUnwrap(ansSent(link2, "answer").first?["sequence"]?.stringValue)
        link2.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("failed"), "message": .string("PC が拒否しました")])))
        try await waitFor { detail.status == .failed("PC が拒否しました") }
        XCTAssertTrue(detail.draft.isBlank, "下書きは空のまま")
        XCTAssertNil(detail.answerStateNote, "下書きが無いので、「書いた内容は残っています」は出さない")
        // 鍵が外れるのを待ち、新しい一覧で開き直した詳細で、失敗と（下書きが無い）文を見る
        link2.emit(.message(ansSnapshot(["d1"])))
        try await waitFor { !(panel.rows.first { $0.id == "A~d1" }?.locked ?? true) }
        panel.open(id: "A~d1")
        let reopened = try XCTUnwrap(panel.detail)
        XCTAssertEqual(reopened.status, .failed("PC が拒否しました"))
        XCTAssertNil(reopened.answerStateNote, "開き直した詳細: 下書きが無いので文は出さない")
    }

    /// 送信待ちの文は3つで替わる: 操作できる（送る列に積めなかっただけ）・つながっていて認証をやめた・切れている
    @MainActor func testU3_waitingTextFollowsOperableConnectedAndDisconnected() async throws {
        let (app, w, link) = try await ansApp()
        app.setDecisionsShown(true)
        link.setAccepts(false)
        _ = try XCTUnwrap(ansSubmit(app, "A~d1"))
        let panel = DecisionsPanelModel(app: app)
        panel.open(id: "A~d1")
        let detail = try XCTUnwrap(panel.detail)
        XCTAssertEqual(app.answers.status(for: "A~d1"), .awaitingReconnect, "前提: 送る列に積めなかった")
        XCTAssertEqual(detail.answerStateNote, "送信を待っています", "操作できる時")
        try await ansDrop(link, app)
        XCTAssertEqual(detail.answerStateNote, "つながって認証すると、同じ回答を自動で送ります", "切れている時")
        w.key.signing.setOutcome(.cancelled)   // 認証をやめた（断られた）まま、つなぎ直す
        let link2 = try await ansReconnect(app, w)
        XCTAssertNotEqual(app.connections.sources["A"]?.auth, .operable, "前提: つながったが、認証はしていない")
        XCTAssertEqual(detail.answerStateNote, "顔・指紋で操作を再開すると、同じ回答を自動で送ります", "つながっているが操作できない時")
        _ = link2
    }

    /// 鍵がかかった行: 鍵の直後と operate_ok の直後は、行が鍵の行（note は nil）。新しい一覧を受けたら、印が戻る
    @MainActor func testU3_lockedRowHasNoNoteUntilSnapshotAfterOperateOK() async throws {
        let (app, w, link1) = try await ansApp()
        app.setDecisionsShown(true)
        let panel = DecisionsPanelModel(app: app)
        panel.open(id: "A~d1")
        let detail = try XCTUnwrap(panel.detail)
        detail.toggle(option: "o1")
        detail.answer(voiceBusy: false)
        try await waitFor { ansSent(link1, "answer").count == 1 }
        XCTAssertEqual(try XCTUnwrap(panel.rows.first { $0.id == "A~d1" }).note, "送信中")
        link1.emit(.message(jmsg("operate_expired")))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        let locked = try XCTUnwrap(panel.rows.first { $0.id == "A~d1" })
        XCTAssertTrue(locked.locked, "鍵の直後: 行は鍵の行")
        XCTAssertNil(locked.note, "鍵の直後: 印は出さない")
        try await ansDrop(link1, app)
        let link2 = try await ansReconnect(app, w)
        try await ansOperateOK(app, link2)
        let afterOK = try XCTUnwrap(panel.rows.first { $0.id == "A~d1" })
        XCTAssertTrue(afterOK.locked, "operate_ok の直後: まだ一覧が無いので、行は鍵の行")
        XCTAssertNil(afterOK.note, "operate_ok の直後: 印は出さない")
        link2.emit(.message(ansSnapshot(["d1"])))
        try await waitFor { !(panel.rows.first { $0.id == "A~d1" }?.locked ?? true) }
        let back = try XCTUnwrap(panel.rows.first { $0.id == "A~d1" })
        XCTAssertFalse(back.locked)
        XCTAssertTrue(["送信中", "送信待ち"].contains(back.note ?? ""), "新しい一覧を受けたら、送信の印が戻る（今: \(back.note ?? "nil")）")
    }

    /// 触感: 確認待ち・取り消し・期限切れ・同じ結果の再送・鍵の要求（operate required）では鳴らさない。sequence 付きの error は1つ増えて失敗
    @MainActor func testU3_answerFeedbackStaysForOtherOutcomesAndCountsSequencedError() async throws {
        let (app, _, link) = try await ansApp()
        link.emit(.message(ansSnapshot(["d1", "d2", "d3", "d4", "d5", "d6"])))
        try await waitFor { app.store.items.count == 6 }
        func result(_ id: String, _ status: String) async throws {
            let seq = try XCTUnwrap(ansSent(link, "answer").last { $0["sequence"]?.stringValue != nil && $0["id"]?.stringValue == app.store.items.first { $0.id == "A~\(id)" }?.remoteId }?["sequence"]?.stringValue)
            link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string(status)])))
            await w_settle()
        }
        func sendTo(_ id: String) async throws {
            _ = try XCTUnwrap(ansSubmit(app, "A~\(id)"))
            try await waitFor { ansSent(link, "answer").count == (Int(id.dropFirst()) ?? 0) }
        }
        try await sendTo("d1"); try await result("d1", "answered_elsewhere")
        XCTAssertNil(app.ui.answerFeedback, "ほかの窓口で回答された: 鳴らさない")
        try await sendTo("d2"); try await result("d2", "cancelled")
        XCTAssertNil(app.ui.answerFeedback, "取り消された: 鳴らさない")
        try await sendTo("d3"); try await result("d3", "expired")
        XCTAssertNil(app.ui.answerFeedback, "期限切れ: 鳴らさない")
        try await sendTo("d4"); try await result("d4", "answered")
        XCTAssertEqual(app.ui.answerFeedback, AnswerFeedback(serial: 1, success: true), "回答しました: 1回鳴る")
        try await result("d4", "answered")
        XCTAssertEqual(app.ui.answerFeedback, AnswerFeedback(serial: 1, success: true), "同じ結果をもう一度受けた: 増えない")
        try await sendTo("d5")
        let seq5 = try XCTUnwrap(ansSent(link, "answer").last?["sequence"]?.stringValue)
        link.emit(.message(jmsg("error", ["message": .string("拒否されました"), "sequence": .string(seq5)])))
        await w_settle()
        XCTAssertEqual(app.ui.answerFeedback, AnswerFeedback(serial: 2, success: false), "sequence 付きの error: 1つ増えて失敗")
        _ = try XCTUnwrap(ansSubmit(app, "A~d6"))
        try await waitFor { ansSent(link, "answer").count == 6 }
        let seq6 = try XCTUnwrap(ansSent(link, "answer").last?["sequence"]?.stringValue)
        link.emit(.message(jmsg("error", ["message": .string("operate required"), "sequence": .string(seq6)])))
        await w_settle()
        XCTAssertEqual(app.ui.answerFeedback, AnswerFeedback(serial: 2, success: false), "operate required: 鳴らさない")
    }

    /// 一覧の印: 鍵がかかった行には出さない（operate_expired で鍵がかかる）。鍵の無い送信中・送信待ちの行には、その印
    @MainActor func testU3_rowNoteFollowsAnswerStateAndLock() async throws {
        let (app, _, link1) = try await ansApp()
        app.setDecisionsShown(true)
        let panel = DecisionsPanelModel(app: app)
        panel.open(id: "A~d1")
        let detail = try XCTUnwrap(panel.detail)
        detail.toggle(option: "o1")
        detail.answer(voiceBusy: false)
        try await waitFor { ansSent(link1, "answer").count == 1 }
        XCTAssertEqual(panel.rows.first?.note, "送信中")
        link1.emit(.message(jmsg("operate_expired")))
        try await waitFor { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertNil(panel.rows.first?.note, "鍵がかかった行には印を出さない")
    }

    /// 触感の合図: 受け入れた結果（回答しました・失敗）だけ、そのつど1つ進む。送った時・確認待ち・合わない番号では進まない
    @MainActor func testU3_answerFeedbackOnlyForAcceptedAnsweredAndFailed() async throws {
        let (app, _, link) = try await ansApp()
        XCTAssertNil(app.ui.answerFeedback, "前提: 最初は無い")
        link.emit(.message(ansSnapshot(["d1", "d2", "d3"])))
        try await waitFor { app.store.items.count == 3 }
        let seq1 = try XCTUnwrap(ansSubmit(app, "A~d1"))
        try await waitFor { ansSent(link, "answer").count == 1 }
        XCTAssertNil(app.ui.answerFeedback, "送った時は鳴らさない")
        link.emit(.message(jmsg("answer_result", ["sequence": .string("no-such-seq"), "status": .string("answered")])))
        await w_settle()
        XCTAssertNil(app.ui.answerFeedback, "合わない番号の結果は進まない")
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq1), "status": .string("answered")])))
        await w_settle()
        XCTAssertEqual(app.ui.answerFeedback, AnswerFeedback(serial: 1, success: true))
        let seq2 = try XCTUnwrap(ansSubmit(app, "A~d2"))
        try await waitFor { ansSent(link, "answer").count == 2 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq2), "status": .string("unknown")])))
        await w_settle()
        XCTAssertEqual(app.answers.status(for: "A~d2"), .unknown(sequence: seq2), "前提: 確認待ち")
        XCTAssertEqual(app.ui.answerFeedback, AnswerFeedback(serial: 1, success: true), "確認待ち（unknown）では鳴らさない")
        let seq3 = try XCTUnwrap(ansSubmit(app, "A~d3"))
        try await waitFor { ansSent(link, "answer").count == 3 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq3), "status": .string("failed"), "message": .string("拒否")])))
        await w_settle()
        XCTAssertEqual(app.ui.answerFeedback, AnswerFeedback(serial: 2, success: false), "失敗は鳴る（1つ進む）")
    }

}

/// 他の Task に順を譲る（起きないことを見る時。待つ時間は決めない）
@MainActor private func w_settle() async {
    for _ in 0..<1000 { await Task.yield() }
}
