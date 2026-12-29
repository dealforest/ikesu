import XCTest
import IkesuProtocol
import Observation
import os
@testable import IkesuLink

/// 判断待ちの一覧（選択肢は o1・o2・o3。並びはこの順）
private func answerPayload(_ ids: [String], options optionIds: [String] = ["o1", "o2", "o3"], allowText: Bool = true) -> [String: JSONValue] {
    let options: JSONValue = .array(optionIds.map { .object(["id": .string($0)]) })
    return ["decisions": .array(ids.map { .object(["id": .string($0), "title": .string("題 \($0)"), "notify": .bool(true), "allow_text": .bool(allowText), "options": options]) })]
}

/// PC の結果（answer_result）
private func answerResult(_ status: String, _ seq: String, message: JSONValue? = nil) -> JSONValue {
    var o: [String: JSONValue] = ["sequence": .string(seq), "status": .string(status)]
    if let m = message { o["message"] = m }
    return cmsg("answer_result", o)
}

/// 試験の土台: PC を足して、握手・署名・operate_ok まで進め、判断待ちを一覧で入れる。
/// 切れた・つなぎ直したときの接続は、linksOf に積む（全部の接続で送られた answer を数えるため）
@MainActor
final class AnswerFixture {
    let rig = Rig()
    let answers: AnswerTracker
    private var machines: [Machine] = []
    private var linksOf: [String: [FakeLink]] = [:]

    init(maxMessage: Int? = nil, window: Int? = nil, maxInFlight: Int = AnswerTracker.defaultMaxInFlight,
         maxHeld: (count: Int, bytes: Int) = AnswerTracker.defaultMaxHeld) {
        if let maxMessage, let window {
            answers = AnswerTracker(connections: rig.cm, maxMessage: maxMessage, window: window, maxInFlight: maxInFlight, maxHeld: maxHeld)
        } else {
            answers = AnswerTracker(connections: rig.cm)
        }
        rig.cm.setForeground(true)
    }

    /// いまの接続（PC ごとの一番新しいもの）
    func current(_ pc: String) -> FakeLink { linksOf[pc]!.last! }

    /// PC へ送られた answer の通（全部の接続の分。送った順）
    func sentAnswers(_ pc: String) -> [JSONValue] {
        (linksOf[pc] ?? []).flatMap { $0.accepted.filter { $0.string("type") == "answer" } }
    }

    /// PC へ送られた later の通
    func sentLaters(_ pc: String) -> [JSONValue] {
        (linksOf[pc] ?? []).flatMap { $0.accepted.filter { $0.string("type") == "later" } }
    }

    /// PC を1台足して、操作できる状態にし、判断待ち（remote id の列）を入れる
    func addOperablePC(_ pc: String, decisions: [String], options: [String] = ["o1", "o2", "o3"], byte: UInt8 = 1) async throws {
        machines.append(rig.mach(pc))
        rig.cm.setMachines(machines)
        let link = rig.links.made[rig.links.made.count - 1]
        linksOf[pc] = [link]
        try await handshake(rig, pc, link, byte: byte)
        try await authenticate(pc)
        current(pc).emit(.message(cmsg("snapshot", answerPayload(decisions, options: options))))
        try await rig.until { decisions.allSatisfy { d in self.rig.store.items.contains { $0.id == pc + "~" + d } } }
    }

    /// 署名して operate_ok を受けるまで進める（握手の後）
    func authenticate(_ pc: String) async throws {
        _ = await rig.cm.unlock(signer: FakeSigner(), includeSuppressed: true)
        current(pc).emit(.message(cmsg("operate_ok")))
        try await rig.until { self.rig.cm.sources[pc]?.auth == .operable }
    }

    /// 切れる（理由は timeout。ふつうの切断）。見出しだけ・閲覧のみの状態まで待つ
    func drop(_ pc: String) async throws {
        current(pc).finish(LinkClose(kind: .timeout))
        try await rig.until { self.rig.cm.sources[pc]?.auth == .disconnected }
    }

    /// つなぎ直して握手まで進める（operable にはしない）。切れている PC は1台だけにすること（connectDisconnected は切れている PC を全部つなぐ）
    func reconnectHandshake(_ pc: String, byte: UInt8 = 2) async throws {
        let before = rig.links.made.count
        rig.cm.connectDisconnected()
        XCTAssertEqual(rig.links.made.count, before + 1, "つなぎ直しは1本だけ作るはず")
        let link = rig.links.made[before]
        linksOf[pc, default: []].append(link)
        try await handshake(rig, pc, link, byte: byte)
    }

    /// 判断待ちに下書きを入れて「回答する」を押す。送れた回答の sequence を返す（送れなければ XCTFail）。
    /// 既定は選択肢1つ（空の回答は、送る前に止まる。U0 の c）。空の回答を見たい時は、options: [] と呼ぶ
    func submit(_ id: String, options: [String] = ["o1"], text: String = "", images: [Data] = []) -> String {
        answers.setDraft(Draft(options: options, text: text, images: images), for: id)
        guard let seq = answers.submit(decision: decision(id)) else {
            XCTFail("回答を固められなかった: \(id)")
            return ""
        }
        return seq
    }

    /// 一覧（DecisionStore）の判断待ち
    func decision(_ id: String) -> Decision {
        rig.store.items.first { $0.id == id }!
    }
}

@MainActor
final class AnswerTrackerTests: XCTestCase {

    // MARK: 送り直し（認証し直した後に、固めたバイト列を1通だけ）

