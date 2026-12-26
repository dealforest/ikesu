import XCTest
import os
import CryptoKit
@testable import IkesuProtocol
@testable import IkesuLink

/// 試験用の偽の時計の口（FakeClock）と、偽の転送・相手側の暗号の層をまとめた試験の道具
final class LinkHarness {
    let clock = FakeClock()
    let transport: FakeTransport
    let link: RelayLink
    /// 相手（bridge）側の暗号の層。こちらの送る向きが、相手の受ける向き
    var peer: NoiseSession
    private var reader: EventReader!
    private var decodedCount = 0

    init(timeouts: LinkTimeouts = .standard, eventLimits: (count: Int, bytes: Int) = (EventQueue.defaultMaxCount, EventQueue.defaultMaxBytes)) {
        let a = randomBytes(32), b = randomBytes(32), hash = randomBytes(64)
        let ours = NoiseSession(testSend: a, testReceive: b, handshakeHash: hash)
        peer = NoiseSession(testSend: b, testReceive: a, handshakeHash: hash)
        transport = FakeTransport(clock: clock)
        link = RelayLink(transport: transport, session: ours, timeouts: timeouts, clock: clock, eventLimits: eventLimits)
        reader = EventReader(link)
    }

    /// 始めて、ready が届くまで待つ
    func startAndAwaitReady() async throws -> LinkEvent? {
        link.start()
        let event = try await nextEvent()
        try await transport.untilReceiveCount(1)   // 受けの待ちに入った（以後、相手の通は順に処理される）
        return event
    }

    /// 流れの次の1件（上限つき）
    func nextEvent() async throws -> LinkEvent? {
        try await reader.next()
    }

    /// 相手が JSON の本体を1通送る（分割が要れば、片を全部）。受け手が処理し終えるまで待つ
    func peerSends(_ json: JSONValue) async throws {
        try await deliverAndAwait(peer.seal(json: json.serialized()))
    }

    /// 相手が、JSON でない本体を送る（枠は正しい。壊れた中身の試験）
    func peerSendsBody(_ body: Data) async throws {
        try await deliverAndAwait(peer.seal(json: body))
    }

    /// 通を渡し、受け手がそれを処理し終えて次の受けに入るまで待つ（期限の状態を、試験が読める時点）
    private func deliverAndAwait(_ frames: [Data]) async throws {
        let before = transport.receiveCount
        for frame in frames { transport.deliver(frame) }
        try await transport.untilReceiveCount(before + frames.count)
    }

    /// こちらが送った通を、相手側で戻した本体（前に戻した分の続きから）
    func takeSentBodies() throws -> [Data] {
        var out: [Data] = []
        let frames = transport.sent
        while decodedCount < frames.count {
            if let body = try peer.open(frames[decodedCount]) { out.append(body) }
            decodedCount += 1
        }
        return out
    }
}

private func randomBytes(_ n: Int) -> Data { Data((0..<n).map { _ in UInt8.random(in: 0...255) }) }

/// 型の付いた JSON の本体（type つき）
private func msg(_ type: String, _ extra: [String: JSONValue] = [:]) -> JSONValue {
    var object = extra
    object["type"] = .string(type)
    return .object(object)
}

/// 直列化した本体が、ちょうど n バイトになる JSON（ASCII の字だけで、エスケープが入らない）
private func bodyOfSize(_ n: Int) -> JSONValue {
    let base = JSONValue.object(["type": .string("big"), "pad": .string("")]).serialized().count
    precondition(n >= base, "小さすぎる")
    return .object(["type": .string("big"), "pad": .string(String(repeating: "a", count: n - base))])
}

/// 相手の終わりを待つ。失敗しないための上限だけ実時間（待つためではない）。上限までに終わらなければ nil
func closedOrNil(_ link: RelayLink) async throws -> LinkClose? {
    try await withDeadline { await link.closed() }
}

final class RelayLinkClassifyTests: XCTestCase {
    func testClassifyPeerAnswers() {
        XCTAssertEqual(LinkClose.classify(code: nil, httpStatus: 401, closeReason: nil), .unauthorized)
        XCTAssertEqual(LinkClose.classify(code: nil, httpStatus: 403, closeReason: nil), .revoked)
        XCTAssertEqual(LinkClose.classify(code: nil, httpStatus: 429, closeReason: nil), .other)   // ふつうの切断と同じ種類
        XCTAssertEqual(LinkClose.classify(code: 1008, httpStatus: nil, closeReason: "device revoked"), .revoked)
        XCTAssertEqual(LinkClose.classify(code: 1008, httpStatus: nil, closeReason: "rate limit"), .rateLimited)
        XCTAssertEqual(LinkClose.classify(code: 1008, httpStatus: nil, closeReason: "別の理由"), .unknownPolicy)
        XCTAssertEqual(LinkClose.classify(code: 1008, httpStatus: nil, closeReason: nil), .unknownPolicy)
        XCTAssertEqual(LinkClose.classify(code: 1000, httpStatus: nil, closeReason: "closed by bridge"), .closedByBridge)
        XCTAssertEqual(LinkClose.classify(code: 1000, httpStatus: nil, closeReason: "別の理由"), .other)
        XCTAssertEqual(LinkClose.classify(code: 1001, httpStatus: nil, closeReason: nil), .bridgeAway)
        XCTAssertEqual(LinkClose.classify(code: 1012, httpStatus: nil, closeReason: nil), .bridgeAway)
        XCTAssertEqual(LinkClose.classify(code: 1013, httpStatus: nil, closeReason: nil), .bridgeAway)
        XCTAssertEqual(LinkClose.classify(code: nil, httpStatus: nil, closeReason: nil), .other)   // いきなり切れた
        XCTAssertEqual(LinkClose.classify(code: 1011, httpStatus: nil, closeReason: nil), .other)
        XCTAssertEqual(LinkClose.fromPeer(kind: .unauthorized, code: nil, httpStatus: 401, closeReason: nil).message, "中継に入れませんでした")
        XCTAssertEqual(LinkClose.fromPeer(kind: .revoked, code: nil, httpStatus: 403, closeReason: nil).message, "この端末は PC の登録から外されています。もう一度登録してください")
    }

