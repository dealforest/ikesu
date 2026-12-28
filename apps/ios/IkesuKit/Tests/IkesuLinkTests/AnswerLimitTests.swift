import XCTest
import IkesuProtocol
@testable import IkesuLink

// 回答の大きさの試験（1通の上限と、PC ごとの結果待ちの合計）。上限は小さな値で変えて、ちょうど・1超えを試す。
@MainActor
final class AnswerLimitTests: XCTestCase {
    /// 回答1通の本体の大きさ（AnswerTracker が送る形と同じ。sequence は UUID の36文字）
    private func answerSize(text: String, options: [String] = ["o2"]) -> Int {
        Outgoing.answer(id: "d1", options: options, text: text, images: [], sequence: UUID().uuidString).serialized().count
    }

    private func result(_ seq: String, _ status: String = "answered") -> JSONValue {
        cmsg("answer_result", ["sequence": .string(seq), "status": .string(status)])
    }

    private func setDraft(_ f: AnswerFixture, _ text: String, _ id: String) {
        f.answers.setDraft(Draft(text: text), for: id)
    }

    private func sentIDs(_ f: AnswerFixture, _ pc: String) -> [String] {
        f.sentAnswers(pc).map { $0.string("id") }
    }

    // MARK: 1通の上限（ちょうど・1超え・見積もりを超えて実際は収まる・超えた後の下書き・次の正常な回答）

    func testAnswerExactlyAtTheLimitIsQueuedAndOneByteMoreIsRefused() async throws {
        let text = String(repeating: "a", count: 300)
        let size = answerSize(text: text, options: [])   // 下書きは文だけ（選択肢は無い）
        let ok = AnswerFixture(maxMessage: size, window: 1_000_000)
        try await ok.addOperablePC("A", decisions: ["d1"])
        setDraft(ok, text, "A~d1")
        XCTAssertNotNil(ok.answers.submit(decision: ok.decision("A~d1")), "ちょうどの大きさは送れる")
        XCTAssertEqual(ok.sentAnswers("A").count, 1)

        let over = AnswerFixture(maxMessage: size - 1, window: 1_000_000)
        try await over.addOperablePC("A", decisions: ["d1"])
        setDraft(over, text, "A~d1")
        XCTAssertNil(over.answers.submit(decision: over.decision("A~d1")), "1バイトでも超えたら断る")
        XCTAssertEqual(over.sentAnswers("A").count, 0, "送信待ちを作らない")
        XCTAssertEqual(over.answers.pendingCount, 0)
    }

    func testEstimateOverLimitButActualFitIsAccepted() async throws {
        // 見積もり（固定分 4096 を含む）は上限を超えるが、実際の本体は収まる → 送れる（実際に数えて通す）
        let f = AnswerFixture(maxMessage: 1_000, window: 1_000_000)
        try await f.addOperablePC("A", decisions: ["d1"])
        let text = String(repeating: "b", count: 200)
        XCTAssertLessThanOrEqual(answerSize(text: text), 1_000)
        setDraft(f, text, "A~d1")
        XCTAssertNotNil(f.answers.submit(decision: f.decision("A~d1")))
        XCTAssertEqual(f.sentAnswers("A").count, 1)
    }

    func testTooLargeAnswerKeepsDraftAndShowsFailedUntilDraftChanges() async throws {
        let f = AnswerFixture(maxMessage: 1_000, window: 1_000_000)
        try await f.addOperablePC("A", decisions: ["d1"])
        let big = String(repeating: "c", count: 2_000)
        setDraft(f, big, "A~d1")
        XCTAssertNil(f.answers.submit(decision: f.decision("A~d1")))
        XCTAssertEqual(f.answers.status(for: "A~d1"), .failed(AnswerTracker.tooLargeText))
        XCTAssertEqual(f.answers.draft(for: "A~d1").text, big, "下書きは残す")
        XCTAssertEqual(f.sentAnswers("A").count, 0)
        f.answers.setDraft(Draft(text: "短い"), for: "A~d1")   // 下書きを変えたら、失敗の表示は消える
        XCTAssertEqual(f.answers.status(for: "A~d1"), .idle)
        XCTAssertNotNil(f.answers.submit(decision: f.decision("A~d1")), "減らした下書きは送れる")
    }