    /// 送信 → 切断 → 握手だけでは出ない。認証し直した後に、1回目と同じバイト列の answer がちょうど1通出る
    func testResendAfterReauthSendsIdenticalBytesExactlyOnce() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1", options: ["o2"], text: "はい")
        XCTAssertEqual(f.sentAnswers("A").count, 1)
        let first = f.sentAnswers("A")[0]
        try await f.drop("A")
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 1)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .awaitingReconnect)
        try await f.reconnectHandshake("A")
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").count, 1, "握手だけでは出ない")
        try await f.authenticate("A")
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").count, 2)
        XCTAssertEqual(f.sentAnswers("A")[1].serialized(), first.serialized())
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
        XCTAssertEqual(first.string("sequence"), seq)
    }

    /// コメントを書けない判断待ちには、下書きのコメントと写真を入れずに固める。書けた時に固めた回答は、後から書けなくなっても、同じ中身で送り直す
    func testHiddenCommentIsLeftOutButFrozenAnswerIsResentAsIs() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1", "d2"])
        _ = f.submit("A~d1", options: ["o2"], text: "はい", images: [Data([1])])
        f.current("A").emit(.message(cmsg("snapshot", answerPayload(["d1", "d2"], allowText: false))))
        try await f.rig.until { !f.decision("A~d2").raw.bool("allow_text") }
        _ = f.submit("A~d2", options: ["o1"], text: "見えない文", images: [Data([2])])
        let sent = f.sentAnswers("A")
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0].string("text"), "はい")
        XCTAssertEqual(sent[1].string("text"), "")
        XCTAssertEqual(sent[1].array("images").count, 0)
        XCTAssertEqual(f.answers.draft(for: "A~d2").text, "見えない文", "下書きには残す")
        try await f.drop("A")
        _ = f.answers.awaitReconnect(source: "A")
        try await f.reconnectHandshake("A")
        try await f.authenticate("A")
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").count, 4)
        XCTAssertEqual(f.sentAnswers("A")[2].serialized(), sent[0].serialized(), "固めた中身のまま送り直す")
    }

    /// 切れている間に下書きを変え、一覧から判断待ちを消しても、送り直しは1回目と同じバイト列
    func testResendIgnoresDraftAndListChangesWhileDropped() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        _ = f.submit("A~d1", options: ["o1"], text: "最初")
        let first = f.sentAnswers("A")[0]
        try await f.drop("A")
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 1)
        f.answers.setDraft(Draft(options: ["o3"], text: "変えた"), for: "A~d1")
        f.rig.store.remove(source: "A")
        try await f.reconnectHandshake("A")
        try await f.authenticate("A")
        f.answers.operable(source: "A")
        let sent = f.sentAnswers("A")
        XCTAssertEqual(sent.count, 2, "1回目（回答する）と、認証し直した後の1回")
        XCTAssertEqual(sent[1].serialized(), first.serialized())
    }

    /// 切れてつなぎ直すたびに、認証ごとに1通。結果が来るまで、同じ operable をもう一度呼んでも増えない
    func testRepeatedReconnectsSendOncePerAuthWithSameBytes() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        _ = f.submit("A~d1", text: "x")
        let first = f.sentAnswers("A")[0]
        try await f.drop("A")
        _ = f.answers.awaitReconnect(source: "A")
        try await f.reconnectHandshake("A", byte: 2)
        try await f.authenticate("A")
        f.answers.operable(source: "A")
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").count, 2, "1回目（回答する）+ この認証の1通。同じ operable をもう一度呼んでも増えない")
        try await f.drop("A")
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 1)
        try await f.reconnectHandshake("A", byte: 3)
        try await f.authenticate("A")
        f.answers.operable(source: "A")
        let sent = f.sentAnswers("A")
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(sent.map { $0.serialized() }, [first.serialized(), first.serialized(), first.serialized()])
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
    }

    /// 結果（answered）が来た後は、つなぎ直して認証しても送らない
    func testAnsweredIsNotResentAfterReconnect() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1", text: "x")
        try await f.drop("A")
        _ = f.answers.awaitReconnect(source: "A")
        try await f.reconnectHandshake("A")
        try await f.authenticate("A")
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").count, 2)
        XCTAssertEqual(f.answers.handle(result: answerResult("answered", seq), source: "A"), .answered)
        try await f.drop("A")
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 0)
        try await f.reconnectHandshake("A", byte: 3)
        try await f.authenticate("A")
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").count, 2, "結果の後は出ない")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .answered)
    }

    /// 2台あるとき、A の回答は B の認証では出ない
    func testAnswerOfOnePCIsNotSentWhenAnotherPCAuthenticates() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        try await f.addOperablePC("B", decisions: ["d1"], byte: 5)
        _ = f.submit("A~d1", text: "x")
        try await f.drop("A")
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 1)
        f.answers.operable(source: "B")
        XCTAssertEqual(f.sentAnswers("B").count, 0)
        XCTAssertEqual(f.sentAnswers("A").count, 1)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .awaitingReconnect)
    }

    /// 別の PC が、つなぎ直して握手だけ済んでいる時: 認証した PC の分だけを送る（握手だけの PC の回答は、まだ送らない）
    func testAnswerOfAConnectedButUnauthenticatedPCIsNotSentWhenAnotherPCAuthenticates() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        try await f.addOperablePC("B", decisions: ["d1"], byte: 3)
        _ = f.submit("B~d1", text: "はい")
        try await f.drop("B")
        XCTAssertEqual(f.answers.awaitReconnect(source: "B"), 1)
        try await f.reconnectHandshake("B", byte: 4)
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("B").count, 1, "切れる前の1通だけ")
        XCTAssertEqual(f.answers.status(for: "B~d1"), .awaitingReconnect)
        try await f.authenticate("B")
        f.answers.operable(source: "B")
        XCTAssertEqual(f.sentAnswers("B").count, 2, "その PC を認証したら、1回送る")
    }

    /// PC の分を捨てたら、「回答しました」「回答できませんでした」の表示も消える（ほかの PC の分は残る）
    func testDiscardAllClearsShownStatusesOfThatPCOnly() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1", "d2"])
        try await f.addOperablePC("B", decisions: ["d1"], byte: 3)
        for (pc, id, status) in [("A", "A~d1", "answered"), ("A", "A~d2", "failed"), ("B", "B~d1", "answered")] {
            f.answers.handle(result: answerResult(status, f.submit(id)), source: pc)
        }
        XCTAssertEqual(f.answers.status(for: "A~d1"), .answered)
        XCTAssertEqual(f.answers.discardAll(source: "A"), 0, "送信待ちは、もう無い")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .idle)
        XCTAssertEqual(f.answers.status(for: "A~d2"), .idle)
        XCTAssertEqual(f.answers.status(for: "B~d1"), .answered)
    }

    /// 認証し直されたとき、待っている回答は固めた順に送る（一覧の並びや id の順ではない）
    func testWaitingAnswersAreResentInFrozenOrder() async throws {
        let f = AnswerFixture()
        // 判断待ちの id を、固めた順が id の並びと違うように5つ固める（辞書の並びと偶然そろわないように）
        let ids = ["e5", "a1", "c3", "b2", "d4"]
        try await f.addOperablePC("A", decisions: ids)
        let seqs = ids.map { f.submit("A~" + $0, text: "回答 " + $0) }
        try await f.drop("A")
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 5)
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 0, "もう待っているものは数えない")
        try await f.reconnectHandshake("A")
        try await f.authenticate("A")
        f.answers.operable(source: "A")
        let sent = f.sentAnswers("A")
        XCTAssertEqual(sent.count, 10, "回答する5通 + 認証し直した後の5通")
        let resent = Array(sent.suffix(5))
        XCTAssertEqual(resent.map { $0.string("sequence") }, seqs, "固めた順に送る")
        XCTAssertEqual(resent.map { $0.string("id") }, ids)
        XCTAssertEqual(resent.map { $0.serialized() }, Array(sent.prefix(5)).map { $0.serialized() })
    }

    /// 60,000 バイト以上の回答（画像つき）は、門が閉じている間は「再接続待ち」で残り、門が開いた後の operable で1通出る
    func testLargeAnswerWaitsForGateThenSendsOnce() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        f.current("A").setOperable(false)
        let image = Data(repeating: 7, count: 46_000)
        let seq = f.submit("A~d1", images: [image])
        let big = f.current("A").calls.compactMap { call -> JSONValue? in
            if case .send(let m) = call, m.string("type") == "answer" { return m }
            return nil
        }
        XCTAssertGreaterThanOrEqual(big.first?.serialized().count ?? 0, 60_000, "試験の前提: 大きい通")
        XCTAssertEqual(f.sentAnswers("A").count, 0)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .awaitingReconnect)
        f.current("A").setOperable(true)
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").map { $0.string("sequence") }, [seq])
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
    }

    // MARK: 表の升目（設計 7.0「送信待ちの状態と出来事」）。1つの升目に1つ以上の試験

    /// 「回答する」（submit）・結果待ち: 列に積めたら結果待ちになる
    func testTableSubmitIntoSendingWhenQueueAccepts() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        _ = f.submit("A~d1")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
        XCTAssertEqual(f.answers.pendingCount, 1)
    }

    /// 「回答する」（submit）・再接続待ち: 列に積めなければ再接続待ちで、捨てない（固めた回答は残る）
    func testTableSubmitIntoAwaitingReconnectWhenQueueRefuses() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        f.current("A").setAccepts(false)
        let seq = f.submit("A~d1", text: "残す")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .awaitingReconnect)
        XCTAssertEqual(f.answers.pendingCount, 1)
        XCTAssertNotNil(f.answers.submittedDecision(for: "A~d1"))
        f.current("A").setAccepts(true)
        // 操作できている PC に operable が呼ばれたら（E5）、再接続待ちの回答は1通送って結果待ちになる
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").map { $0.string("sequence") }, [seq])
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
    }

    /// 「回答する」（submit）・確認待ち: 確認待ちの間は、新しい回答を固めない（—）
    func testTableSubmitRefusedWhileUnknown() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        XCTAssertEqual(f.answers.handle(result: answerResult("unknown", seq), source: "A"), .unknown("保存結果を確認できません"))
        XCTAssertNil(f.answers.submit(decision: f.decision("A~d1")))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .unknown(sequence: seq))
    }

    /// 同じ PC・同じ sequence の結果・結果待ち: 受け入れて、失敗は下書きに触らない
    func testTableResultWhileSendingIsAccepted() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1", text: "送った後の下書き")
        f.answers.setDraft(Draft(text: "変えた下書き"), for: "A~d1")
        XCTAssertEqual(f.answers.handle(result: answerResult("failed", seq, message: .string("PC の文")), source: "A"), .failed("PC の文"))
        XCTAssertEqual(f.answers.draft(for: "A~d1").text, "変えた下書き")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .failed("PC の文"))
    }

    /// 同じ PC・同じ sequence の結果・再接続待ち: 受け入れる（answered で送信待ちが消える）
    func testTableResultWhileAwaitingReconnectIsAccepted() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        try await f.drop("A")
        _ = f.answers.awaitReconnect(source: "A")
        XCTAssertEqual(f.answers.handle(result: answerResult("answered", seq), source: "A"), .answered)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .answered)
        XCTAssertEqual(f.answers.pendingCount, 0)
    }

    /// 同じ PC・同じ sequence の結果・確認待ち: 受け入れない（何も変えず、知らせも出さない）
    func testTableResultWhileUnknownIsNotAccepted() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        _ = f.answers.handle(result: answerResult("unknown", seq), source: "A")
        XCTAssertNil(f.answers.handle(result: answerResult("answered", seq), source: "A"))
        XCTAssertNil(f.answers.handle(result: answerResult("failed", seq, message: .string("x")), source: "A"))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .unknown(sequence: seq))
        XCTAssertEqual(f.answers.pendingCount, 1)
    }

    /// 同じ sequence の operate required・結果待ち: 失敗として消す（下書きは触らない）
    func testTableOperateRequiredWhileSendingFails() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1", text: "残る")
        let outcome = f.answers.handle(result: cmsg("error", ["sequence": .string(seq), "message": .string("operate required")]), source: "A")
        XCTAssertEqual(outcome, .failed("operate required"))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .failed("operate required"))
        XCTAssertEqual(f.answers.draft(for: "A~d1").text, "残る")
        XCTAssertEqual(f.answers.pendingCount, 0)
    }

    /// 同じ sequence の operate required・再接続待ち: 失敗として消す
    func testTableOperateRequiredWhileAwaitingReconnectFails() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        try await f.drop("A")
        _ = f.answers.awaitReconnect(source: "A")
        let outcome = f.answers.handle(result: cmsg("error", ["sequence": .string(seq), "message": .string("operate required")]), source: "A")
        XCTAssertEqual(outcome, .failed("operate required"))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .failed("operate required"))
        XCTAssertEqual(f.answers.pendingCount, 0)
    }

    /// 同じ sequence の operate required・確認待ち: 受け入れない（確認待ちのまま）
    func testTableOperateRequiredWhileUnknownIsNotAccepted() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        _ = f.answers.handle(result: answerResult("unknown", seq), source: "A")
        XCTAssertNil(f.answers.handle(result: cmsg("error", ["sequence": .string(seq), "message": .string("operate required")]), source: "A"))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .unknown(sequence: seq))
    }

    /// 切れた・鍵がかかった（片付け ①②③）・結果待ち: 再接続待ちに変わる
    func testTableLockWhileSendingBecomesAwaitingReconnect() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        _ = f.submit("A~d1")
        XCTAssertEqual(f.answers.awaitReconnect(source: nil), 1)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .awaitingReconnect)
    }

    /// 切れた・鍵がかかった（片付け）・再接続待ち: そのまま
    func testTableLockWhileAwaitingReconnectStays() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        f.current("A").setAccepts(false)
        _ = f.submit("A~d1")
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 0)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .awaitingReconnect)
    }

    /// 切れた・鍵がかかった（片付け）・確認待ち: そのまま（数えない・変えない）
    func testTableLockWhileUnknownStaysUnknown() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        _ = f.answers.handle(result: answerResult("unknown", seq), source: "A")
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 0)
        XCTAssertEqual(f.answers.awaitReconnect(source: nil), 0)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .unknown(sequence: seq))
    }

    /// 認証し直された・結果待ち: そのまま（送らない）
    func testTableOperableWhileSendingDoesNotSend() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        _ = f.submit("A~d1")
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").count, 1)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
    }

    /// 認証し直された・再接続待ち: 1通送って結果待ちになる
    func testTableOperableWhileAwaitingSendsOnceAndWaits() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        _ = f.submit("A~d1")
        try await f.drop("A")
        _ = f.answers.awaitReconnect(source: "A")
        try await f.reconnectHandshake("A")
        try await f.authenticate("A")
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").count, 2)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
    }

    /// 認証し直された・再接続待ち・列に積めない: 再接続待ちのまま（送れたことにしない）
    func testTableOperableWhileAwaitingRefusedStaysAwaiting() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        _ = f.submit("A~d1")
        try await f.drop("A")
        _ = f.answers.awaitReconnect(source: "A")
        try await f.reconnectHandshake("A")
        try await f.authenticate("A")
        f.current("A").setAccepts(false)
        f.answers.operable(source: "A")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .awaitingReconnect)
        f.current("A").setAccepts(true)
        f.answers.operable(source: "A")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
    }

    /// 認証し直された・確認待ち: 送らない
    func testTableOperableWhileUnknownDoesNotSend() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        _ = f.answers.handle(result: answerResult("unknown", seq), source: "A")
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").count, 1)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .unknown(sequence: seq))
    }

    /// 保存状態を確認・結果待ち: 押せない（false。何も送らない）
    func testTableRetryWhileSendingIsRefused() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        XCTAssertFalse(f.answers.retryUnknown(sequence: seq))
        XCTAssertEqual(f.sentAnswers("A").count, 1)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
    }

    /// 保存状態を確認・再接続待ち: 押せない（false。何も送らない）
    func testTableRetryWhileAwaitingReconnectIsRefused() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        try await f.drop("A")
        _ = f.answers.awaitReconnect(source: "A")
        XCTAssertFalse(f.answers.retryUnknown(sequence: seq))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .awaitingReconnect)
    }

    /// 保存状態を確認・確認待ち・列に積めない: 確認待ちのまま false。積めたら結果待ちに戻って true（1通）
    func testTableRetryWhileUnknownSendsOnlyWhenQueueAccepts() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        _ = f.answers.handle(result: answerResult("unknown", seq), source: "A")
        f.current("A").setAccepts(false)
        XCTAssertFalse(f.answers.retryUnknown(sequence: seq))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .unknown(sequence: seq))
        f.current("A").setAccepts(true)
        XCTAssertTrue(f.answers.retryUnknown(sequence: seq))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
        let sent = f.sentAnswers("A")
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0].serialized(), sent[1].serialized(), "確認し直しも1回目と1バイトも違わない")
    }

    /// 一覧から消えた（E13a）・結果待ち・再接続待ち: 残す（結果を待つ）
    func testTableReconcileKeepsSendingAndAwaitingReconnect() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1", "d2"])
        _ = f.submit("A~d1", text: "待つ")
        f.current("A").setAccepts(false)
        _ = f.submit("A~d2", text: "再接続")
        XCTAssertEqual(f.answers.reconcile(source: "A", remaining: []), 0)
        XCTAssertEqual(f.answers.status(for: "A~d2"), .awaitingReconnect)
        XCTAssertEqual(f.answers.draft(for: "A~d2").text, "再接続")
        XCTAssertEqual(f.answers.pendingCount, 2)
        XCTAssertNotNil(f.answers.submittedDecision(for: "A~d1"))
    }

    /// 一覧から消えた（E13a）・確認待ち: 解いて、送信待ちと下書きを消し、解いた数を返す
    func testTableReconcileResolvesUnknown() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1", text: "消える")
        _ = f.answers.handle(result: answerResult("unknown", seq), source: "A")
        XCTAssertEqual(f.answers.reconcile(source: "A", remaining: []), 1)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .idle)
        XCTAssertEqual(f.answers.draft(for: "A~d1"), Draft())
        XCTAssertNil(f.answers.submittedDecision(for: "A~d1"))
        XCTAssertEqual(f.answers.pendingCount, 0)
    }

    /// 取り消し・PC を消した・operate rejected・接続を作れなかった・結果待ち: 捨てる（数を返す）
    func testTableDiscardAllWhileSending() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        _ = f.submit("A~d1")
        XCTAssertEqual(f.answers.discardAll(source: "A"), 1)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .idle)
        XCTAssertEqual(f.answers.pendingCount, 0)
    }

    /// 取り消し・…・再接続待ち: 捨てる。復旧しても送り直さない
    func testTableDiscardAllWhileAwaitingReconnectDoesNotResend() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        _ = f.submit("A~d1")
        try await f.drop("A")
        _ = f.answers.awaitReconnect(source: "A")
        XCTAssertEqual(f.answers.discardAll(source: "A"), 1)
        try await f.reconnectHandshake("A")
        try await f.authenticate("A")
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").count, 1, "捨てた後は送らない")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .idle)
    }

    /// 取り消し・…・確認待ち: 確認待ちも含めて捨てる
    func testTableDiscardAllWhileUnknownDropsIt() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        _ = f.answers.handle(result: answerResult("unknown", seq), source: "A")
        XCTAssertEqual(f.answers.discardAll(source: "A"), 1)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .idle)
        XCTAssertEqual(f.answers.pendingCount, 0)
    }

    // MARK: 結果の受け入れと戻り値（AnswerOutcome）

    /// 7つの結果と、知らない status の文・戻り値・toast。同じ結果の2回目は nil
    func testOutcomesForEachResultStatus() async throws {
        let cases: [(String, AnswerOutcome, AnswerStatus, String)] = [
            ("answered", .answered, .answered, "回答しました"),
            ("answered_elsewhere", .answeredElsewhere, .idle, "ほかの窓口で回答されました"),
            ("cancelled", .cancelled, .idle, "判断待ちは取り消されました"),
            ("expired", .expired, .idle, "判断待ちは期限切れです"),
        ]
        for (status, outcome, after, toast) in cases {
            let f = AnswerFixture()
            try await f.addOperablePC("A", decisions: ["d1"])
            let seq = f.submit("A~d1")
            XCTAssertEqual(f.answers.handle(result: answerResult(status, seq), source: "A"), outcome, status)
            XCTAssertEqual(f.answers.status(for: "A~d1"), after, status)
            XCTAssertEqual(f.answers.pendingCount, 0, status)
            XCTAssertEqual(outcome.toast, toast, status)
            XCTAssertNil(f.answers.handle(result: answerResult(status, seq), source: "A"), "2回目は nil: \(status)")
        }
    }

    /// 失敗・そのほか: PC の文。文が無い・型が違う・空なら「回答できませんでした」。知らない status も同じ
    func testFailedAndUnknownStatusTextFallsBack() async throws {
        let messages: [(JSONValue?, String)] = [
            (.string("PC の文"), "PC の文"),
            (nil, "回答できませんでした"),
            (.string(""), "回答できませんでした"),
            (.int(5), "回答できませんでした"),
            (.null, "回答できませんでした"),
        ]
        for (message, text) in messages {
            let f = AnswerFixture()
            try await f.addOperablePC("A", decisions: ["d1"])
            let seq = f.submit("A~d1")
            XCTAssertEqual(f.answers.handle(result: answerResult("failed", seq, message: message), source: "A"), .failed(text))
            XCTAssertEqual(f.answers.status(for: "A~d1"), .failed(text))
            XCTAssertEqual(f.answers.pendingCount, 0)
        }
        // 知らない status（文字列・数字の型違い）は failed と同じに扱う
        for status in [JSONValue.string("みたことのない"), .int(3), .null] {
            let f = AnswerFixture()
            try await f.addOperablePC("A", decisions: ["d1"])
            let seq = f.submit("A~d1")
            let frame = cmsg("answer_result", ["sequence": .string(seq), "status": status])
            XCTAssertEqual(f.answers.handle(result: frame, source: "A"), .failed("回答できませんでした"))
            XCTAssertEqual(f.answers.pendingCount, 0)
        }
    }

    /// sequence 付きの error は、PC の文（無ければ「回答できませんでした」）。「PC 側: 」は付けない
    func testSequenceErrorIsFailedWithPCText() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        XCTAssertEqual(f.answers.handle(result: cmsg("error", ["sequence": .string(seq), "message": .string("判断待ちが見つかりません")]), source: "A"), .failed("判断待ちが見つかりません"))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .failed("判断待ちが見つかりません"))
    }

    /// 確認待ち（unknown）: 文は PC の文。無ければ「保存結果を確認できません」。詳細は「保存状態を確認」
    func testUnknownOutcomeTextAndStatus() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        XCTAssertEqual(f.answers.handle(result: answerResult("unknown", seq, message: .string("確かめて")), source: "A"), .unknown("確かめて"))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .unknown(sequence: seq))
        XCTAssertEqual(AnswerOutcome.unknown("保存結果を確認できません").toast, "保存結果を確認できません")
    }

    /// 確認待ちの2回目の unknown は nil（何も変えない）。続けて unknown のまま
    func testSecondUnknownIsNil() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        XCTAssertEqual(f.answers.handle(result: answerResult("unknown", seq), source: "A"), .unknown("保存結果を確認できません"))
        XCTAssertNil(f.answers.handle(result: answerResult("unknown", seq), source: "A"))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .unknown(sequence: seq))
    }

    /// SSH の再承認（reauth）: 送信待ちを解き、下書きは残し、状態は送っていない。送り直さない
    func testReauthKeepsDraftAndNeverResends() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1", options: ["o2"], text: "残す")
        XCTAssertEqual(f.answers.handle(result: answerResult("reauth", seq), source: "A"), .reauth("SSH の再承認が必要です"))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .idle)
        XCTAssertEqual(f.answers.pendingCount, 0)
        XCTAssertEqual(f.answers.draft(for: "A~d1").text, "残す")
        XCTAssertEqual(f.answers.draft(for: "A~d1").options, ["o2"])
        try await f.drop("A")
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 0)
        try await f.reconnectHandshake("A")
        try await f.authenticate("A")
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").count, 1, "再承認の後も送り直さない")
    }

    /// reauth の文は PC の文（無ければ「SSH の再承認が必要です」）
    func testReauthUsesPCText() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        XCTAssertEqual(f.answers.handle(result: answerResult("reauth", seq, message: .string("ssh で入り直して")), source: "A"), .reauth("ssh で入り直して"))
        XCTAssertEqual(AnswerOutcome.reauth("SSH の再承認が必要です").toast, "SSH の再承認が必要です")
    }

    /// 受け入れるのは、PC と sequence の両方が合ったときだけ。違えば nil で、何も変えない
    func testResultFromOtherPCOrOtherSequenceIsIgnored() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        try await f.addOperablePC("B", decisions: ["d1"], byte: 5)
        let seq = f.submit("A~d1", text: "A の回答")
        XCTAssertNil(f.answers.handle(result: answerResult("answered", seq), source: "B"))
        XCTAssertNil(f.answers.handle(result: answerResult("answered", "ちがう番号"), source: "A"))
        XCTAssertNil(f.answers.handle(result: cmsg("error", ["sequence": .string("ちがう番号"), "message": .string("x")]), source: "A"))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
        XCTAssertEqual(f.answers.draft(for: "A~d1").text, "A の回答")
        XCTAssertEqual(f.answers.pendingCount, 1)
    }

    /// PC から来た値の形が違う・欠けている・null のとき、sequence の無い error と、
    /// 3つのどれにも当たらない結果は、何も変えず nil（捨てる・見ないで通さない）
    func testMalformedResultsAreIgnoredWithoutChange() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        let frames: [JSONValue] = [
            cmsg("error", ["message": .string("x")]),
            cmsg("error", ["sequence": .null, "message": .string("x")]),
            cmsg("error", ["sequence": .int(1), "message": .string("x")]),
            cmsg("error", ["sequence": .bool(true), "message": .string("x")]),
            cmsg("answer_result", ["status": .string("answered")]),
            cmsg("answer_result", ["sequence": .null, "status": .string("answered")]),
            cmsg("answer_result", ["sequence": .int(-1), "status": .string("answered")]),
            cmsg("something_else", ["sequence": .string(seq), "status": .string("answered")]),
            .string("answer_result"),
            .null,
            .array([]),
        ]
        for frame in frames {
            XCTAssertNil(f.answers.handle(result: frame, source: "A"), "\(frame)")
        }
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
        XCTAssertEqual(f.answers.pendingCount, 1)
    }

    /// 回答の結果が2回来ても、2回目は送信待ちがもう無いので nil
    func testRepeatedAnsweredIsNilSecondTime() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        XCTAssertEqual(f.answers.handle(result: answerResult("answered", seq), source: "A"), .answered)
        XCTAssertNil(f.answers.handle(result: answerResult("answered", seq), source: "A"))
    }

    /// 結果（answered）の後: 鍵・下書きの変更・つなぎ直しでは消えず、submit は nil。一覧から消えたら .idle
    func testAnsweredSurvivesLocksAndDraftChangesUntilReconcile() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1", text: "x")
        XCTAssertEqual(f.answers.handle(result: answerResult("answered", seq), source: "A"), .answered)
        f.answers.setDraft(Draft(text: "書き換え"), for: "A~d1")
        f.answers.discardDrafts(source: "A")
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 0)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .answered)
        XCTAssertNil(f.answers.submit(decision: f.decision("A~d1")))
        XCTAssertEqual(f.sentAnswers("A").count, 1)
        XCTAssertEqual(f.answers.reconcile(source: "A", remaining: ["A~d1"]), 0)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .answered)
        XCTAssertEqual(f.answers.reconcile(source: "A", remaining: []), 0)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .idle)
    }

    /// 判断待ちが一覧から消えた（unknown の結果を受けた後）の文
    func testEndedUnknownToast() {
        XCTAssertEqual(AnswerOutcome.endedUnknown.toast, "判断待ちは終わりました。この端末の回答が使われたかは、PC で確かめてください")
    }

    // MARK: 失敗の後・下書きの扱い

    /// 送った後に下書きを変えてから遅れて失敗: 下書きは変えた後のもの。status は .failed、setDraft で .idle に戻る
    func testFailureAfterDraftChangeKeepsChangedDraft() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1", text: "最初")
        f.answers.setDraft(Draft(text: "変えた後"), for: "A~d1")
        XCTAssertEqual(f.answers.handle(result: answerResult("failed", seq, message: .string("失敗")), source: "A"), .failed("失敗"))
        XCTAssertEqual(f.answers.draft(for: "A~d1").text, "変えた後")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .failed("失敗"))
        f.answers.setDraft(Draft(text: "次"), for: "A~d1")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .idle)
    }

    /// 鍵で消した後に遅れて失敗: 下書きは空のまま（コメントも画像も出てこない）。status は .failed
    func testFailureAfterLockDoesNotRestoreDraft() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1", options: ["o1"], text: "コメント", images: [Data([1, 2, 3])])
        try await f.drop("A")
        f.answers.discardDrafts(source: "A")
        _ = f.answers.awaitReconnect(source: "A")
        XCTAssertEqual(f.answers.handle(result: answerResult("failed", seq, message: .string("遅れた失敗")), source: "A"), .failed("遅れた失敗"))
        XCTAssertEqual(f.answers.draft(for: "A~d1"), Draft())
        XCTAssertEqual(f.answers.status(for: "A~d1"), .failed("遅れた失敗"))
    }

    /// 鍵の片付け（discardDrafts）は、その PC の失敗の文を捨てる（PC が返した文を、鍵がかかった後に残さない）。
    /// ほかの PC の文は残し、nil（全部の PC）のときは全部捨てる。.answered は、鍵の片付けで消さない
    func testLockDropsFailedTextOfThatPCOnly() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        try await f.addOperablePC("B", decisions: ["d2"])
        let seqA = f.submit("A~d1")
        _ = f.answers.handle(result: answerResult("failed", seqA, message: .string("PC A の失敗の文")), source: "A")
        let seqB = f.submit("B~d2")
        _ = f.answers.handle(result: answerResult("failed", seqB, message: .string("PC B の失敗の文")), source: "B")
        f.answers.discardDrafts(source: "A")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .idle, "鍵をかけた PC の失敗の文は、残らない")
        XCTAssertEqual(f.answers.status(for: "B~d2"), .failed("PC B の失敗の文"), "ほかの PC の文には触らない")
        f.answers.discardDrafts(source: nil)
        XCTAssertEqual(f.answers.status(for: "B~d2"), .idle, "nil（全部の PC）の片付けでは、全部捨てる")
    }

    /// 片付けの戻り値は、送らずに残っていた下書きを捨てた PC だけ。空の下書きの PC・送信待ちだけの PC は入らない
    func testDiscardDraftsReportsOnlyPCsWithUnsentDraft() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        try await f.addOperablePC("B", decisions: ["d2"])
        try await f.addOperablePC("C", decisions: ["d3"])
        var written = Draft()
        written.text = "書きかけ"
        f.answers.setDraft(written, for: "A~d1")
        f.answers.setDraft(Draft(), for: "C~d3")   // 空の下書き
        _ = f.submit("B~d2")                       // 送った（送信待ち）。下書きは無い
        let dropped = f.answers.discardDrafts(source: nil)
        XCTAssertEqual(dropped, ["A"], "書きかけを捨てた PC だけが入る")
    }

    /// 失敗の文を捨てた後も、.answered は残る（開き直した後にもう一度押せない）
    func testLockKeepsAnsweredWhileDroppingFailedText() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1", "d2"])
        let seqOK = f.submit("A~d1")
        XCTAssertEqual(f.answers.handle(result: answerResult("answered", seqOK), source: "A"), .answered)
        let seqNG = f.submit("A~d2")
        _ = f.answers.handle(result: answerResult("failed", seqNG, message: .string("失敗")), source: "A")
        f.answers.discardDrafts(source: "A")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .answered)
        XCTAssertEqual(f.answers.status(for: "A~d2"), .idle)
    }

    /// 状態の移り方: 送る前 .idle → 送った後 .sending → 切れた後 .awaitingReconnect → 確認待ちの結果の後 .unknown
    func testStatusStepsThroughSendDropAndUnknown() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        XCTAssertEqual(f.answers.status(for: "A~d1"), .idle)
        let seq = f.submit("A~d1")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
        try await f.drop("A")
        _ = f.answers.awaitReconnect(source: "A")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .awaitingReconnect)
        try await f.reconnectHandshake("A")
        try await f.authenticate("A")
        f.answers.operable(source: "A")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
        _ = f.answers.handle(result: answerResult("unknown", seq), source: "A")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .unknown(sequence: seq))
    }

    /// 確認待ち: もう一度 unknown を受けても2回目は nil。保存状態の確認で送り直し、結果 answered で .answered
    func testUnknownThenRetryThenAnswered() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1", text: "x")
        XCTAssertEqual(f.answers.handle(result: answerResult("unknown", seq), source: "A"), .unknown("保存結果を確認できません"))
        XCTAssertTrue(f.answers.retryUnknown(sequence: seq))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
        XCTAssertEqual(f.answers.handle(result: answerResult("answered", seq), source: "A"), .answered)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .answered)
        XCTAssertEqual(f.sentAnswers("A").count, 2)
    }

    /// 確認待ちの間は、切れても・認証し直されても送らない（保存状態を確認で、利用者が押したときだけ）
    func testUnknownIsNotResentOnReconnect() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        _ = f.answers.handle(result: answerResult("unknown", seq), source: "A")
        try await f.drop("A")
        XCTAssertEqual(f.answers.awaitReconnect(source: nil), 0)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .unknown(sequence: seq))
        try await f.reconnectHandshake("A")
        try await f.authenticate("A")
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").count, 1)
    }

    /// 確認待ち: 送る列に積めなければ、確認待ちのまま。遅れて届いた answered は受け入れない。積めたら結果待ちに戻り、そこから受け入れる
    func testUnknownLateAnsweredIsNotAcceptedUntilRetrySent() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        _ = f.answers.handle(result: answerResult("unknown", seq), source: "A")
        f.current("A").setAccepts(false)
        XCTAssertFalse(f.answers.retryUnknown(sequence: seq))
        XCTAssertNil(f.answers.handle(result: answerResult("answered", seq), source: "A"))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .unknown(sequence: seq))
        f.current("A").setAccepts(true)
        XCTAssertTrue(f.answers.retryUnknown(sequence: seq))
        XCTAssertEqual(f.answers.handle(result: answerResult("answered", seq), source: "A"), .answered)
    }

    /// 確認待ち: 結果が来ないうちに送り直しても、結果が来るまでに送るのは 1回目と同じバイト列だけ
    func testUnknownKeepsSameSequenceAfterRetry() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1", options: ["o3", "o1"], text: "同じ")
        _ = f.answers.handle(result: answerResult("unknown", seq), source: "A")
        XCTAssertTrue(f.answers.retryUnknown(sequence: seq))
        let sent = f.sentAnswers("A")
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0].serialized(), sent[1].serialized())
        XCTAssertEqual(sent[1].string("sequence"), seq)
    }

    /// sequence の無い error・null の error・型の違う sequence・別の PC の結果は、送信待ちを変えない
    func testErrorWithoutUsableSequenceChangesNothing() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        try await f.addOperablePC("B", decisions: ["d1"], byte: 5)
        let seq = f.submit("A~d1", text: "x")
        XCTAssertNil(f.answers.handle(result: cmsg("error", ["message": .string("判断待ちが見つかりません")]), source: "A"))
        XCTAssertNil(f.answers.handle(result: cmsg("error", ["sequence": .null, "message": .string("operate required")]), source: "A"))
        XCTAssertNil(f.answers.handle(result: cmsg("error", ["sequence": .int(7), "message": .string("x")]), source: "A"))
        XCTAssertNil(f.answers.handle(result: cmsg("error", ["sequence": .string(seq), "message": .string("x")]), source: "B"))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
        XCTAssertEqual(f.answers.draft(for: "A~d1").text, "x")
    }

    // MARK: 後片付け（下書き・送った時の判断待ち・reconcile・discardAll）

    /// 送信待ちが残っていても、鍵の片付け（discardDrafts）では、送った時の判断待ちの中身は消える。一つ目は pendingCount が変わらない
    func testDiscardDraftsClearsSubmittedDecisionButKeepsPending() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        _ = f.submit("A~d1", text: "x")
        XCTAssertNotNil(f.answers.submittedDecision(for: "A~d1"))
        f.answers.discardDrafts(source: "A")
        XCTAssertEqual(f.answers.pendingCount, 1)
        XCTAssertNil(f.answers.submittedDecision(for: "A~d1"))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
    }

    /// 再接続待ち（①）では、送った時の判断待ちの中身は残る
    func testAwaitReconnectKeepsSubmittedDecision() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        _ = f.submit("A~d1", text: "x")
        _ = f.answers.awaitReconnect(source: "A")
        XCTAssertEqual(f.answers.submittedDecision(for: "A~d1")?.id, "A~d1")
    }

    /// 1つ数える（A11）: 新しく再接続待ちに変わった数だけを返す
    func testAwaitReconnectReturnsNewlyWaitingCount() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1", "d2"])
        _ = f.submit("A~d1")
        _ = f.submit("A~d2")
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 2)
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 0)
    }

    /// 裏へ回る（片付け③: awaitReconnect(source: nil)）→ 認証し直し: 1回目と同じバイト列が1通。もう一度 operable を呼んでも増えない
    func testBackgroundLockThenOperableSendsOnceWithSameBytes() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        _ = f.submit("A~d1", text: "裏へ")
        let first = f.sentAnswers("A")[0]
        try await f.drop("A")
        XCTAssertEqual(f.answers.awaitReconnect(source: nil), 1)
        try await f.reconnectHandshake("A")
        try await f.authenticate("A")
        f.answers.operable(source: "A")
        f.answers.operable(source: "A")
        let sent = f.sentAnswers("A")
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[1].serialized(), first.serialized())
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
    }

    /// 認証し直したときに、前の回答が送れなければ、後の回答を追い越して送らない（固めた順を崩さない）
    func testResendStopsAtFirstRefusalToKeepOrder() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["big", "small"])
        let sBig = f.submit("A~big", images: [Data(repeating: 7, count: 46_000)])
        let sSmall = f.submit("A~small", text: "小")
        try await f.drop("A")
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 2)
        try await f.reconnectHandshake("A")
        try await f.authenticate("A")
        f.current("A").setOperable(false)   // 門が閉じている: 60,000 バイト以上の通だけ断られる
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").count, 2, "大きい通が断られた後、小さい通は送らない")
        XCTAssertEqual(f.answers.status(for: "A~small"), .awaitingReconnect)
        f.current("A").setOperable(true)
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").suffix(2).map { $0.string("sequence") }, [sBig, sSmall])
        XCTAssertEqual(f.answers.status(for: "A~small"), .sending)
    }

    /// 切れた・鍵がかかった（片付け）は、その PC の送信待ちだけを変える。ほかの PC の結果待ちは変わらない
    func testAwaitReconnectLeavesOtherPCSendingAlone() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        try await f.addOperablePC("B", decisions: ["d1"], byte: 5)
        _ = f.submit("A~d1")
        let sb = f.submit("B~d1")
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 1)
        XCTAssertEqual(f.answers.status(for: "B~d1"), .sending)
        XCTAssertEqual(f.answers.handle(result: answerResult("answered", sb), source: "B"), .answered)
    }

    /// 下書きの片付け: 指定の PC の分だけ空になり、もう一方の PC は残る。nil は全部。送信待ちの数は変わらない
    func testDiscardDraftsIsPerPC() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        try await f.addOperablePC("B", decisions: ["d1"], byte: 5)
        f.answers.setDraft(Draft(text: "A の下書き"), for: "A~d1")
        f.answers.setDraft(Draft(text: "B の下書き"), for: "B~d1")
        f.answers.discardDrafts(source: "B")
        XCTAssertEqual(f.answers.draft(for: "B~d1"), Draft())
        XCTAssertEqual(f.answers.draft(for: "A~d1").text, "A の下書き")
        XCTAssertEqual(f.answers.pendingCount, 0)
        f.answers.discardDrafts(source: nil)
        XCTAssertEqual(f.answers.draft(for: "A~d1"), Draft())
    }

    /// discardAll は、その PC の分だけ（確認待ちも含めて）捨てて、数を返す。ほかの PC の送信待ちには触らない
    func testDiscardAllIsPerPCAndCounts() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1", "d2"])
        try await f.addOperablePC("B", decisions: ["d1"], byte: 5)
        let seq = f.submit("A~d1")
        _ = f.submit("A~d2")
        _ = f.submit("B~d1")
        _ = f.answers.handle(result: answerResult("unknown", seq), source: "A")
        XCTAssertEqual(f.answers.discardAll(source: "A"), 2)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .idle)
        XCTAssertEqual(f.answers.status(for: "B~d1"), .sending)
        XCTAssertEqual(f.answers.pendingCount, 1)
        XCTAssertEqual(f.answers.discardAll(source: "A"), 0)
    }

    /// 一覧の整理（reconcile）: 送信待ちが無いものの下書き・表示用の状態を消す。3通り（下書きだけ・再承認で残した下書き・失敗の後の下書き）
    func testReconcileClearsDraftsAndStatusWithoutPending() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1", "d2", "d3"])
        f.answers.setDraft(Draft(text: "下書きだけ"), for: "A~d1")
        let seq2 = f.submit("A~d2", text: "再承認")
        _ = f.answers.handle(result: answerResult("reauth", seq2), source: "A")
        let seq3 = f.submit("A~d3", text: "失敗")
        _ = f.answers.handle(result: answerResult("failed", seq3, message: .string("失敗")), source: "A")
        XCTAssertEqual(f.answers.reconcile(source: "A", remaining: []), 0)
        XCTAssertEqual(f.answers.draft(for: "A~d1"), Draft())
        XCTAssertEqual(f.answers.draft(for: "A~d2"), Draft())
        XCTAssertEqual(f.answers.draft(for: "A~d3"), Draft())
        XCTAssertEqual(f.answers.status(for: "A~d3"), .idle)
        XCTAssertEqual(f.answers.status(for: "A~d2"), .idle)
    }

    /// reconcile は、その PC の、remaining に無いものだけを変える。送信中の回答は残し、確認待ちは解いて数える
    func testReconcileIsPerPCAndKeepsRemainingAndSending() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["x", "y", "w", "v"])
        try await f.addOperablePC("B", decisions: ["z"], byte: 5)
        let sx = f.submit("A~x")
        let sy = f.submit("A~y")
        _ = f.submit("A~w", text: "送信中")
        f.answers.setDraft(Draft(text: "v の下書き"), for: "A~v")
        f.answers.setDraft(Draft(text: "B の下書き"), for: "B~z")
        _ = f.answers.handle(result: answerResult("unknown", sx), source: "A")
        _ = f.answers.handle(result: answerResult("unknown", sy), source: "A")
        XCTAssertEqual(f.answers.reconcile(source: "A", remaining: ["A~x"]), 1)
        XCTAssertEqual(f.answers.status(for: "A~x"), .unknown(sequence: sx))
        XCTAssertEqual(f.answers.status(for: "A~y"), .idle)
        XCTAssertEqual(f.answers.draft(for: "A~y"), Draft())
        XCTAssertEqual(f.answers.status(for: "A~w"), .sending)
        XCTAssertEqual(f.answers.draft(for: "A~w").text, "送信中")
        XCTAssertEqual(f.answers.draft(for: "A~v"), Draft())
        XCTAssertEqual(f.answers.draft(for: "B~z").text, "B の下書き")
        XCTAssertEqual(f.answers.pendingCount, 2)
    }

    /// 1件だけの整理: 結果待ち・再接続待ちは残し、確認待ちは解いて true、送信待ちの無い物は下書きと状態を消して false。ほかの判断待ちには触らない
    func testEndRemovedTouchesOnlyThatDecision() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["u", "s", "w", "d", "other"])
        let su = f.submit("A~u", text: "確認待ち")
        _ = f.answers.handle(result: answerResult("unknown", su), source: "A")
        _ = f.submit("A~s", text: "送信中")
        f.current("A").setAccepts(false)
        _ = f.submit("A~w", text: "再接続待ち")
        f.answers.setDraft(Draft(text: "下書きだけ"), for: "A~d")
        f.answers.setDraft(Draft(text: "ほか"), for: "A~other")
        XCTAssertFalse(f.answers.endRemoved(id: "A~s"))
        XCTAssertEqual(f.answers.status(for: "A~s"), .sending)
        XCTAssertFalse(f.answers.endRemoved(id: "A~w"))
        XCTAssertEqual(f.answers.status(for: "A~w"), .awaitingReconnect)
        XCTAssertFalse(f.answers.endRemoved(id: "A~d"))
        XCTAssertEqual(f.answers.draft(for: "A~d"), Draft())
        XCTAssertTrue(f.answers.endRemoved(id: "A~u"))
        XCTAssertEqual(f.answers.status(for: "A~u"), .idle)
        XCTAssertEqual(f.answers.draft(for: "A~u"), Draft())
        XCTAssertEqual(f.answers.pendingCount, 2)
        XCTAssertEqual(f.answers.draft(for: "A~other").text, "ほか")
    }

    /// 結果がどの判断待ちの物かは、PC と sequence の両方で見分ける（sequence の無い物・別の PC の物は nil）
    func testDecisionIdOfResultMatchesSourceAndSequence() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["x", "y"])
        let sx = f.submit("A~x"), sy = f.submit("A~y")
        XCTAssertEqual(f.answers.decisionId(ofResult: answerResult("answered", sx), source: "A"), "A~x")
        XCTAssertEqual(f.answers.decisionId(ofResult: answerResult("answered", sy), source: "A"), "A~y")
        XCTAssertNil(f.answers.decisionId(ofResult: answerResult("answered", sx), source: "B"))
        XCTAssertNil(f.answers.decisionId(ofResult: .object(["type": .string("answer_result")]), source: "A"))
        XCTAssertNil(f.answers.decisionId(ofResult: .object(["type": .string("answer_result"), "sequence": .int(1)]), source: "A"))
    }

    /// 答えた後の結果の整理: 送信待ちの無い answered の表示用の状態は、一覧から消えたら .idle に戻る（ほかの PC は残る）
    func testReconcileClearsAnsweredStatusOnlyForItsPC() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        try await f.addOperablePC("B", decisions: ["d1"], byte: 5)
        let sa = f.submit("A~d1")
        let sb = f.submit("B~d1")
        _ = f.answers.handle(result: answerResult("answered", sa), source: "A")
        _ = f.answers.handle(result: answerResult("answered", sb), source: "B")
        XCTAssertEqual(f.answers.reconcile(source: "A", remaining: []), 0)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .idle)
        XCTAssertEqual(f.answers.status(for: "B~d1"), .answered)
    }

    // MARK: 選択肢・失敗の文・later

    /// 選んだ順に関わらず、判断待ちの選択肢の並びの順。一覧に無い選択肢は後ろへ付ける（捨てない）
    func testOptionsFollowListOrderAndKeepUnknownAtEnd() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        _ = f.submit("A~d1", options: ["o3", "zz", "o1"])
        let options = f.sentAnswers("A")[0]["options"]
        XCTAssertEqual(options, .array([.string("o1"), .string("o3"), .string("zz")]))
    }

    /// later: 操作できるとき、積めたら true で1通。積めなければ false。操作できなければ false で何も出ない
    func testLaterSendsOnceWhenOperable() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        XCTAssertTrue(f.answers.later(decision: f.decision("A~d1")))
        XCTAssertEqual(f.sentLaters("A").count, 1)
        XCTAssertEqual(f.sentLaters("A")[0].string("id"), "d1")
    }

    func testLaterIsFalseWhenQueueRefuses() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        f.current("A").setAccepts(false)
        XCTAssertFalse(f.answers.later(decision: f.decision("A~d1")))
        XCTAssertEqual(f.sentLaters("A").count, 0)
    }

    func testLaterIsFalseWhenNotOperable() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let old = f.decision("A~d1")
        try await f.drop("A")
        try await f.reconnectHandshake("A")
        XCTAssertFalse(f.answers.later(decision: old))
        XCTAssertEqual(f.sentLaters("A").count, 0)
    }

    /// 60,000 バイト以上の回答と同じく、submit の時点で送れなかったら、結果待ちにせず再接続待ちで残す（固めた値は同じ）
    func testSubmitRefusedFreezesValueForLaterResend() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        f.current("A").setAccepts(false)
        let seq = f.submit("A~d1", text: "固める")
        f.current("A").setAccepts(true)
        try await f.drop("A")
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 0, "切れた時に、もう待っている物は数えない")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .awaitingReconnect)
        try await f.reconnectHandshake("A")
        try await f.authenticate("A")
        f.answers.operable(source: "A")
        XCTAssertEqual(f.sentAnswers("A").map { $0.string("sequence") }, [seq])
    }

    /// 送信中の下書きの変更は拒まない（canEdit は画面の側。ここでは状態が変わらないことを見る）
    func testSetDraftWhileSendingDoesNotChangeStatus() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        _ = f.submit("A~d1")
        f.answers.setDraft(Draft(text: "送信中の変更"), for: "A~d1")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
        XCTAssertEqual(f.answers.draft(for: "A~d1").text, "送信中の変更")
    }

    /// 最終の結果（answered・answered_elsewhere・cancelled・expired）は、送信待ちと下書きを消す。ほかの下書き・ほかの PC の下書き・
    /// source か sequence が違う結果では消えない
    func testFinalResultsClearTheDraftButNotOthers() async throws {
        let full = Draft(options: ["o2"], text: "コメント", images: [Data([1, 2])], groupChoice: ["g": "x"])
        for status in ["answered", "answered_elsewhere", "cancelled", "expired"] {
            let f = AnswerFixture()
            try await f.addOperablePC("A", decisions: ["d1", "d2"])
            try await f.addOperablePC("B", decisions: ["d1"], byte: 5)
            f.answers.setDraft(full, for: "A~d2")
            f.answers.setDraft(full, for: "B~d1")
            let seq = f.submit("A~d1", options: full.options, text: full.text, images: full.images)
            f.answers.setDraft(full, for: "A~d1")
            XCTAssertNotNil(f.answers.handle(result: answerResult(status, seq), source: "A"), status)
            XCTAssertEqual(f.answers.draft(for: "A~d1"), Draft(), "\(status): 最終の結果で下書きが消える")
            XCTAssertEqual(f.answers.draft(for: "A~d2"), full, "\(status): 同じ PC のほかの判断待ちは残る")
            XCTAssertEqual(f.answers.draft(for: "B~d1"), full, "\(status): ほかの PC は残る")
            XCTAssertEqual(f.answers.pendingCount, 0, status)
        }
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1", options: ["o2"], text: "消える", images: [Data([1])])
        let changed = Draft(text: "送った後に変えた")
        f.answers.setDraft(changed, for: "A~d1")
        XCTAssertEqual(f.answers.handle(result: answerResult("answered", seq), source: "A"), .answered)
        XCTAssertEqual(f.answers.draft(for: "A~d1"), Draft(), "送った後に変えた下書きも空になる")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .answered)
        XCTAssertNil(f.answers.submit(decision: f.decision("A~d1")))
    }

    /// 合わない結果（PC か sequence が違う）では、下書きも送信待ちも消えない
    func testFinalResultWithWrongSourceOrSequenceKeepsDraft() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        try await f.addOperablePC("B", decisions: ["d1"], byte: 5)
        let full = Draft(options: ["o1"], text: "残る", images: [Data([9])], groupChoice: ["g": "y"])
        let seq = f.submit("A~d1", options: full.options, text: full.text, images: full.images)
        f.answers.setDraft(full, for: "A~d1")
        XCTAssertNil(f.answers.handle(result: answerResult("answered", seq), source: "B"))
        XCTAssertNil(f.answers.handle(result: answerResult("expired", "ちがう番号"), source: "A"))
        XCTAssertEqual(f.answers.draft(for: "A~d1"), full)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
        XCTAssertEqual(f.answers.pendingCount, 1)
    }

    /// 選択肢の比べ方: 合成済みの文字（é）と、結合文字の並び（e + 結合のアクセント）は、別の id。Swift の == では同じに見えるので、UTF-16 で比べる
    func testOptionIdsAreComparedByCodeUnitsNotCharacters() async throws {
        let composed = "\u{00E9}"
        let decomposed = "e\u{0301}"
        func scalars(_ v: JSONValue?) -> [[UInt16]] {
            (v?.arrayValue ?? []).map { Array(($0.stringValue ?? "").utf16) }
        }
        let cases: [([String], [String])] = [
            ([decomposed, composed], [composed, decomposed]),   // 両方選ぶと両方が、並びの順で出る
            ([decomposed], [decomposed]),                       // 片方だけ選ぶと、その片方だけ
            ([composed], [composed]),
        ]
        for (chosen, expected) in cases {
            let f = AnswerFixture()
            try await f.addOperablePC("A", decisions: ["d1"], options: [composed, decomposed, "o3"])
            _ = f.submit("A~d1", options: chosen)
            let got = scalars(f.sentAnswers("A")[0]["options"])
            XCTAssertEqual(got, expected.map { Array($0.utf16) }, "選んだ: \(chosen)")
        }
    }

    /// 選択肢が多くても、比べる回数は選択肢の数に比例する（20,000 件を全部選んで1秒以内、並びは一覧の順のまま）
    func testManyOptionsAllChosenIsFastAndKeepsListOrder() async throws {
        let ids = (0..<20_000).map { "opt\($0)" }
        let listed = Array(ids.reversed())
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"], options: listed)
        f.answers.setDraft(Draft(options: ids), for: "A~d1")
        let start = cpuNow()
        let seq = f.answers.submit(decision: f.decision("A~d1"))
        let elapsed = cpuNow() - start
        XCTAssertNotNil(seq)
        XCTAssertLessThan(elapsed, .seconds(1), "submit が1秒を超えた: \(elapsed)")
        let got = f.sentAnswers("A")[0]["options"]?.arrayValue?.compactMap { $0.stringValue } ?? []
        XCTAssertEqual(got, listed, "並びは一覧の順（この試験では逆順に並べた一覧）")
    }

    /// 閲覧のみの判断待ち（切れた後に残した表示）は、PC が操作できても、回答も later もできない（見出しだけ・閲覧のみの判定）
    func testReadOnlyDecisionCannotBeAnsweredEvenWhenOperable() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        try await f.drop("A")
        try await f.reconnectHandshake("A")
        try await f.authenticate("A")
        let d = f.decision("A~d1")
        XCTAssertTrue(d.readOnly, "試験の前提: 切れた後は閲覧のみで残る")
        XCTAssertNil(f.answers.submit(decision: d))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .idle, "閲覧のみの間は、空の下書きでも状態を変えない（失敗の文も出さない）")
        f.answers.setDraft(Draft(options: ["o1"]), for: "A~d1")   // 送る中身が有っても、閲覧のみは送らない
        XCTAssertNil(f.answers.submit(decision: d), "閲覧のみは、選択肢を入れても送らない")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .idle)
        XCTAssertFalse(f.answers.later(decision: d))
        XCTAssertEqual(f.answers.pendingCount, 0)
        XCTAssertEqual(f.sentAnswers("A").count, 0)
        XCTAssertEqual(f.sentLaters("A").count, 0)
    }

    /// 保存状態の確認は、PC が操作できていないとき（握手だけ）は送らない（false。確認待ちのまま）
    func testRetryUnknownRefusedWhenNotOperableEvenIfQueueAccepts() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1")
        _ = f.answers.handle(result: answerResult("unknown", seq), source: "A")
        try await f.drop("A")
        try await f.reconnectHandshake("A")
        XCTAssertFalse(f.answers.retryUnknown(sequence: seq))
        XCTAssertEqual(f.sentAnswers("A").count, 1, "握手だけの接続には送らない")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .unknown(sequence: seq))
    }

    /// 同じ判断待ちで、送る前の状態の確認: 下書きが無ければ idle・空の Draft
    func testInitialStateIsIdleWithEmptyDraft() {
        let answers = AnswerTracker(connections: ConnectionManager(links: FakeLinks(), store: DecisionStore(), clock: FakeClock()))
        XCTAssertEqual(answers.status(for: "A~d1"), .idle)
        XCTAssertEqual(answers.draft(for: "A~d1"), Draft())
        XCTAssertEqual(answers.pendingCount, 0)
        XCTAssertNil(answers.submittedDecision(for: "A~d1"))
    }

    // MARK: 送る中身（送る時と、画面の要約が同じ値を使う）

    /// コメントを書けない判断待ちでは、送る中身のコメントと写真を外す。下書きには残す
    func testPayloadDropsTextAndImagesWhenTextIsNotAllowed() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        f.current("A").emit(.message(cmsg("snapshot", answerPayload(["d1"], allowText: false))))
        try await f.rig.until { !f.decision("A~d1").raw.bool("allow_text") }
        f.answers.setDraft(Draft(options: ["o2"], text: "はい", images: [Data([1])]), for: "A~d1")
        let payload = AnswerTracker.payload(draft: f.answers.draft(for: "A~d1"), decision: f.decision("A~d1"))
        XCTAssertEqual(payload.options, ["o2"])
        XCTAssertEqual(payload.text, "")
        XCTAssertEqual(payload.images, [])
        XCTAssertEqual(f.answers.draft(for: "A~d1").text, "はい", "下書きには残す")
    }

    /// 一覧に無い選択も捨てず、判断待ちの並びの後ろに、入れた順で付ける（同じ物は1つにする）
    func testPayloadKeepsUnlistedOptionsAtTheEnd() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let draft = Draft(options: ["o3", "x9", "o1", "x9"])
        let payload = AnswerTracker.payload(draft: draft, decision: f.decision("A~d1"))
        XCTAssertEqual(payload.options, ["o1", "o3", "x9"])
    }

    /// 送った通の選択肢・コメント・写真の数が、同じ下書きから作った中身と一致する
    func testSubmitSendsExactlyThePayload() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let draft = Draft(options: ["o2", "x9"], text: "はい", images: [Data([1]), Data([2])])
        let payload = AnswerTracker.payload(draft: draft, decision: f.decision("A~d1"))
        _ = f.submit("A~d1", options: ["o2", "x9"], text: "はい", images: [Data([1]), Data([2])])
        let sent = try XCTUnwrap(f.sentAnswers("A").first)
        XCTAssertEqual(sent.array("options").compactMap { $0.stringValue }, payload.options)
        XCTAssertEqual(sent.string("text"), payload.text)
        XCTAssertEqual(sent.array("images").count, payload.images.count)
    }

    // MARK: 下書きの有無（U0 の a）

    /// 下書きの中身が空かどうか。選んだ・文字・空白・写真は空でない。組の選択だけは空（PC の式と同じ。文字は trim しない）
    func testIsBlankOnlyForAnEmptyDraftWithoutGroupChoice() {
        XCTAssertTrue(Draft().isBlank)
        XCTAssertFalse(Draft(options: ["o1"]).isBlank)
        XCTAssertFalse(Draft(text: "a").isBlank)
        XCTAssertFalse(Draft(text: " ").isBlank, "空白1つは空でない")
        XCTAssertFalse(Draft(text: "\n").isBlank, "改行だけも空でない")
        XCTAssertFalse(Draft(images: [Data([1])]).isBlank)
        XCTAssertTrue(Draft(groupChoice: ["g": "h1"]).isBlank, "組の選択だけは、送る中身ではない")
    }

    /// 送らずに残っている下書きがあるか。空・組の選択だけ・送信待ちのある物・回答済みの物は false。空でない下書きの時だけ true
    func testHasUnsentDraftTable() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        XCTAssertFalse(f.answers.hasUnsentDraft(for: "A~d1"), "下書きが無い")
        let cases: [(Draft, Bool)] = [
            (Draft(options: ["o1"]), true),
            (Draft(text: "a"), true),
            (Draft(text: " "), true),
            (Draft(text: "\n"), true),
            (Draft(images: [Data([1])]), true),
            (Draft(groupChoice: ["g": "h1"]), false),
        ]
        for (draft, expected) in cases {
            f.answers.setDraft(draft, for: "A~d1")
            XCTAssertEqual(f.answers.hasUnsentDraft(for: "A~d1"), expected, "\(draft)")
        }
        f.answers.setDraft(Draft(text: "a"), for: "A~d1")
        f.answers.setDraft(Draft(), for: "A~d1")
        XCTAssertFalse(f.answers.hasUnsentDraft(for: "A~d1"), "文字を入れてから全部消した")
    }

    /// 空でない下書きを送った後は、送信待ちがある間は false（下書きは残っていても、もう「送っていない」物ではない）
    func testHasUnsentDraftIsFalseWhilePendingEvenWithNonEmptyDraft() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        _ = f.submit("A~d1", text: "送った")
        XCTAssertEqual(f.answers.draft(for: "A~d1").text, "送った", "下書きは残っている")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
        XCTAssertFalse(f.answers.hasUnsentDraft(for: "A~d1"))
    }

    /// 回答済みの判断待ちは、空でない下書きが残っていても false（回答済みの後に打ち直した物も、送っていない物として出さない）
    func testHasUnsentDraftIsFalseAfterAnsweredEvenWithNonEmptyDraft() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1", text: "送った")
        f.answers.handle(result: answerResult("answered", seq), source: "A")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .answered)
        f.answers.setDraft(Draft(text: "回答の後に打った"), for: "A~d1")
        XCTAssertFalse(f.answers.hasUnsentDraft(for: "A~d1"))
    }

    // MARK: 空の回答を、送る前に止める（U0 の c）。PC の式（registry.go:820）と同じ見方

    /// 突き合わせの表。判断待ちは選択肢 o1・o2・o3 の d1。allowText が false の行は、コメントと写真を外す一覧にする
    func testEmptyAnswerCheckMatchesThePCForEveryRow() async throws {
        let rows: [(label: String, draft: Draft, allowText: Bool, sent: Int, stopped: Bool)] = [
            ("選択・文字・画像なし", Draft(), true, 0, true),
            ("選択肢1つだけ", Draft(options: ["o1"]), true, 1, false),
            ("コメントだけ", Draft(text: "コメント"), true, 1, false),
            ("半角の空白1つだけ", Draft(text: " "), true, 1, false),
            ("改行だけ", Draft(text: "\n"), true, 1, false),
            ("画像だけ", Draft(images: [Data([1])]), true, 1, false),
            ("組の選択だけ", Draft(groupChoice: ["g": "h1"]), true, 0, true),
            ("allow_text が false で、文字と写真だけ残っている", Draft(text: "見えない", images: [Data([2])]), false, 0, true),
            ("allow_text が false で、文字と写真と選択肢がある", Draft(options: ["o2"], text: "見えない", images: [Data([2])]), false, 1, false),
        ]
        for row in rows {
            let f = AnswerFixture()
            try await f.addOperablePC("A", decisions: ["d1"])
            if !row.allowText {
                f.current("A").emit(.message(cmsg("snapshot", answerPayload(["d1"], allowText: false))))
                try await f.rig.until { !f.decision("A~d1").raw.bool("allow_text") }
            }
            f.answers.setDraft(row.draft, for: "A~d1")
            let seq = f.answers.submit(decision: f.decision("A~d1"))
            let sent = f.sentAnswers("A")
            XCTAssertEqual(sent.count, row.sent, row.label)
            XCTAssertEqual(seq == nil, row.stopped, row.label)
            XCTAssertEqual(f.answers.pendingCount, row.stopped ? 0 : 1, row.label)
            if row.stopped {
                XCTAssertEqual(f.answers.status(for: "A~d1"), .failed("回答が空です"), row.label)
                XCTAssertEqual(f.answers.draft(for: "A~d1"), row.draft, "下書きは残す: \(row.label)")
            }
        }
    }

    /// 送った中身の見え方（止めない行）: 空白1つ・改行だけは、文字のまま送る。allow_text が false の時は、送る物に文字と写真を入れない
    func testEmptyCheckSendsWhitespaceAndHiddenFieldsAsPayloadHas() async throws {
        for text in [" ", "\n"] {   // 空白1つ・改行だけは、選択肢が空のまま、文字をそのまま送る（止めない）
            let f = AnswerFixture()
            try await f.addOperablePC("A", decisions: ["d1"])
            _ = f.submit("A~d1", options: [], text: text)
            let sent = try XCTUnwrap(f.sentAnswers("A").first)
            XCTAssertEqual(sent.array("options").count, 0, "選択肢は空のまま")
            XCTAssertEqual(sent.string("text"), text, "文字は消さず、そのまま送る")
            XCTAssertEqual(f.answers.pendingCount, 1)
        }

        let g = AnswerFixture()
        try await g.addOperablePC("A", decisions: ["d1"])
        g.current("A").emit(.message(cmsg("snapshot", answerPayload(["d1"], allowText: false))))
        try await g.rig.until { !g.decision("A~d1").raw.bool("allow_text") }
        g.answers.setDraft(Draft(options: ["o2"], text: "見えない", images: [Data([2])]), for: "A~d1")
        XCTAssertNotNil(g.answers.submit(decision: g.decision("A~d1")))
        let sent = try XCTUnwrap(g.sentAnswers("A").first)
        XCTAssertEqual(sent.array("options").compactMap { $0.stringValue }, ["o2"])
        XCTAssertEqual(sent.string("text"), "")
        XCTAssertEqual(sent.array("images").count, 0)
    }

    /// 止めた回答は、結果を待たないので、結果の知らせも observer も起きない。下書きを変えると、失敗の文は .idle に戻る
    func testStoppedEmptyAnswerLeavesNoResultAndClearsOnDraftChange() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        XCTAssertNil(f.answers.submit(decision: f.decision("A~d1")))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .failed("回答が空です"))
        f.answers.setDraft(Draft(text: "書いた"), for: "A~d1")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .idle)
        XCTAssertNotNil(f.answers.submit(decision: f.decision("A~d1")))
    }

    /// PC が「回答が空です」を sequence 付きの error で返した時も（今の PC の形）、送信待ちを解いて失敗の文にする。空でない回答を送ってから返すので、送る前の止めとは別の道
    func testPCEmptyErrorWithSequenceFailsTheSend() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1", text: "送った")
        let outcome = f.answers.handle(result: cmsg("error", ["sequence": .string(seq), "message": .string("回答が空です")]), source: "A")
        XCTAssertEqual(outcome, .failed("回答が空です"))
        XCTAssertEqual(f.answers.pendingCount, 0)
        XCTAssertEqual(f.answers.status(for: "A~d1"), .failed("回答が空です"))
        XCTAssertEqual(f.answers.draft(for: "A~d1").text, "送った", "下書きは変えない")
    }
}