    func testReadCloseInfoFromTaskCodeAndReason() {
        func read(_ code: Int, _ reason: [UInt8]?) -> String {
            let r = WebSocketCloseInfo.read(closeCode: code, closeReason: reason.map { Data($0) })
            return "\(r.code.map(String.init) ?? "nil")/\(r.reason ?? "nil")"
        }
        XCTAssertEqual(read(0, nil), "nil/nil")
        XCTAssertEqual(read(1008, Array("device revoked".utf8)), "1008/device revoked")
        XCTAssertEqual(read(1008, nil), "1008/nil")
        XCTAssertEqual(read(1012, Array("x".utf8)), "1012/x")
        // 1005 + 頭の2バイトが番号（上の桁が先）
        XCTAssertEqual(read(1005, [0x03, 0xf4] + Array("restarting".utf8)), "1012/restarting")
        XCTAssertEqual(read(1005, [0x03, 0xf5]), "1013/nil")
        XCTAssertEqual(read(1005, []), "1005/nil")
        XCTAssertEqual(read(1005, nil), "1005/nil")
        XCTAssertEqual(read(1005, [0x03]), "1005/nil")   // 1バイトだけは番号の半分なので、理由にしない
    }
}

final class RelayLinkFlowTests: XCTestCase {
    func testReadyCarriesHashThenMessagesInOrderAndDropsTypelessBodies() async throws {
        let h = LinkHarness()
        guard case .ready(let hash)? = try await h.startAndAwaitReady() else { return XCTFail("ready が来ない") }
        XCTAssertEqual(hash, h.peer.handshakeHash)
        try await h.peerSends(.object(["x": .int(1)]))            // type の無い通は捨てる
        try await h.peerSends(msg("answer", ["n": .int(7)]))
        guard case .message(let got)? = try await h.nextEvent() else { return XCTFail("message が来ない") }
        XCTAssertEqual(got, msg("answer", ["n": .int(7)]))
        h.link.close()
    }