    func testSameMachineNextNormalAnswerIsSentAfterATooLargeOne() async throws {
        let f = AnswerFixture(maxMessage: 1_000, window: 1_000_000)
        try await f.addOperablePC("A", decisions: ["d1", "d2"])
        setDraft(f, String(repeating: "d", count: 2_000), "A~d1")
        XCTAssertNil(f.answers.submit(decision: f.decision("A~d1")))
        setDraft(f, "ふつう", "A~d2")
        XCTAssertNotNil(f.answers.submit(decision: f.decision("A~d2")), "同じ PC の次の正常な回答は送れる")
        XCTAssertEqual(sentIDs(f, "A"), ["d2"])
        XCTAssertEqual(f.answers.status(for: "A~d2"), .sending)
    }

    // MARK: PC ごとの結果待ちの合計（1件ずつ・固めた順・切れた後も同じ・operate required の後は出ない・PC どうし待たせない）

    func testThreeLargeAnswersGoOutOneByOneAsResultsComeBack() async throws {
        let text = String(repeating: "x", count: 300)
        let s = answerSize(text: text)
        let f = AnswerFixture(maxMessage: 1_000, window: s + s - 1)   // 2通は入らない
        try await f.addOperablePC("A", decisions: ["d1", "d2", "d3"])
        let seq1 = f.submit("A~d1", options: ["o2"], text: text)
        let seq2 = f.submit("A~d2", options: ["o2"], text: text)
        _ = f.submit("A~d3", options: ["o2"], text: text)
        XCTAssertEqual(sentIDs(f, "A"), ["d1"], "1通目だけ出る")
        XCTAssertEqual(f.answers.status(for: "A~d2"), .awaitingReconnect)
        f.answers.handle(result: result(seq1), source: "A")
        XCTAssertEqual(sentIDs(f, "A"), ["d1", "d2"], "結果が返ったら、固めた順に次の1通")
        f.answers.handle(result: result(seq2), source: "A")
        XCTAssertEqual(sentIDs(f, "A"), ["d1", "d2", "d3"])
        XCTAssertEqual(f.sentAnswers("A").count, 3, "合計3通だけ")
    }