/// 添付の画像ごとの id（U8 の1）。id は画像と同じ所（Draft）に持ち、画像を変える道は3つだけ
@MainActor final class DraftImageIdTests: XCTestCase {
    private let a = Data([1]), b = Data([2]), c = Data([3])

    func testAppendAddsOneNewIdAndKeepsTheOthers() {
        var d = Draft(images: [a, b])
        let before = d.imageIds
        d.appendImage(c)
        XCTAssertEqual(d.images, [a, b, c])
        XCTAssertEqual(d.imageIds.count, 3)
        XCTAssertEqual(Array(d.imageIds.prefix(2)), before, "前の2枚の id は変わらない")
        XCTAssertFalse(before.contains(d.imageIds[2]), "新しい1枚には新しい id")
    }

    func testRemovingTheFirstKeepsTheIdsOfTheRest() {
        var d = Draft(images: [a, b, c])
        let ids = d.imageIds
        let removed = d.removeImage(id: ids[0])
        XCTAssertEqual(removed?.data, a)
        XCTAssertEqual(removed?.index, 0)
        XCTAssertEqual(d.images, [b, c])
        XCTAssertEqual(d.imageIds, [ids[1], ids[2]], "B・C の id が、外したあとも変わらない")
    }

    func testRemoveThenInsertBackRestoresBytesOrderAndIds() {
        var d = Draft(images: [a, b, c])
        let before = d.imageIds
        let removed = d.removeImage(id: before[1])
        XCTAssertEqual(removed?.index, 1)
        d.insertImage(removed!.data, id: before[1], at: removed!.index)
        XCTAssertEqual(d.images, [a, b, c])
        XCTAssertEqual(d.imageIds, before, "元に戻すと、並びも id も元のまま")
    }