    func testTextFrameClosesWithProtocolViolationAndCode1008() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.transport.failReceive(TextFrameReceived(), info: WebSocketCloseInfo())
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .protocolViolation)
        XCTAssertEqual(c?.message, "中継から文字の1通が届きました")
        XCTAssertEqual(h.transport.closeCode, 1008)
    }

    func testTamperedFrameClosesWithProtocolViolationAndCode1008() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        var frame = try h.peer.seal(json: msg("answer").serialized())[0]
        frame[3] ^= 0x01
        h.transport.deliver(frame)
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .protocolViolation)
        XCTAssertEqual(h.transport.closeCode, 1008)
    }

    func testBadJSONAndNonObjectBodiesCloseWithProtocolViolation() async throws {
        for body in [Data("{".utf8), Data("[1]".utf8), Data("\"text\"".utf8)] {
            let h = LinkHarness()
            _ = try await h.startAndAwaitReady()
            try await h.peerSendsBody(body)
            let c = try await closedOrNil(h.link)
            XCTAssertEqual(c?.kind, .protocolViolation, "本体 \(String(decoding: body, as: UTF8.self))")
            XCTAssertEqual(h.transport.closeCode, 1008)
        }
    }

    func testMessageBeforeCloseIsDeliveredFirst() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        try await h.peerSends(msg("operate_expired"))
        h.transport.failReceive(FakeTransport.FakeTransportClosed(), info: WebSocketCloseInfo(code: 1000, httpStatus: nil, reason: "closed by bridge"))
        guard case .message(let got)? = try await h.nextEvent() else { return XCTFail("閉じる前の通が先に見えない") }
        XCTAssertEqual(got, msg("operate_expired"))
        let end = try await h.nextEvent()
        XCTAssertNil(end, "終わった後は流れが閉じる")
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .closedByBridge)
        XCTAssertEqual(c?.code, 1000)
    }

    func testOverflowClosesAt257thMessageAndKeepsTheSameValue() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()   // ready を先に取り出して、流れを空にする
        for i in 0..<256 { try await h.peerSends(msg("beat", ["i": .int(Int64(i))])) }
        try await h.peerSends(msg("beat", ["i": .int(256)]))
        let first = try await closedOrNil(h.link)
        XCTAssertEqual(first?.kind, .overflow)
        XCTAssertNil(first?.code)
        let second = try await closedOrNil(h.link)
        XCTAssertEqual(second, first, "2回目も同じ値")
        var count = 0
        while try await h.nextEvent() != nil { count += 1 }
        XCTAssertEqual(count, 256, "受けた256件は読める。捨てられた257件目だけ無い")
    }

    /// 受け取る側が止まっていて、大きな文字列の通が続くと、件数は少なくても量の上限で overflow で閉じる（受けた分は全部読める）
    func testLargeStringMessagesOverflowByBytesWhileNobodyReads() async throws {
        let probe = msg("big", ["pad": .string(String(repeating: "a", count: 400))])
        let w = probe.estimatedMemory
        let h = LinkHarness(eventLimits: (count: 256, bytes: w * 2 + w / 2))   // 2通はちょうど入る。3通目は1通分を超える
        _ = try await h.startAndAwaitReady()   // ready を取り出して、流れを空にする
        try await h.peerSends(probe)
        try await h.peerSends(probe)
        try await h.peerSends(probe)
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .overflow, "量の上限で閉じる")
        XCTAssertNil(c?.code, "溢れで閉じるのは今と同じ（閉じる番号は付けない）")
        var got: [JSONValue] = []
        while case .message(let m)? = try await h.nextEvent() { got.append(m) }
        XCTAssertEqual(got, [probe, probe], "受けた2通は読める。3通目だけ無い")
    }

    /// 通を落とした時は、終わりの理由も必ず overflow になる（落とした直後に、ほかの理由で閉じようとする処理と重なっても）。
    /// ほかの理由になると、落とした operate_expired に気づかず、本文が閲覧のみで残る
    func testOverflowReasonWinsAgainstACloseRacingWithTheDroppedMessage() async throws {
        for round in 0..<200 {
            let h = LinkHarness(eventLimits: (count: 1, bytes: 1_000_000))
            _ = try await h.startAndAwaitReady()
            try await h.peerSends(msg("a"))
            let link = h.link
            let stop = OSAllocatedUnfairLock(initialState: false)
            defer { stop.withLock { $0 = true } }   // どの終わり方でも、空回りのスレッドを残さない
            let racers = (0..<3).map { _ in
                Thread {
                    while link.eventQueue.refusedForTest == 0 { if stop.withLock({ $0 }) { return } }
                    link.close()
                }
            }
            racers.forEach { $0.start() }
            h.transport.deliver(try h.peer.seal(json: msg("operate_expired").serialized())[0])
            let c = try await closedOrNil(link)
            XCTAssertEqual(c?.kind, .overflow, "\(round) 回目")
            if c?.kind != .overflow { return }
        }
    }

    /// 待ちが空の時は、量の上限より大きい1通でも積む（今まで通り、閉じずに届く）
    func testOneMessageBiggerThanTheByteLimitIsAcceptedWhenNothingIsWaiting() async throws {
        let probe = msg("big", ["pad": .string(String(repeating: "a", count: 400))])
        let h = LinkHarness(eventLimits: (count: 256, bytes: 100))
        _ = try await h.startAndAwaitReady()
        try await h.peerSends(probe)
        guard case .message(let first)? = try await h.nextEvent() else { return XCTFail("大きな1通が届かない") }
        XCTAssertEqual(first, probe)
        try await h.peerSends(probe)            // 取り出した後は、空になったので、また1通は入る
        guard case .message(let second)? = try await h.nextEvent() else { return XCTFail("2通目が届かない") }
        XCTAssertEqual(second, probe)
        XCTAssertFalse(h.transport.isClosed)
    }

    func testCloseIsLocalOnceAndWaitersShareTheValue() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.link.close()
        h.link.close()
        let a = try await closedOrNil(h.link)
        let b = try await closedOrNil(h.link)
        XCTAssertEqual(a?.kind, .local)
        XCTAssertEqual(a, b)
        XCTAssertEqual(h.transport.closeCode, 1000)
        XCTAssertFalse(h.link.send(msg("x")), "閉じた後の送信は false")
    }

    func testSendBeforeStartIsRejected() {
        let h = LinkHarness()
        XCTAssertFalse(h.link.send(msg("screen_open")))
        XCTAssertTrue(h.transport.sent.isEmpty)
    }

    func testSecondStartDoesNothing() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        // 期限は3つ（取り消し済みの relay・ping・renewal）。relay の待ちは、取り消された後に遅れて始まることがあるので、3つとも始まってから比べる
        let clock = h.clock
        try await withDeadline { while clock.started < 3 { await Task.yield() } }
        h.link.start()
        await h.clock.settle()
        XCTAssertEqual(h.transport.receiveCount, 1, "受けの Task は1つだけ")
        XCTAssertEqual(h.clock.started, 3, "期限も増えない")
        h.link.close()
    }

    func testSetupFailedWhenKeysCannotBeRead() async throws {
        let link = RelayLink(url: URL(string: "wss://r.example/v1/app/a/b")!, tag: nil, room: Data(), bridgePublicKey: Data(), staticPrivateKey: Data())
        link.start()
        let c = try await closedOrNil(link)
        XCTAssertEqual(c?.kind, .setupFailed)
    }
}

final class RelayLinkHandshakeTests: XCTestCase {
    private func handshakeHarness(timeouts: LinkTimeouts = .standard) -> (FakeTransport, FakeClock, RelayLink) {
        let clock = FakeClock()
        let transport = FakeTransport(clock: clock)
        let bridge = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let link = RelayLink(transport: transport, room: Data(count: 32), bridgePublicKey: bridge, staticPrivateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation, timeouts: timeouts, clock: clock)
        return (transport, clock, link)
    }

    func testConnectRefusedWith401IsUnauthorized() async throws {
        let t = FakeTransport()
        t.setConnectStatus(401)
        let clock = FakeClock()
        let real = RelayLink(transport: t, room: Data(count: 32), bridgePublicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation, staticPrivateKey: Curve25519.KeyAgreement.PrivateKey().rawRepresentation, timeouts: .standard, clock: clock)
        real.start()
        let c = try await closedOrNil(real)
        XCTAssertEqual(c?.kind, .unauthorized)
        XCTAssertEqual(c?.httpStatus, 401)
        XCTAssertEqual(c?.message, "中継に入れませんでした")
    }

    func testRelayTimeoutWhenConnectHangs() async throws {
        let (transport, clock, link) = handshakeHarness()
        transport.setConnectHang(true)
        link.start()
        try await clock.untilWaiting(1)
        clock.advance(by: .seconds(30))
        let c = try await closedOrNil(link)
        XCTAssertEqual(c?.kind, .timeout)
        XCTAssertEqual(c?.message, "PC の応答がありません（relay）")
    }

    func testHandshakeReplyTimeoutCloses() async throws {
        let (transport, clock, link) = handshakeHarness()
        link.start()
        try await transport.untilSent(1)
        try await clock.untilWaiting(1)
        clock.advance(by: .seconds(19))
        XCTAssertFalse(transport.isClosed)
        clock.advance(by: .seconds(1))
        let c = try await closedOrNil(link)
        XCTAssertEqual(c?.kind, .timeout)
        XCTAssertEqual(c?.message, "PC の応答がありません（handshake）")
    }