    func testLargeAnswersAreSentInOrderAgainAfterReconnect() async throws {
        let text = String(repeating: "y", count: 300)
        let s = answerSize(text: text)
        let f = AnswerFixture(maxMessage: 1_000, window: s + s - 1)
        try await f.addOperablePC("A", decisions: ["d1", "d2", "d3"])
        let seq1 = f.submit("A~d1", options: ["o2"], text: text)
        let seq2 = f.submit("A~d2", options: ["o2"], text: text)
        _ = f.submit("A~d3", options: ["o2"], text: text)
        try await f.drop("A")
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 1)
        try await f.reconnectHandshake("A")
        try await f.authenticate("A")
        f.answers.operable(source: "A")
        XCTAssertEqual(Array(sentIDs(f, "A").suffix(1)), ["d1"], "つなぎ直した後は、固めた順の先頭から1通")
        XCTAssertEqual(f.answers.status(for: "A~d2"), .awaitingReconnect)
        f.answers.handle(result: result(seq1), source: "A")
        XCTAssertEqual(Array(sentIDs(f, "A").suffix(1)), ["d2"], "結果が返るたびに1通")
        f.answers.handle(result: result(seq2), source: "A")
        XCTAssertEqual(Array(sentIDs(f, "A").suffix(1)), ["d3"])
    }

    func testNothingIsSentAfterOperateRequired() async throws {
        let text = String(repeating: "z", count: 300)
        let s = answerSize(text: text)
        let f = AnswerFixture(maxMessage: 1_000, window: s + s - 1)
        try await f.addOperablePC("A", decisions: ["d1", "d2"])
        let seq1 = f.submit("A~d1", options: ["o2"], text: text)
        _ = f.submit("A~d2", options: ["o2"], text: text)
        f.answers.handle(result: cmsg("error", ["sequence": .string(seq1), "message": .string("operate required")]), source: "A")
        XCTAssertEqual(sentIDs(f, "A"), ["d1"], "operate required の後は、続けて送らない（すぐ鍵がかかる）")
        XCTAssertEqual(f.answers.status(for: "A~d2"), .awaitingReconnect)
    }

    func testResultWindowBoundaryExactlyFitsAndOneLessBlocks() async throws {
        let text = String(repeating: "w", count: 300)
        let s = answerSize(text: text)
        let fits = AnswerFixture(maxMessage: 1_000, window: 2 * s)          // 結果待ちの合計がちょうど上限まで
        try await fits.addOperablePC("A", decisions: ["d1", "d2", "d3"])
        for id in ["A~d1", "A~d2", "A~d3"] { _ = fits.submit(id, options: ["o2"], text: text) }
        XCTAssertEqual(sentIDs(fits, "A").count, 2, "2通ちょうどは入る。3通目は入らない")

        let over = AnswerFixture(maxMessage: 1_000, window: 2 * s - 1)      // 1バイト足りない
        try await over.addOperablePC("A", decisions: ["d1", "d2"])
        for id in ["A~d1", "A~d2"] { _ = over.submit(id, options: ["o2"], text: text) }
        XCTAssertEqual(sentIDs(over, "A").count, 1, "2通目は1バイト超えるので待つ")
    }

    func testOneAnswerLargerThanTheWindowIsStillSentWhenNothingIsInFlight() async throws {
        // 結果待ちが1件も無いなら、window より大きい1通でも送る（待ちが永久に続かないように）
        let f = AnswerFixture(maxMessage: 1_000, window: 1)
        try await f.addOperablePC("A", decisions: ["d1", "d2"])
        _ = f.submit("A~d1", options: ["o2"], text: String(repeating: "q", count: 300))
        XCTAssertEqual(sentIDs(f, "A"), ["d1"])
        XCTAssertEqual(f.answers.status(for: "A~d1"), .sending)
    }

    // MARK: 結果待ちの件数（小さな回答がたくさん並んでも、送信待ちの列を回答だけで使い切らない）

    func testManySmallAnswersAreSentUpToTheCountLimitThenOnePerResult() async throws {
        let ids = (1...5).map { "d\($0)" }
        let f = AnswerFixture(maxMessage: 100_000, window: 10_000_000, maxInFlight: 3)
        try await f.addOperablePC("A", decisions: ids)
        let seqs = ids.map { f.submit("A~" + $0, options: ["o2"], text: "") }
        XCTAssertEqual(sentIDs(f, "A"), ["d1", "d2", "d3"], "3件ちょうどまで")
        XCTAssertEqual(f.answers.status(for: "A~d4"), .awaitingReconnect)
        f.answers.handle(result: result(seqs[1]), source: "A")
        XCTAssertEqual(sentIDs(f, "A"), ["d1", "d2", "d3", "d4"], "1件の結果で、次の1件だけ")
        f.answers.handle(result: result(seqs[0], "unknown"), source: "A")
        XCTAssertEqual(sentIDs(f, "A"), ["d1", "d2", "d3", "d4", "d5"])
        XCTAssertFalse(f.answers.retryUnknown(sequence: seqs[0]), "確認の押し直しも、件数の上限を通る")
        f.answers.handle(result: result(seqs[2]), source: "A")
        XCTAssertTrue(f.answers.retryUnknown(sequence: seqs[0]))
    }

    func testCountLimitHoldsAgainAfterReconnect() async throws {
        let ids = (1...4).map { "d\($0)" }
        let f = AnswerFixture(maxMessage: 100_000, window: 10_000_000, maxInFlight: 2)
        try await f.addOperablePC("A", decisions: ids)
        let seqs = ids.map { f.submit("A~" + $0, options: ["o2"], text: "") }
        try await f.drop("A")
        XCTAssertEqual(f.answers.awaitReconnect(source: "A"), 2)
        try await f.reconnectHandshake("A")
        try await f.authenticate("A")
        let before = f.sentAnswers("A").count
        f.answers.operable(source: "A")
        XCTAssertEqual(Array(sentIDs(f, "A").dropFirst(before)), ["d1", "d2"], "つなぎ直した後も、上限の件数まで")
        for seq in seqs { f.answers.handle(result: result(seq), source: "A") }
        XCTAssertEqual(Array(sentIDs(f, "A").dropFirst(before)), ids, "結果が届くたびに、固めた順に全部出る")
        XCTAssertEqual(f.answers.pendingCount, 0)
    }

    func testTheCountLimitLeavesRoomInTheSendQueue() {
        XCTAssertLessThanOrEqual(AnswerTracker.defaultMaxInFlight, 128, "送信待ちの列（256 通）の半分まで")
    }

    // MARK: 大きさの見積もり

    func testEscapedLengthIsNeverSmallerThanTheRealJSONAndExactForPlainText() {
        func real(_ s: String) -> Int { JSONValue.string(s).serialized().count - 2 }   // 両端の " を除く
        for v in UInt32(0)...0xFF {   // 制御文字・ASCII・その先の全部を1つずつ
            let s = String(Unicode.Scalar(v)!)
            XCTAssertEqual(AnswerTracker.escapedLength(s), real(s), "U+\(String(v, radix: 16))")
        }
        for s in ["", "日本語のコメント", "a/b", "\"quoted\" \\ back", "tab\tline\nreturn\r", "絵文字😀\u{2028}\u{2029}"] {
            XCTAssertEqual(AnswerTracker.escapedLength(s), real(s), s.debugDescription)
        }
    }

    func testRetryOfUnknownWaitsWhileAnotherLargeAnswerIsInFlight() async throws {
        // 「保存状態を確認」も、結果待ちの合計の上限を通る（一緒に積んで列をあふれさせない）
        let text = String(repeating: "u", count: 300)
        let s = answerSize(text: text)
        let f = AnswerFixture(maxMessage: 1_000, window: 2 * s - 1)
        try await f.addOperablePC("A", decisions: ["d1", "d2"])
        let seq1 = f.submit("A~d1", options: ["o2"], text: text)
        let seq2 = f.submit("A~d2", options: ["o2"], text: text)
        f.answers.handle(result: result(seq1, "unknown"), source: "A")
        XCTAssertEqual(sentIDs(f, "A"), ["d1", "d2"], "確認待ちは結果待ちに数えないので、次が出る")
        XCTAssertFalse(f.answers.retryUnknown(sequence: seq1), "2通目の結果待ちの間は送らない")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .unknown(sequence: seq1), "確認待ちのまま")
        XCTAssertEqual(sentIDs(f, "A"), ["d1", "d2"])
        f.answers.handle(result: result(seq2), source: "A")
        XCTAssertTrue(f.answers.retryUnknown(sequence: seq1), "結果待ちが無くなれば送れる")
        XCTAssertEqual(sentIDs(f, "A"), ["d1", "d2", "d1"])
    }

    func testDifferentPCsDoNotWaitForEachOther() async throws {
        let text = String(repeating: "v", count: 300)
        let s = answerSize(text: text)
        let f = AnswerFixture(maxMessage: 1_000, window: s + s - 1)
        try await f.addOperablePC("A", decisions: ["d1", "d2"])
        try await f.addOperablePC("B", decisions: ["e1"], byte: 2)
        _ = f.submit("A~d1", options: ["o2"], text: text)
        _ = f.submit("A~d2", options: ["o2"], text: text)        // A は待つ
        _ = f.submit("B~e1", options: ["o2"], text: text)        // B は、A の結果を待たずに送る
        XCTAssertEqual(sentIDs(f, "A"), ["d1"])
        XCTAssertEqual(sentIDs(f, "B"), ["e1"])
    }

    // MARK: 持っている送信待ちの全部の上限（結果待ち・再接続待ち・確認待ちと、全部の PC の合計）

    private let huge = 1_000_000

    /// 件数: ちょうどまでは持ち、1件超えたら断る。今ある回答は捨てず、下書きも残る。1件片付けば、また回答できる
    func testHeldCountLimitCountsEveryStateAndEveryMachine() async throws {
        let f = AnswerFixture(maxMessage: huge, window: huge, maxInFlight: 1, maxHeld: (count: 4, bytes: huge))
        try await f.addOperablePC("A", decisions: ["d1", "d2", "d3"])
        try await f.addOperablePC("B", decisions: ["e1", "e2"], byte: 3)
        let a1 = f.submit("A~d1")
        f.answers.handle(result: result(a1, "unknown"), source: "A")   // 確認待ち
        _ = f.submit("A~d2")                                          // 結果待ち
        _ = f.submit("A~d3")                                          // 件数の上限（PC ごとに1件）で待つ
        let b1 = f.submit("B~e1")                                     // 別の PC
        XCTAssertEqual(f.answers.pendingCount, 4)
        setDraft(f, "五件目", "B~e2")
        XCTAssertNil(f.answers.submit(decision: f.decision("B~e2")), "5件目は断る")
        XCTAssertEqual(f.answers.status(for: "B~e2"), .failed("結果を待っている回答が多すぎます。先の回答の結果を待ってから、もう一度回答してください"))
        XCTAssertEqual(f.answers.draft(for: "B~e2").text, "五件目", "下書きは残す")
        XCTAssertEqual(f.answers.pendingCount, 4, "今ある回答は捨てない")
        XCTAssertEqual(f.answers.status(for: "A~d1"), .unknown(sequence: a1))
        f.answers.handle(result: result(b1), source: "B")
        XCTAssertNotNil(f.answers.submit(decision: f.decision("B~e2")), "1件片付いたら、同じ下書きで回答できる")
        XCTAssertEqual(sentIDs(f, "B"), ["e1", "e2"])
    }

    /// 合計の大きさ: ちょうどまでは持ち、1バイト超えたら断る（見積もりで通る時と、実際に数えた時の両方）
    func testHeldBytesLimitExactAndOneOver() async throws {
        let text = String(repeating: "h", count: 300)
        let real = answerSize(text: text, options: [])
        let estimate = 4096 + 2 + 300   // 固定分・判断の id（d1）・コメント
        for (size, maxMessage) in [(real, 1_000), (estimate, huge)] {
            let ok = AnswerFixture(maxMessage: maxMessage, window: huge, maxHeld: (count: 99, bytes: 2 * size))
            try await ok.addOperablePC("A", decisions: ["d1", "d2", "d3"])
            _ = ok.submit("A~d1", options: [], text: text)
            _ = ok.submit("A~d2", options: [], text: text)
            XCTAssertEqual(ok.answers.pendingCount, 2, "ちょうどは持てる（\(size)）")
            setDraft(ok, text, "A~d3")
            XCTAssertNil(ok.answers.submit(decision: ok.decision("A~d3")))

            let over = AnswerFixture(maxMessage: maxMessage, window: huge, maxHeld: (count: 99, bytes: 2 * size - 1))
            try await over.addOperablePC("A", decisions: ["d1", "d2"])
            _ = over.submit("A~d1", options: [], text: text)
            setDraft(over, text, "A~d2")
            XCTAssertNil(over.answers.submit(decision: over.decision("A~d2")), "1バイト超えたら断る（\(size)）")
            XCTAssertEqual(over.answers.status(for: "A~d2"), .failed(AnswerTracker.tooManyText))
            XCTAssertEqual(sentIDs(over, "A"), ["d1"])
        }
    }

    /// 1件も持っていなければ、合計の上限より大きい回答も持てる（1通の上限だけを見る）
    func testOneAnswerBiggerThanTheHeldLimitIsAcceptedWhenNothingIsHeld() async throws {
        let f = AnswerFixture(maxMessage: huge, window: huge, maxHeld: (count: 9, bytes: 10))
        try await f.addOperablePC("A", decisions: ["d1", "d2"])
        let seq = f.submit("A~d1", text: "大きい")
        setDraft(f, "次", "A~d2")
        XCTAssertNil(f.answers.submit(decision: f.decision("A~d2")))
        XCTAssertEqual(f.answers.status(for: "A~d2"), .failed(AnswerTracker.tooManyText), "断られた理由（上限の文）まで比べる")
        f.answers.handle(result: result(seq), source: "A")
        XCTAssertNotNil(f.answers.submit(decision: f.decision("A~d2")))
    }

    /// 改行の多いコメントを2件続けて送れる（改行を6バイトと数えると、2件目が結果待ちの合計に当たって待たされる）
    func testTwoAnswersFullOfNewlinesBothGoOutAtOnce() async throws {
        let text = String(repeating: "\n", count: 20_000)   // 実際は 40,000 バイト。6バイトで数えると 120,000
        let f = AnswerFixture(maxMessage: huge, window: 100_000)
        try await f.addOperablePC("A", decisions: ["d1", "d2"])
        _ = f.submit("A~d1", text: text)
        _ = f.submit("A~d2", text: text)
        XCTAssertEqual(sentIDs(f, "A"), ["d1", "d2"])
    }
}