    func testRemovingAnUnknownIdChangesNothing() {
        var d = Draft(images: [a])
        XCTAssertNil(d.removeImage(id: UUID()))
        XCTAssertEqual(d.images, [a])
    }

    func testSameBytesTwiceGetDifferentIds() {
        let d = Draft(images: [a, a])
        XCTAssertEqual(d.images, [a, a])
        XCTAssertNotEqual(d.imageIds[0], d.imageIds[1])
    }

    func testReplacingTheDraftWithAnotherSingleImageChangesTheId() {
        let f = AnswerFixture()
        f.answers.setDraft(Draft(images: [a]), for: "A~d1")
        let firstId = f.answers.draft(for: "A~d1").imageIds
        f.answers.setDraft(Draft(images: [b]), for: "A~d1")
        XCTAssertNotEqual(f.answers.draft(for: "A~d1").imageIds, firstId, "同じ枚数の別の画像に替えても、id は替わる")
    }

    func testEqualityIgnoresTheIds() {
        XCTAssertEqual(Draft(images: [a]), Draft(images: [a]), "中身が同じなら、id が違っても等しい")
        XCTAssertNotEqual(Draft(images: [a]), Draft(images: [b]))
    }

    /// 同じ写真のままで id だけ替わった下書きを入れても、それを見ている画面へ知らせが行く（画面が id を読むため）
    func testSameBytesWithNewIdsNotifiesTheObserver() {
        let f = AnswerFixture()
        f.answers.setDraft(Draft(images: [a]), for: "A~d1")
        let fired = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking({ _ = f.answers.draft(for: "A~d1").imageIds }, onChange: { fired.withLock { $0 = true } })
        f.answers.setDraft(Draft(images: [a]), for: "A~d1")
        XCTAssertTrue(fired.withLock { $0 }, "同じ写真でも、id が替わった下書きは知らせる")
    }

    func testIdsAreNotSentInThePayload() async throws {
        let f = AnswerFixture()
        try await f.addOperablePC("A", decisions: ["d1"])
        let seq = f.submit("A~d1", options: ["o1"], text: "", images: [a, a])
        let sent = try XCTUnwrap(f.sentAnswers("A").first)
        XCTAssertEqual(sent, Outgoing.answer(id: "d1", options: ["o1"], text: "", images: [a, a], sequence: seq),
                       "送った通は丸ごと同じ（画像の id は、どの欄にも入らない）")
    }
}