    func testUnreadableHandshakeReplyIsProtocolViolation() async throws {
        let (transport, _, link) = handshakeHarness()
        link.start()
        try await transport.untilSent(1)
        transport.deliver(Data(repeating: 0, count: 10))   // 握手の返事は 48 バイト
        let c = try await closedOrNil(link)
        XCTAssertEqual(c?.kind, .protocolViolation)
        XCTAssertEqual(transport.closeCode, 1008)
    }

    func testRestartDuringHandshakeIsBridgeAway() async throws {
        let (transport, _, link) = handshakeHarness()
        link.start()
        try await transport.untilSent(1)
        transport.failReceive(FakeTransport.FakeTransportClosed(), info: WebSocketCloseInfo(code: 1012, httpStatus: nil, reason: "restarting"))
        let c = try await closedOrNil(link)
        XCTAssertEqual(c?.kind, .bridgeAway)
        XCTAssertEqual(c?.code, 1012)
    }
}

final class RelayLinkSendTests: XCTestCase {
    func testFirstFrameStartsWithZeroThenBrace() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        XCTAssertTrue(h.link.send(msg("screen_close")))
        try await h.transport.untilSent(1)
        let plain = try h.peer.decrypt(h.transport.sent[0])   // 枠の層（先頭の 0x00 を含む）
        XCTAssertEqual(plain.first, 0x00)
        XCTAssertEqual(plain.dropFirst().first, UInt8(ascii: "{"))
        h.link.close()
    }

    func testBodyJustUnderTheGateGoesOutWhileClosedGateRejectsTheNextByte() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        let gateLimit = NoiseSession.maxPlain
        let under = bodyOfSize(gateLimit - 1)    // 59,999 バイト: 1通で、門が閉じていても送れる
        let over = bodyOfSize(gateLimit)         // 60,000 バイト: 門が閉じていると false
        XCTAssertEqual(under.serialized().count, gateLimit - 1)
        XCTAssertEqual(over.serialized().count, gateLimit)
        XCTAssertFalse(h.link.send(over), "門が閉じている間の大きな通は false")
        XCTAssertTrue(h.link.send(under))
        h.link.setOperable(true)
        XCTAssertTrue(h.link.send(over), "門を開けた直後の大きな通は true")
        try await h.transport.untilSent(3)   // 59,999 の1通 + 60,000 の2片
        let bodies = try h.takeSentBodies()
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual(bodies[0], under.serialized())
        XCTAssertEqual(bodies[1], over.serialized())
        h.link.close()
    }

    func testOverlongBodyIsSplitIntoFramesThatReassemble() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.link.setOperable(true)
        let big = bodyOfSize(NoiseSession.maxPlain)
        XCTAssertTrue(h.link.send(big))
        try await h.transport.untilSent(2)
        let frames = h.transport.sent
        XCTAssertEqual(frames.count, 2)
        let bodies = try h.takeSentBodies()
        XCTAssertEqual(bodies, [big.serialized()])
        h.link.close()
    }

    /// 分割した通は 3 MB/秒まで（600,000 バイトなら 0.2 秒より速く出し終えない）。混んで遅くなる分には落ちない
    func testSplitMessageIsPaced() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.link.setOperable(true)
        let begin = ContinuousClock.now
        XCTAssertTrue(h.link.send(bodyOfSize(600_000)))
        XCTAssertTrue(h.link.send(msg("next")))
        try await h.transport.untilSent(12)          // 11片と、次の1通
        XCTAssertGreaterThan(ContinuousClock.now - begin, .milliseconds(195))
        XCTAssertEqual(try h.takeSentBodies().count, 2)
        h.link.close()
    }

    func testQueueCountLimitIs256PendingMessages() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.transport.setHoldSends(true)
        XCTAssertTrue(h.link.send(msg("first")))
        try await h.transport.untilSent(1)           // 転送の中で止まった1通は、列に数えない
        for i in 0..<256 {
            XCTAssertTrue(h.link.send(msg("queued", ["i": .int(Int64(i))])), "\(i + 1)通目は列に積める")
        }
        XCTAssertFalse(h.link.send(msg("over")), "257通目の待ちで false")
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .other)   // 送信待ちのあふれ = ふつうの切断
    }

    func testQueueByteLimitIs160MB() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.link.setOperable(true)
        h.transport.setHoldSends(true)
        XCTAssertTrue(h.link.send(msg("first")))
        try await h.transport.untilSent(1)
        let part = bodyOfSize(4_000_000)
        for _ in 0..<40 {   // 合計ちょうど 160,000,000 バイトまでは積める
            XCTAssertTrue(h.link.send(part))
        }
        XCTAssertFalse(h.link.send(msg("small")), "合計が上限を1バイトでも超える通は false")
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .other)
    }
}

final class RelayLinkDeadlineTests: XCTestCase {
    func testScreenOpenedDeadlineIs20SecondsFromSending() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        XCTAssertTrue(h.link.send(msg("screen_open")))
        try await h.transport.untilSent(1)
        try await h.clock.untilWaiting(3)        // 次の ping・renewal・screen_opened の期限
        h.clock.advance(by: .seconds(19))
        XCTAssertFalse(h.transport.isClosed)
        h.clock.advance(by: .seconds(1))
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .timeout)
        XCTAssertEqual(c?.message, "PC の応答がありません（screen_opened）")
    }

    /// 画面の番号が読めない screen_opened（無い・文字列・小数）は、開く応答ではないので期限を残す（つなぎ直しで閉じる）
    func testScreenOpenedWithoutReadableNumberKeepsScreenDeadline() async throws {
        let unreadable: [(String, [String: JSONValue])] = [
            ("番号が無い", [:]),
            ("文字列", ["screen": .string("5")]),
            ("小数", ["screen": .double(5.5)]),
        ]
        for (label, extra) in unreadable {
            let h = LinkHarness()
            _ = try await h.startAndAwaitReady()
            XCTAssertTrue(h.link.send(msg("screen_open")))
            try await h.transport.untilSent(1)
            try await h.peerSends(msg("screen_opened", extra))
            try await h.clock.untilWaiting(3)    // ping・renewal・screen_opened（残っている）
            h.clock.advance(by: .seconds(19))
            XCTAssertFalse(h.transport.isClosed, label)
            h.clock.advance(by: .seconds(1))
            let c = try await closedOrNil(h.link)
            XCTAssertEqual(c?.kind, .timeout, label)
            XCTAssertEqual(c?.message, "PC の応答がありません（screen_opened）", label)
        }
    }

    /// 画面の番号が読める screen_opened は、期限を消す（正しい応答）
    func testScreenOpenedWithReadableNumberClearsScreenDeadline() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        XCTAssertTrue(h.link.send(msg("screen_open")))
        try await h.transport.untilSent(1)
        try await h.peerSends(msg("screen_opened", ["screen": .int(5)]))
        try await h.clock.untilWaiting(2)        // screen_opened の期限は消えた（ping・renewal だけ）
        h.clock.advance(by: .seconds(30))
        XCTAssertFalse(h.transport.isClosed, "番号が読める screen_opened で、期限は消える")
        h.link.close()
    }

    func testOperateOkDeadlineIs20SecondsFromSending() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        XCTAssertTrue(h.link.send(msg("operate")))
        try await h.transport.untilSent(1)
        try await h.clock.untilWaiting(3)        // ping・renewal・operate_ok の期限
        h.clock.advance(by: .seconds(20))
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .timeout)
        XCTAssertEqual(c?.message, "PC の応答がありません（operate_ok）")
    }

    /// 分割して送る通の返事の期限は、最初の片を渡す時から数える（最後の片からではない）
    func testReplyDeadlineStartsAtTheFirstPart() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.link.setOperable(true)
        h.transport.setHoldSends(true)
        XCTAssertTrue(h.link.send(msg("operate", ["pad": .string(String(repeating: "a", count: NoiseSession.maxPlain))])))
        try await h.transport.untilSent(1)       // 1片目が転送の中で止まっている
        try await h.clock.untilWaiting(4)        // ping・renewal・送信の期限・operate_ok の期限
        h.link.close()
    }

    /// 同じ要求をもう一度送ると、期限は後の方だけになる（前の期限で閉じない）
    func testSecondRequestReplacesTheDeadline() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        XCTAssertTrue(h.link.send(msg("screen_open")))
        try await h.transport.untilSent(1)
        try await h.clock.untilWaiting(3)
        h.clock.advance(by: .seconds(10))
        let started = h.clock.started
        XCTAssertTrue(h.link.send(msg("screen_open")))
        try await h.transport.untilSent(2)
        await h.clock.settle()
        XCTAssertGreaterThan(h.clock.started, started, "2回目の期限が始まっている")
        try await h.clock.untilWaiting(3)        // 前の期限は取り消された（残っていれば4つ）
        h.clock.advance(by: .seconds(19))        // 1回目から29秒・2回目から19秒
        try await h.clock.untilWaiting(3)
        XCTAssertFalse(h.transport.isClosed)
        h.clock.advance(by: .seconds(1))
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.message, "PC の応答がありません（screen_opened）")
    }

    func testCloseLeavesNoDeadlineBehind() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        XCTAssertTrue(h.link.send(msg("screen_open")))
        try await h.transport.untilSent(1)
        try await h.clock.untilWaiting(3)
        h.link.close()
        try await h.clock.untilWaiting(0)        // 24時間の期限なども、全部取り消された
    }

    func testOperateOkStartsBeatDeadlineAndBeatsKeepItAlive() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        XCTAssertTrue(h.link.send(msg("operate")))
        try await h.transport.untilSent(1)
        try await h.peerSends(msg("operate_ok"))
        try await h.clock.untilWaiting(3)        // beat の期限
        h.clock.advance(by: .seconds(10))
        try await h.peerSends(msg("beat"))             // beat で期限が延びる（20秒から数え直し）
        try await h.clock.untilWaiting(3)
        h.clock.advance(by: .seconds(10))        // 合計20秒: 最初の期限（20秒）は、10秒の beat で延びている
        XCTAssertFalse(h.transport.isClosed)
        h.clock.advance(by: .seconds(10))        // 2回目の beat から20秒
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .timeout)
        XCTAssertEqual(c?.message, "PC の応答がありません（beat）")
    }

    func testOperateExpiredClearsBeatAndScreenDeadlines() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        XCTAssertTrue(h.link.send(msg("operate")))
        try await h.transport.untilSent(1)
        try await h.peerSends(msg("operate_ok"))
        XCTAssertTrue(h.link.send(msg("screen_open")))
        try await h.transport.untilSent(2)
        try await h.clock.untilWaiting(4)
        try await h.peerSends(msg("operate_expired"))
        try await h.clock.untilWaiting(2)        // beat・screen_opened の期限が消えた
        h.clock.advance(by: .seconds(30))
        XCTAssertFalse(h.transport.isClosed)
    }

    func testPermissionDeniedAfterScreenOpenedKeepsScreenDeadline() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        XCTAssertTrue(h.link.send(msg("operate")))
        try await h.transport.untilSent(1)
        try await h.peerSends(msg("operate_ok"))       // beat の期限（20秒）
        XCTAssertTrue(h.link.send(msg("screen_open")))
        try await h.transport.untilSent(2)
        try await h.peerSends(msg("screen_opened", ["screen": .int(1)]))    // この接続で screen_opened が届いた（番号は読める）
        XCTAssertTrue(h.link.send(msg("screen_open")))   // もう一度送る（期限は今から20秒）
        try await h.transport.untilSent(3)
        try await h.clock.untilWaiting(4)        // ping・renewal・beat・screen_opened
        try await h.peerSends(.object(["type": .string("error"), "message": .string("permission denied")]))  // キーの無い
        h.clock.advance(by: .seconds(10))
        try await h.peerSends(msg("beat"))
        try await h.clock.untilWaiting(4)
        h.clock.advance(by: .seconds(10))
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .timeout)
        XCTAssertEqual(c?.message, "PC の応答がありません（screen_opened）")
    }

    func testPermissionDeniedBeforeScreenOpenedClearsScreenDeadline() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        XCTAssertTrue(h.link.send(msg("screen_open")))
        try await h.transport.untilSent(1)
        try await h.peerSends(.object(["type": .string("error"), "message": .string("permission denied")]))
        try await h.clock.untilWaiting(2)        // screen_opened の期限は消えた
        h.clock.advance(by: .seconds(30))
        XCTAssertFalse(h.transport.isClosed, "開く要求への返事ではないので、期限を消す（今までどおり）")
        h.link.close()
    }

    func testKeylessOtherErrorClearsScreenDeadline() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        XCTAssertTrue(h.link.send(msg("screen_open")))
        try await h.transport.untilSent(1)
        try await h.peerSends(.object(["type": .string("error"), "message": .string("操作できません")]))
        try await h.clock.untilWaiting(2)
        h.clock.advance(by: .seconds(30))
        XCTAssertFalse(h.transport.isClosed)
        h.link.close()
    }

    func testKeylessLaterNotFoundKeepsScreenDeadline() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        XCTAssertTrue(h.link.send(msg("screen_open")))
        try await h.transport.untilSent(1)
        try await h.peerSends(.object(["type": .string("error"), "message": .string("判断待ちが見つかりません")]))
        try await h.clock.untilWaiting(3)
        h.clock.advance(by: .seconds(20))
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.message, "PC の応答がありません（screen_opened）")
    }

    func testErrorWithNullSequenceKeepsScreenDeadline() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        XCTAssertTrue(h.link.send(msg("screen_open")))
        try await h.transport.untilSent(1)
        try await h.peerSends(.object(["type": .string("error"), "sequence": .null, "message": .string("操作できません")]))
        try await h.clock.untilWaiting(3)
        h.clock.advance(by: .seconds(19))
        XCTAssertFalse(h.transport.isClosed)
        h.clock.advance(by: .seconds(1))
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.message, "PC の応答がありません（screen_opened）")
    }

    func testStallTimeoutWhenSendNeverReturns() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.transport.setHoldSends(true)
        XCTAssertTrue(h.link.send(msg("small")))
        try await h.transport.untilSent(1)
        try await h.clock.untilWaiting(3)        // ping・renewal・送信の期限
        h.clock.advance(by: .seconds(19))
        XCTAssertFalse(h.transport.isClosed)
        h.clock.advance(by: .seconds(1))
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .timeout)
        XCTAssertEqual(c?.message, "送信が進みません")
    }

    func testStallNotTriggeredWhenSendReturnsWithin19Seconds() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.transport.setHoldSends(true)
        XCTAssertTrue(h.link.send(msg("small")))
        try await h.transport.untilSent(1)
        try await h.clock.untilWaiting(3)
        h.clock.advance(by: .seconds(19))
        h.transport.releaseHeldSends()
        try await h.clock.untilWaiting(2)        // 送信の期限は取り消された
        XCTAssertTrue(h.link.send(msg("small")))
        XCTAssertFalse(h.transport.isClosed)
        h.link.close()
    }

    /// 送信が閉じ方つきで失敗した時も、閉じた理由を読む（登録から外されたのを、受けより先の送信で見分ける）
    func testSendFailureReadsRevokedFromTheCloseReason() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.transport.failSends(FakeTransport.FakeTransportClosed(), info: WebSocketCloseInfo(code: 1008, httpStatus: nil, reason: "device revoked"))
        XCTAssertTrue(h.link.send(msg("screen_close")))
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .revoked)
        XCTAssertEqual(c?.code, 1008)
    }

    /// 送信が失敗して、閉じた理由が空なら other（今までどおり）
    func testSendFailureWithoutCloseReasonIsOther() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.transport.failSends(FakeTransport.FakeTransportClosed(), info: WebSocketCloseInfo())
        XCTAssertTrue(h.link.send(msg("screen_close")))
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .other)
        XCTAssertNil(c?.code)
    }

    /// ping が閉じ方つきで失敗した時も、閉じた理由を読む
    func testPingFailureReadsRevokedFromTheCloseReason() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.transport.failPings(FakeTransport.FakeTransportClosed(), info: WebSocketCloseInfo(code: 1008, httpStatus: nil, reason: "device revoked"))
        try await h.clock.untilWaiting(2)        // renewal・ping
        h.clock.advance(by: .seconds(45))        // ping の時点で失敗する
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .revoked)
    }

    /// ping が失敗して、閉じた理由が空なら other
    func testPingFailureWithoutCloseReasonIsOther() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.transport.failPings(FakeTransport.FakeTransportClosed(), info: WebSocketCloseInfo())
        try await h.clock.untilWaiting(2)
        h.clock.advance(by: .seconds(45))
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .other)
    }

    func testPingTimeoutWhenPongIsMissing() async throws {
        let h = LinkHarness()
        h.transport.setPingHang(true)
        _ = try await h.startAndAwaitReady()
        try await h.clock.untilWaiting(2)        // renewal・ping
        h.clock.advance(by: .seconds(45))        // 1回目の ping（返事は来ない）
        try await h.clock.untilWaiting(2)
        XCTAssertFalse(h.transport.isClosed)
        h.clock.advance(by: .seconds(45))        // 次の ping の時点で前の返事が無い
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .timeout)
        XCTAssertEqual(c?.message, "PC の応答がありません（ping）")
    }

    func testPongKeepsConnectionOpen() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        try await h.clock.untilWaiting(2)
        h.clock.advance(by: .seconds(45))
        try await h.clock.untilWaiting(2)
        h.clock.advance(by: .seconds(45))
        try await h.clock.untilWaiting(2)
        XCTAssertTrue(h.link.send(msg("small")), "返事が来ている間は閉じない")
        h.link.close()
    }

    func testRenewalAfterRenewLimitOnHandshakeOnlyConnection() async throws {
        let t = LinkTimeouts(relay: .seconds(30), reply: .seconds(20), renewLimit: .seconds(10), sendLimit: 1 << 31)
        let h = LinkHarness(timeouts: t)
        _ = try await h.startAndAwaitReady()
        try await h.clock.untilWaiting(2)
        h.clock.advance(by: .seconds(9))
        XCTAssertFalse(h.transport.isClosed)
        h.clock.advance(by: .seconds(1))
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .renewal)
    }

    func testSendLimitRenewalAfterFourFrames() async throws {
        let t = LinkTimeouts(relay: .seconds(30), reply: .seconds(20), renewLimit: .seconds(86_400), sendLimit: 4)
        let h = LinkHarness(timeouts: t)
        _ = try await h.startAndAwaitReady()
        for i in 0..<3 { XCTAssertTrue(h.link.send(msg("m", ["i": .int(Int64(i))]))) }
        try await h.transport.untilSent(3)
        XCTAssertFalse(h.transport.isClosed, "3通では閉じない")
        XCTAssertTrue(h.link.send(msg("m", ["i": .int(3)])))
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .renewal)
    }

    // 期限の時刻は、期限を張った時に決める（待ちの Task が走り出した時ではない）。
    // 「どちらが先に走るか」では見ない（混み具合で変わる）。つなぐ Task が、connect() を呼ぶ前に、自分で時計の今の時刻を読んだかで見る
    func testDeadlineIsComputedByTheTaskThatArmsIt() async throws {
        let clock = ReaderMarkClock()
        let transport = ConnectMarkTransport(clock: clock)
        let session = NoiseSession(testSend: randomBytes(32), testReceive: randomBytes(32), handshakeHash: randomBytes(64))
        let link = RelayLink(transport: transport, session: session, timeouts: .standard, clock: clock)
        let reader = EventReader(link)
        link.start()
        _ = try await reader.next()   // ready（connect() は済んでいる）
        XCTAssertEqual(transport.armedByConnectingTask, true, "中継の期限は、つなぐ Task が connect() の前に決める")
        link.close()
    }
}

/// 今の Task の見分け（同じ Task の中なら、同じ値）
private func currentTaskID() -> Int { withUnsafeCurrentTask { $0?.hashValue ?? 0 } }

/// FakeClock を包み、now を読んだ Task を覚える時計
private final class ReaderMarkClock: Clock {
    typealias Duration = Swift.Duration
    typealias Instant = FakeClock.Instant
    let base = FakeClock()
    private let readers = OSAllocatedUnfairLock(initialState: Set<Int>())
    var now: Instant {
        let id = currentTaskID()
        readers.withLock { _ = $0.insert(id) }
        return base.now
    }
    var minimumResolution: Duration { base.minimumResolution }
    func sleep(until deadline: Instant, tolerance: Duration?) async throws { try await base.sleep(until: deadline, tolerance: tolerance) }
    func wasRead(by task: Int) -> Bool { readers.withLock { $0.contains(task) } }
}

/// FakeTransport を包み、connect() を呼んだ Task が、その前に時計を読んでいたかを覚える転送
private final class ConnectMarkTransport: WebSocketTransport {
    private let base: FakeTransport
    private let clock: ReaderMarkClock
    private let armed = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    init(clock: ReaderMarkClock) { self.clock = clock; base = FakeTransport(clock: clock.base) }
    var armedByConnectingTask: Bool? { armed.withLock { $0 } }
    func connect() async throws {
        let read = clock.wasRead(by: currentTaskID())
        armed.withLock { $0 = read }
        try await base.connect()
    }
    func send(_ data: Data) async throws { try await base.send(data) }
    func receive() async throws -> Data { try await base.receive() }
    func ping() async throws { try await base.ping() }
    func close(code: Int) { base.close(code: code) }
    var closeInfo: WebSocketCloseInfo { base.closeInfo }
}

final class RelayLinkShutdownTests: XCTestCase {
    func testShutdownDropsQueuedMessagesAndSendsFinalOnes() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.transport.setHoldSends(true)
        XCTAssertTrue(h.link.send(msg("a")))
        try await h.transport.untilSent(1)           // 転送の中で止まっている
        XCTAssertTrue(h.link.send(msg("b")))
        XCTAssertTrue(h.link.send(msg("c")))
        XCTAssertTrue(h.link.send(msg("d")))
        let link = h.link
        let shutdown = Task { await link.shutdown(final: [msg("x"), msg("y")], deadline: .seconds(5)) }
        await h.clock.settle()   // shutdown が、送信待ちを捨てる状態に入るまで譲る
        h.transport.releaseHeldSends()
        try await withDeadline { await shutdown.value }
        let kind = try await closedOrNil(h.link)?.kind
        XCTAssertEqual(kind, .local)
        let bodies = try h.takeSentBodies()
        XCTAssertEqual(bodies, [msg("a").serialized(), msg("x").serialized(), msg("y").serialized()], "b・c・d は出ず、最後の2通が順に出る")
        XCTAssertFalse(h.link.send(msg("late")))
    }

    func testShutdownDeadlineClosesWithoutWaitingForTheSend() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.transport.setHoldSends(true)
        XCTAssertTrue(h.link.send(msg("a")))
        try await h.transport.untilSent(1)
        let link = h.link
        let shutdown = Task { await link.shutdown(final: [msg("x")], deadline: .seconds(5)) }
        try await h.clock.untilWaiting(4)        // ping・renewal・送信の期限・shutdown の期限
        h.clock.advance(by: .seconds(5))
        try await withDeadline { await shutdown.value }
        XCTAssertTrue(h.transport.isClosed)
        let kind = try await closedOrNil(h.link)?.kind
        XCTAssertEqual(kind, .local)
    }

    func testSendAfterShutdownBeganIsRejected() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.transport.setHoldSends(true)
        XCTAssertTrue(h.link.send(msg("a")))
        try await h.transport.untilSent(1)
        let link = h.link
        let shutdown = Task { await link.shutdown(final: [msg("x")], deadline: .seconds(5)) }
        try await h.clock.untilWaiting(4)        // shutdown の期限まで張られた = 終わり始めている
        XCTAssertFalse(h.transport.isClosed, "まだ閉じてはいない")
        XCTAssertFalse(link.send(msg("late")), "終わり始めた後は積めない")
        h.transport.releaseHeldSends()
        try await withDeadline { await shutdown.value }
        XCTAssertEqual(try h.takeSentBodies(), [msg("a").serialized(), msg("x").serialized()])
    }

    /// 分割の通を送り終えた後なら、終わりのメッセージを送る（分割の途中という印が残らない）
    func testShutdownAfterAMultiPartMessageSendsFinal() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.link.setOperable(true)
        h.transport.setHoldSends(true)
        let big = bodyOfSize(NoiseSession.maxPlain)
        XCTAssertTrue(h.link.send(big))
        try await h.transport.untilSent(1)
        h.transport.releaseHeldSendsOnce()
        try await h.transport.untilSent(2)
        try await h.clock.untilWaiting(3)        // ping・renewal・最後の片の送信の期限
        h.transport.releaseHeldSends()
        try await h.clock.untilWaiting(2)        // 最後の片を送り終えた
        await h.clock.settle()
        let link = h.link
        try await withDeadline { await link.shutdown(final: [msg("x")], deadline: .seconds(5)) }
        XCTAssertEqual(try h.takeSentBodies(), [big.serialized(), msg("x").serialized()])
    }

    func testShutdownInsideAMultiPartMessageClosesWithoutFinal() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.link.setOperable(true)
        h.transport.setHoldSends(true)
        XCTAssertTrue(h.link.send(bodyOfSize(NoiseSession.maxPlain)))
        try await h.transport.untilSent(1)           // 2片のうち1片目が転送の中
        let link = h.link
        let shutdown = Task { await link.shutdown(final: [msg("x")], deadline: .seconds(5)) }
        try await withDeadline { await shutdown.value }
        XCTAssertEqual(h.transport.sent.count, 1, "途中の片を飛ばして、終わりのメッセージを送らない")
        let kind = try await closedOrNil(h.link)?.kind
        XCTAssertEqual(kind, .local)
    }

    /// 1片目を送り終えた後でも、最後の片を送り終えるまでは「途中」
    func testShutdownWhileTheLastPartIsBeingSentClosesWithoutFinal() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.link.setOperable(true)
        h.transport.setHoldSends(true)
        XCTAssertTrue(h.link.send(bodyOfSize(NoiseSession.maxPlain)))
        try await h.transport.untilSent(1)
        h.transport.releaseHeldSendsOnce()
        try await h.transport.untilSent(2)           // 最後の片が転送の中
        let link = h.link
        try await withDeadline { await link.shutdown(final: [msg("x")], deadline: .seconds(5)) }
        XCTAssertEqual(h.transport.sent.count, 2, "送り終えるのを待たず、終わりのメッセージも送らない")
        let kind = try await closedOrNil(h.link)?.kind
        XCTAssertEqual(kind, .local)
    }

    func testCloseDropsTheQueueAndSendsNothingMore() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.transport.setHoldSends(true)
        XCTAssertTrue(h.link.send(msg("a")))
        try await h.transport.untilSent(1)
        XCTAssertTrue(h.link.send(msg("b")))
        h.link.close()
        let kind = try await closedOrNil(h.link)?.kind
        XCTAssertEqual(kind, .local)
        XCTAssertEqual(h.transport.sent.count, 1)
    }

    func testTooManyElementsClosesWithProtocolViolationAndCode1008() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        // 文字列の外の [ と , が 1,000,001 個。JSON として正しい（オブジェクトではなく配列なので、どちらにせよ断る形）
        let body = Data(("[" + String(repeating: "0,", count: 1_000_000) + "0]").utf8)
        try await h.peerSendsBody(body)
        let c = try await closedOrNil(h.link)
        XCTAssertEqual(c?.kind, .protocolViolation)
        XCTAssertEqual(h.transport.closeCode, 1008)
    }

    // 1通の上限（NoiseSession.maxMessage = 134,217,728 バイト）。ちょうどは積め、1バイト超えは積めず、接続は閉じない（128 MiB の書き出しを1本に2回入れないよう、試験を2本に分ける）
    func testOneMessageOfExactlyTheLimitIsQueued() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.link.setOperable(true)
        h.transport.setHoldSends(true)
        XCTAssertTrue(h.link.send(msg("first")))
        try await h.transport.untilSent(1)
        XCTAssertTrue(h.link.send(bodyOfSize(NoiseSession.maxMessage)), "ちょうど 134,217,728 バイトは積める")
        XCTAssertNil(h.transport.closeCode)
        h.link.close()
    }

    func testOneMessageOverTheLimitIsRefusedWithoutClosingTheConnection() async throws {
        let h = LinkHarness()
        _ = try await h.startAndAwaitReady()
        h.link.setOperable(true)
        h.transport.setHoldSends(true)
        XCTAssertTrue(h.link.send(msg("first")))
        try await h.transport.untilSent(1)
        XCTAssertFalse(h.link.send(bodyOfSize(NoiseSession.maxMessage + 1)), "1バイト超えは false")
        XCTAssertNil(h.transport.closeCode, "1通を断っても、接続は開いたまま")
        XCTAssertTrue(h.link.send(msg("small")), "断った後も、小さい通は送れる")
        h.link.close()
    }
}
