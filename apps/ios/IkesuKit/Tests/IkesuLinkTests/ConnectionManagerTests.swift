import XCTest
import os
import IkesuProtocol
import IkesuLink

/// 試験の土台: 偽の接続・偽の時計・偽の署名と、順を記録する口を1つにまとめる
@MainActor
final class Rig {
    let links: FakeLinks
    let clock: FakeClock
    let store: DecisionStore
    let cm: ConnectionManager
    /// 呼ばれた順の記録（偽の接続の呼び出しと、出来事の知らせを1本にする）
    let trace = OSAllocatedUnfairLock(initialState: [String]())
    var events: [ConnectionEvent] = []
    /// 利用者の代わりに、operate_expired で本文を閉じる受け手（Coordinator の代役）
    var autoLockOperateExpired = false

    init() {
        let links = FakeLinks()
        let clock = FakeClock()
        let store = DecisionStore()
        let trace = self.trace
        links.onMake = { link in
            let name = "L\(links.made.count - 1)"
            link.setRecorder { c in trace.withLock { $0.append("\(name):\(c)") } }
        }
        self.links = links
        self.clock = clock
        self.store = store
        self.cm = ConnectionManager(links: links, store: store, clock: clock)
        cm.onEvent = { [unowned self] e in
            self.events.append(e)
            self.trace.withLock { $0.append("E:\(e)") }
            if self.autoLockOperateExpired, case .message(let s, _, let j) = e, j.string("type") == "operate_expired" {
                self.cm.lock(source: s, reason: .operateExpired)
            }
        }
    }

    func mach(_ id: String) -> Machine {
        Machine(id: id, name: id, relay: "wss://relay.example", room: "room-\(id)", bridge: "bridge-\(id)", device: "dev", tag: "tag-\(id)", permissions: [])
    }

    /// 状態が合うまで待つ（上限は5秒。決まった時間を寝て待たない）
    func until(_ cond: () -> Bool) async throws {
        let start = ContinuousClock.now
        while !cond() {
            if ContinuousClock.now - start > .seconds(5) { throw WaitTimeout(seconds: 5) }
            await Task.yield()
        }
    }

    func hasEvent(_ pred: (ConnectionEvent) -> Bool) -> Bool { events.contains(where: pred) }
    func traceSnapshot() -> [String] { trace.withLock { $0 } }
}

func h(_ byte: UInt8) -> Data { Data(repeating: byte, count: 64) }

func cmsg(_ type: String, _ extra: [String: JSONValue] = [:]) -> JSONValue {
    var o = extra
    o["type"] = .string(type)
    return .object(o)
}

func decisionsPayload(_ ids: [String]) -> [String: JSONValue] {
    ["decisions": .array(ids.map { .object(["id": .string($0), "title": .string("題 \($0)"), "notify": .bool(true)]) })]
}

/// 握手まで進める（見出しだけの状態）
@MainActor
func handshake(_ rig: Rig, _ id: String, _ link: FakeLink, byte: UInt8 = 1) async throws {
    link.emit(.ready(handshakeHash: h(byte)))
    try await rig.until { rig.cm.sources[id]?.auth == .headingsOnly }
}

/// 操作できる状態まで進める（署名 → operate → operate_ok）
@MainActor
func makeOperable(_ rig: Rig, _ id: String, _ link: FakeLink, signer: FakeSigner = FakeSigner()) async throws {
    try await handshake(rig, id, link)
    _ = await rig.cm.unlock(signer: signer, includeSuppressed: true)
    link.emit(.message(cmsg("operate_ok")))
    try await rig.until { rig.cm.sources[id]?.auth == .operable }
}

@MainActor
final class ConnectionManagerTests: XCTestCase {

    // MARK: 出来事の表 E1〜E27

    /// E1: 握手が終わると見出しだけになり、beat は 0。知らせは handshakeDone
    func testE1_handshakeMovesToHeadingsOnlyAndClearsBeat() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        XCTAssertEqual(rig.links.made.count, 1)
        try await handshake(rig, "A", rig.links.made[0])
        XCTAssertEqual(rig.cm.sources["A"]?.beat, 0)
        XCTAssertTrue(rig.events.contains(.handshakeDone(source: "A")))
        XCTAssertFalse(rig.cm.canReadBody(source: "A"))
    }

    /// E2: 見出しだけの状態で notice を受けると見出しが入り、一覧が変わったと知らせる（知らせは入れた後）
    func testE2_noticeWhileHeadingsOnlyFillsHeadingsAndSignalsChange() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await handshake(rig, "A", a)
        a.emit(.message(cmsg("notice", decisionsPayload(["d1"]))))
        try await rig.until { rig.store.items.count == 1 }
        XCTAssertTrue(rig.store.items[0].headingOnly)
        XCTAssertTrue(rig.events.contains(.decisionsChanged(source: "A")))
    }

    /// E3: 操作できる状態の notice は無視する（本文を見出しに戻さず、知らせも出さない）
    func testE3_noticeWhileOperableIsIgnored() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        a.emit(.message(cmsg("snapshot", decisionsPayload(["d1"]))))
        try await rig.until { rig.store.items.count == 1 }
        let before = rig.events.count
        a.emit(.message(cmsg("notice", decisionsPayload(["d2"]))))
        await rig.clock.settle()
        XCTAssertEqual(rig.store.items.map(\.remoteId), ["d1"])
        XCTAssertEqual(rig.events.count, before)
    }

    /// E4: 署名を送れたら operate_ok 待ちになる。送った通は operate
    func testE4_operateSentMovesToAwaitingOperateOK() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await handshake(rig, "A", a)
        let r = await rig.cm.unlock(signer: FakeSigner(), includeSuppressed: true)
        XCTAssertEqual(r, .sent(1))
        XCTAssertEqual(rig.cm.sources["A"]?.auth, .awaitingOperateOK)
        XCTAssertEqual(a.accepted.count, 1)
        XCTAssertEqual(a.accepted.first?.string("type"), "operate")
    }

    /// E5: operate_ok で操作できる。門を開くのは知らせより前（呼ばれた順の記録で比べる）。本文を読める印と、自動の認証の抑止が外れる
    func testE5_operateOKOpensGateBeforeBecameOperable() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await handshake(rig, "A", a)
        rig.cm.suppressAutoUnlock(source: "A")
        _ = await rig.cm.unlock(signer: FakeSigner(), includeSuppressed: true)
        a.emit(.message(cmsg("operate_ok")))
        try await rig.until { rig.cm.sources["A"]?.auth == .operable }
        let t = rig.traceSnapshot()
        let gate = t.firstIndex(of: "L0:setOperable(true)")
        let event = t.firstIndex(where: { $0.hasPrefix("E:becameOperable") })
        XCTAssertNotNil(gate)
        XCTAssertNotNil(event)
        if let g = gate, let e = event { XCTAssertLessThan(g, e) }
        XCTAssertTrue(rig.cm.canReadBody(source: "A"))
        XCTAssertEqual(rig.cm.sources["A"]?.autoUnlockSuppressed, false)
    }

    /// E6: 署名を送っていない operate_ok では操作できる状態にならず、門も開かない
    func testE6_operateOKWithoutSigningIsIgnored() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await handshake(rig, "A", a)
        a.emit(.message(cmsg("operate_ok")))
        await rig.clock.settle()
        XCTAssertEqual(rig.cm.sources["A"]?.auth, .headingsOnly)
        XCTAssertFalse(rig.traceSnapshot().contains("L0:setOperable(true)"))
        XCTAssertFalse(rig.events.contains(where: { if case .becameOperable = $0 { return true }; return false }))
    }

    /// E7: 操作できる状態の snapshot で本文が入り、知らせは入れた後。今の世代で受けたことを hasSnapshot が返す
    func testE7_snapshotWhileOperableFillsBody() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        XCTAssertFalse(rig.cm.hasSnapshot(source: "A"))
        a.emit(.message(cmsg("snapshot", decisionsPayload(["d1", "d2"]))))
        try await rig.until { rig.store.items.count == 2 }
        XCTAssertFalse(rig.store.items[0].headingOnly)
        XCTAssertTrue(rig.events.contains(.decisionsChanged(source: "A")))
        XCTAssertTrue(rig.cm.hasSnapshot(source: "A"))
    }

    /// E8: 操作できない状態の snapshot は無視する
    func testE8_snapshotWhileHeadingsOnlyIsIgnored() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await handshake(rig, "A", a)
        a.emit(.message(cmsg("snapshot", decisionsPayload(["d1"]))))
        await rig.clock.settle()
        XCTAssertTrue(rig.store.items.isEmpty)
        XCTAssertFalse(rig.cm.hasSnapshot(source: "A"))
        XCTAssertFalse(rig.events.contains(.decisionsChanged(source: "A")))
    }

    /// E9: operate_expired は .message で知らせるだけで、状態は変えない（接続も閉じない）
    func testE9_operateExpiredIsPassedAsMessageWithoutStateChange() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        let gen = rig.cm.sources["A"]?.generation
        a.emit(.message(cmsg("operate_expired")))
        try await rig.until { rig.hasEvent { if case .message(_, _, let j) = $0 { return j.string("type") == "operate_expired" }; return false } }
        XCTAssertEqual(rig.cm.sources["A"]?.auth, .operable)
        XCTAssertEqual(rig.cm.sources["A"]?.generation, gen)
        XCTAssertFalse(a.calls.contains(.close))
    }

    /// E10・E11・E12: ②の手順（lock）は、接続を閉じずに見出しだけにする。世代は変わらず、門は閉じる
    func testE10_E11_E12_lockKeepsConnectionAndHidesBody() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        a.emit(.message(cmsg("snapshot", decisionsPayload(["d1"]))))
        try await rig.until { rig.store.items.count == 1 }
        let gen = rig.cm.sources["A"]?.generation
        for reason in [LockReason.operateRequired, .operateRejected, .operateExpired] {
            rig.cm.lock(source: "A", reason: reason)
            XCTAssertEqual(rig.cm.sources["A"]?.auth, .headingsOnly)
            XCTAssertEqual(rig.cm.sources["A"]?.generation, gen)
            XCTAssertTrue(rig.store.items.allSatisfy { $0.headingOnly })
            XCTAssertFalse(rig.cm.canReadBody(source: "A"))
            XCTAssertTrue(rig.events.contains(.locked(source: "A", reason: reason)))
            try await makeOperable(rig, "A", a)   // 次の round のために操作できる状態へ戻す
        }
        XCTAssertTrue(a.calls.contains(.setOperable(false)))
        XCTAssertFalse(a.calls.contains(.close))
    }

    /// E13・E14: sequence のある error・answer_result は、そのまま .message で今の世代として知らせる
    func testE13_E14_sequencedErrorAndAnswerResultArePassed() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        let gen = rig.cm.sources["A"]?.generation
        a.emit(.message(cmsg("answer_result", ["sequence": .string("s1")])))
        a.emit(.message(cmsg("error", ["sequence": .string("s2"), "message": .string("x")])))
        try await rig.until { rig.events.filter { if case .message = $0 { return true }; return false }.count == 2 }
        for e in rig.events {
            if case .message(let s, let g, _) = e { XCTAssertEqual(s, "A"); XCTAssertEqual(g, gen) }
        }
        XCTAssertEqual(rig.cm.sources["A"]?.auth, .operable)
    }

    /// E16・E17: media_*・screen_* は .message で渡す（今の世代）
    func testE16_E17_mediaAndScreenMessagesArePassed() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        a.emit(.message(cmsg("media_chunk", ["request_id": .string("r1")])))
        a.emit(.message(cmsg("screen_data", ["screen": .int(3)])))
        try await rig.until { rig.events.filter { if case .message = $0 { return true }; return false }.count == 2 }
        let types = rig.events.compactMap { e -> String? in
            if case .message(_, _, let j) = e { return j.string("type") }
            return nil
        }
        XCTAssertEqual(types, ["media_chunk", "screen_data"])
    }

    /// E18: 古い世代の出来事は、無条件に捨てる（③で世代を無効にした後に届いたもの）
    func testE18_staleGenerationIsDropped() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        _ = rig.cm.beginShutdown()
        let n = rig.events.count
        let before = rig.traceSnapshot().count
        a.emit(.message(cmsg("operate_ok")))
        a.emit(.message(cmsg("snapshot", decisionsPayload(["d1"]))))
        a.emit(.message(cmsg("operate_expired")))
        a.emit(.ready(handshakeHash: h(9)))
        await rig.clock.settle()
        XCTAssertEqual(rig.events.count, n)
        XCTAssertTrue(rig.store.items.isEmpty)
        XCTAssertFalse(rig.traceSnapshot().dropFirst(before).contains(where: { $0.hasPrefix("L0:setOperable(true)") }))
    }

    /// E19（本文が読めた）: 操作できた後に timeout で切れると、本文は閲覧のみで残り、2秒後につなぎ直す
    func testE19_timeoutKeepsReadableBodyAndRetriesAfterTwoSeconds() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        a.emit(.message(cmsg("snapshot", decisionsPayload(["d1"]))))
        try await rig.until { rig.store.items.count == 1 }
        a.finish(LinkClose(kind: .timeout))
        try await rig.until { rig.events.contains(.transportLost(source: "A")) }
        XCTAssertEqual(rig.cm.sources["A"]?.auth, .disconnected)
        XCTAssertTrue(rig.cm.canReadBody(source: "A"))
        XCTAssertTrue(rig.store.items.first?.readOnly ?? false)
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .seconds(2))
        try await rig.until { rig.links.made.count == 2 }
    }

    /// E19（本文が読めない）: 一度も操作できていない PC は、切れても見出しだけ
    func testE19_notReadableLeavesHeadingsOnly() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await handshake(rig, "A", a)
        a.emit(.message(cmsg("notice", decisionsPayload(["d1"]))))
        try await rig.until { rig.store.items.count == 1 }
        a.finish(LinkClose(kind: .other))
        try await rig.until { rig.events.contains(.transportLost(source: "A")) }
        XCTAssertFalse(rig.cm.canReadBody(source: "A"))
        XCTAssertFalse(rig.store.items.first?.readOnly ?? true)
        XCTAssertTrue(rig.store.items.first?.headingOnly ?? false)
    }

    /// E19（上限で自分から閉じた = renewal）は、ふつうの切断と同じ道
    func testE19_E26_renewalIsSameAsTransportLost() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        a.finish(LinkClose(kind: .renewal))
        try await rig.until { rig.events.contains(.transportLost(source: "A")) }
        XCTAssertTrue(rig.cm.canReadBody(source: "A"))
        try await rig.clock.untilWaiting(1)
    }

    /// E20: 取り消し（revoked）は、見出しも消して、つなぎ直しを予約しない。待ちが残らない
    func testE20_revokedLocksAndNeverRetries() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        a.emit(.message(cmsg("snapshot", decisionsPayload(["d1"]))))
        try await rig.until { rig.store.items.count == 1 }
        a.finish(LinkClose(kind: .revoked))
        try await rig.until { rig.events.contains(.locked(source: "A", reason: .revoked)) }
        XCTAssertTrue(rig.store.items.isEmpty)
        XCTAssertEqual(rig.cm.sources["A"]?.revoked, true)
        XCTAssertEqual(rig.cm.sources["A"]?.lastClose, .revoked)
        XCTAssertEqual(rig.clock.waiting, 0)
        rig.clock.advance(by: .seconds(3600))
        await rig.clock.settle()
        XCTAssertEqual(rig.links.attempts, 1)
    }

    /// E20 の後: 前面へ戻った（値が変わった）時だけ1回試す。握手が終わると取り消しの印が下りる
    func testE20_revokedRetriedOnlyOnForegroundReturnAndClearedByHandshake() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        a.finish(LinkClose(kind: .revoked))
        try await rig.until { rig.cm.sources["A"]?.revoked == true }
        rig.cm.setForeground(true)   // 同じ値: 試さない
        rig.cm.setForeground(true)
        await rig.clock.settle()
        XCTAssertEqual(rig.links.attempts, 1)
        rig.cm.setForeground(false)
        rig.cm.setForeground(true)   // 値が変わった: 1回だけ試す
        XCTAssertEqual(rig.links.attempts, 2)
        try await handshake(rig, "A", rig.links.made[1])
        XCTAssertEqual(rig.cm.sources["A"]?.revoked, false)
    }

    /// E20 の印の間に、握手の前に別の理由で終わっても、待ちは予約しない（timeout・試した作成の失敗）
    func testE20_revokedFlagHoldsNoWaitForOtherCloses() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        a.finish(LinkClose(kind: .revoked))
        try await rig.until { rig.cm.sources["A"]?.revoked == true }
        rig.cm.setForeground(false)
        rig.cm.setForeground(true)
        XCTAssertEqual(rig.links.attempts, 2)
        rig.links.made[1].finish(LinkClose(kind: .timeout))
        try await rig.until { rig.cm.sources["A"]?.auth == .disconnected && rig.cm.sources["A"]?.lastClose == .timeout }
        await rig.clock.settle()   // 待ちが始まるなら、ここで始まる（始まる前に数えない）
        XCTAssertEqual(rig.clock.started, 0)
        rig.clock.advance(by: .seconds(3600))
        await rig.clock.settle()
        XCTAssertEqual(rig.links.attempts, 2)
        XCTAssertEqual(rig.cm.sources["A"]?.revoked, true)
        // 作成の失敗（E27）でも、予約しない
        rig.cm.setForeground(false)
        rig.links.failNext = .badURL
        rig.cm.setForeground(true)
        XCTAssertEqual(rig.links.attempts, 3)
        XCTAssertEqual(rig.clock.waiting, 0)
        rig.clock.advance(by: .seconds(3600))
        await rig.clock.settle()
        XCTAssertEqual(rig.links.attempts, 3)
    }

    /// E21: 復号の失敗・形の違う通は、本文を閉じて残さず、理由を区別して知らせ、2秒後につなぎ直す
    func testE21_protocolViolationLocksAndRetriesAfterTwoSeconds() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        a.emit(.message(cmsg("snapshot", decisionsPayload(["d1"]))))
        try await rig.until { rig.store.items.count == 1 }
        a.finish(LinkClose(kind: .protocolViolation))
        try await rig.until { rig.events.contains(.locked(source: "A", reason: .protocolViolation)) }
        XCTAssertFalse(rig.events.contains(.transportLost(source: "A")))
        XCTAssertFalse(rig.cm.canReadBody(source: "A"))
        XCTAssertTrue(rig.store.items.first?.headingOnly ?? false)
        XCTAssertFalse(rig.store.items.first?.readOnly ?? true)
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .seconds(2))
        try await rig.until { rig.links.made.count == 2 }
    }

    /// E21: 受信のあふれ・理由不明の 1008 は、それぞれの理由で知らせる（本文は残さない）
    func testE21_overflowAndUnknownPolicyReportTheirReasons() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A"), rig.mach("B")])
        let a = rig.links.made[0], b = rig.links.made[1]
        _ = a; _ = b
        // 両方を操作できる状態にする（署名は1つにまとめて送る）
        let signer = FakeSigner()
        try await handshake(rig, "A", a, byte: 1)
        try await handshake(rig, "B", b, byte: 2)
        _ = await rig.cm.unlock(signer: signer, includeSuppressed: true)
        a.emit(.message(cmsg("operate_ok")))
        b.emit(.message(cmsg("operate_ok")))
        try await rig.until { rig.cm.sources["A"]?.auth == .operable && rig.cm.sources["B"]?.auth == .operable }
        a.emit(.message(cmsg("snapshot", decisionsPayload(["d1"]))))
        try await rig.until { rig.store.items.count == 1 }
        a.finish(LinkClose(kind: .overflow))
        b.finish(LinkClose(kind: .unknownPolicy))
        try await rig.until { rig.events.contains(.locked(source: "A", reason: .overflow)) && rig.events.contains(.locked(source: "B", reason: .unknownPolicyClose)) }
        XCTAssertFalse(rig.events.contains(.transportLost(source: "A")))
        XCTAssertTrue(rig.store.items.allSatisfy { $0.headingOnly && !$0.readOnly })
    }

    /// E27: 接続を作れなかったら、作らず・始めず・見出しだけにし、自動では試さない（前面へ戻った時に1回だけ）
    func testE27_makeLinkFailureLocksWithoutRetryUntilForegroundReturn() async throws {
        let rig = Rig()
        rig.links.failNext = .badURL
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        try await rig.until { rig.events.contains(.locked(source: "A", reason: .prepareFailed)) }
        XCTAssertEqual(rig.cm.sources["A"]?.auth, .disconnected)
        XCTAssertEqual(rig.cm.sources["A"]?.lastClose, .setupFailed)
        XCTAssertNotNil(rig.cm.sources["A"]?.lastError)
        XCTAssertTrue(rig.links.made.isEmpty)
        XCTAssertEqual(rig.links.attempts, 1)
        XCTAssertEqual(rig.clock.waiting, 0)
        rig.clock.advance(by: .seconds(3600))
        await rig.clock.settle()
        XCTAssertEqual(rig.links.attempts, 1)
        rig.cm.setForeground(false)
        rig.cm.setForeground(true)
        XCTAssertEqual(rig.links.attempts, 2)
        XCTAssertEqual(rig.links.made.count, 1)
        XCTAssertTrue(rig.links.made[0].calls.contains(.start))
    }

    /// E27: 1台が作れなくても、ほかの PC はつながる
    func testE27_otherPCsStillConnect() async throws {
        let rig = Rig()
        rig.links.failNext = .keyUnavailable("x")
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A"), rig.mach("B")])
        try await rig.until { rig.events.contains(.locked(source: "A", reason: .prepareFailed)) }
        XCTAssertEqual(rig.links.made.count, 1)
        XCTAssertEqual(rig.cm.sources["B"]?.auth, .connecting)
    }

    /// E27: 操作できていた PC が、つなぎ直しで作れなくなったら、本文を残さず見出しだけにする
    func testE27_afterOperableLossShowsHeadingsOnly() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        a.emit(.message(cmsg("snapshot", decisionsPayload(["d1"]))))
        try await rig.until { rig.store.items.count == 1 }
        a.finish(LinkClose(kind: .timeout))
        try await rig.until { rig.events.contains(.transportLost(source: "A")) }
        XCTAssertTrue(rig.store.items.first?.readOnly ?? false)
        rig.links.failNext = .keyUnavailable("x")
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .seconds(2))
        try await rig.until { rig.events.contains(.locked(source: "A", reason: .prepareFailed)) }
        XCTAssertFalse(rig.cm.canReadBody(source: "A"))
        XCTAssertTrue(rig.store.items.allSatisfy { $0.headingOnly && !$0.readOnly })
    }

    /// E27: 一覧を足しても、作れなかった PC は試さない（残っている PC には触らない）
    func testE27_setMachinesDoesNotRetryFailedPC() async throws {
        let rig = Rig()
        rig.links.failNext = .badURL
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        XCTAssertEqual(rig.links.attempts, 1)
        rig.cm.setMachines([rig.mach("A"), rig.mach("B")])
        XCTAssertEqual(rig.links.attempts, 2)
        XCTAssertEqual(rig.links.made.count, 1)
    }

    /// E27: 鍵の作り直しが成功しても、作れなかった PC は試さない。ほかの PC は1つずつ試す
    func testE27_keyChangeFinishedDoesNotRetryFailedPC() async throws {
        let rig = Rig()
        rig.links.failNext = .badURL
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A"), rig.mach("B")])
        try await rig.until { rig.links.made.count == 1 }
        let b = rig.links.made[0]
        try await handshake(rig, "B", b)
        rig.cm.resetForKeyChange()
        rig.cm.keyChangeFinished()
        XCTAssertEqual(rig.links.attempts, 3)   // A(失敗)・B(初回)・B(鍵の後)
        XCTAssertEqual(rig.links.made.count, 2)
        rig.cm.connectDisconnected()
        XCTAssertEqual(rig.links.attempts, 4)   // A は前面へ戻った・回線が戻った の1回として試す
    }

    /// E23: 鍵の作り直しは、全部の接続を閉じ（close）、見出しだけにし、自動の認証を止め、PC ごとに1回知らせる
    func testE23_resetForKeyChangeLocksAllAndSuppresses() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A"), rig.mach("B")])
        let a = rig.links.made[0], b = rig.links.made[1]
        try await makeOperable(rig, "A", a, signer: FakeSigner())
        try await makeOperable(rig, "B", b, signer: FakeSigner())
        rig.cm.resetForKeyChange()
        XCTAssertTrue(rig.events.contains(.locked(source: "A", reason: .keyRegenerated)))
        XCTAssertTrue(rig.events.contains(.locked(source: "B", reason: .keyRegenerated)))
        XCTAssertTrue(a.calls.contains(.close))
        XCTAssertTrue(b.calls.contains(.close))
        XCTAssertFalse(a.calls.contains(.shutdown([])))
        XCTAssertTrue(rig.store.items.allSatisfy { $0.headingOnly })
        XCTAssertEqual(rig.cm.sources["A"]?.autoUnlockSuppressed, true)
        XCTAssertEqual(rig.cm.sources["B"]?.autoUnlockSuppressed, true)
        // 古い接続から後で届いた operate_ok は無視する
        let n = rig.events.count
        a.emit(.message(cmsg("operate_ok")))
        await rig.clock.settle()
        XCTAssertEqual(rig.events.count, n)
        XCTAssertEqual(rig.cm.sources["A"]?.auth, .disconnected)
    }

    /// E23 (6): 鍵の変更が成功するまでは、どの道からもつながない。成功後に、取り消し・E27 以外の PC をつなぐ
    func testE23_keyChangeBlocksConnectionsUntilFinished() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        _ = rig.cm.beginShutdown()
        rig.cm.resetForKeyChange()
        let n = rig.links.attempts
        rig.cm.setForeground(false)
        rig.cm.setForeground(true)
        rig.cm.connectDisconnected()
        rig.clock.advance(by: .seconds(3600))
        await rig.clock.settle()
        XCTAssertEqual(rig.links.attempts, n)
        rig.cm.keyChangeFinished()
        XCTAssertEqual(rig.links.attempts, n)   // 閉じる処理が残っている間は、つながない
        await rig.cm.finishShutdown(finals: [:], deadline: .seconds(2))
        XCTAssertEqual(rig.links.attempts, n + 1)
    }

    // MARK: ②・③ と、待ちの取り消し

    /// 切れ方の分け方: local は何も知らせない（先に世代を無効にしてある時と同じ）
    func testCloseLocalSendsNoEvent() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        let n = rig.events.count
        a.finish(LinkClose(kind: .local))
        await rig.clock.settle()
        XCTAssertEqual(rig.events.count, n)
        XCTAssertEqual(rig.clock.waiting, 0)
    }

    /// 1001・1012・1013（bridgeAway）は、2秒で、回数を増やさずにつなぎ直す
    func testBridgeAwayRetriesEveryTwoSecondsWithoutGrowing() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        for expectedAttempts in 2...4 {
            try await rig.until { rig.links.made.count == expectedAttempts - 1 }
            rig.links.made[expectedAttempts - 2].finish(LinkClose(kind: .bridgeAway))
            try await rig.clock.untilWaiting(1)
            rig.clock.advance(by: .seconds(1))
            await rig.clock.settle()
            XCTAssertEqual(rig.links.made.count, expectedAttempts - 1)
            rig.clock.advance(by: .seconds(1))
            try await rig.until { rig.links.made.count == expectedAttempts }
        }
    }

    /// HTTP 401・1008 rate limit は、初回から60秒に固定する
    func testUnauthorizedRetriesAfterSixtySecondsEveryTime() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        for round in 2...3 {
            let link = rig.links.made[round - 2]
            link.finish(LinkClose(kind: .unauthorized))
            try await rig.clock.untilWaiting(1)
            rig.clock.advance(by: .seconds(59))
            await rig.clock.settle()
            XCTAssertEqual(rig.links.made.count, round - 1)
            rig.clock.advance(by: .seconds(1))
            try await rig.until { rig.links.made.count == round }
        }
    }

    /// 握手の前の失敗の続き: 2・4・8・16・32・60・60 秒（6回目から60秒）
    func testBackoffSequenceWithoutHandshake() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let expected: [Int] = [2, 4, 8, 16, 32, 60, 60]
        for (i, secs) in expected.enumerated() {
            try await rig.until { rig.links.made.count == i + 1 }
            rig.links.made[i].finish(LinkClose(kind: .timeout))
            try await rig.clock.untilWaiting(1)
            rig.clock.advance(by: .seconds(secs - 1))
            await rig.clock.settle()
            XCTAssertEqual(rig.links.made.count, i + 1, "\(i) 回目の待ちは \(secs) 秒")
            rig.clock.advance(by: .seconds(1))
            try await rig.until { rig.links.made.count == i + 2 }
        }
    }

    /// 前面へ戻った・回線が戻った（connectDisconnected）は、つなぎ直しの回数を 0 に戻し、今つなぐ
    func testConnectDisconnectedResetsAttemptsAndConnectsNow() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        for i in 0..<3 {
            try await rig.until { rig.links.made.count == i + 1 }
            rig.links.made[i].finish(LinkClose(kind: .timeout))
            try await rig.clock.untilWaiting(1)
            rig.clock.advance(by: .seconds([2, 4, 8][i]))
            await rig.clock.settle()
        }
        try await rig.until { rig.links.made.count == 4 }
        rig.links.made[3].finish(LinkClose(kind: .timeout))
        try await rig.clock.untilWaiting(1)
        rig.cm.connectDisconnected()
        XCTAssertEqual(rig.links.made.count, 5)
        XCTAssertEqual(rig.clock.waiting, 0)
        rig.links.made[4].finish(LinkClose(kind: .timeout))
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .seconds(2))
        try await rig.until { rig.links.made.count == 6 }
    }

    /// 待ちの間に別の道で試したら、古い待ちは取り消されている。同じ PC は2本つながない
    func testOtherPathCancelsWaitAndOnlyOneConnection() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        rig.links.made[0].finish(LinkClose(kind: .timeout))
        try await rig.clock.untilWaiting(1)
        rig.cm.connectDisconnected()
        rig.cm.connectDisconnected()
        try await rig.clock.untilWaiting(0)
        XCTAssertEqual(rig.links.made.count, 2)
        rig.clock.advance(by: .seconds(3600))
        await rig.clock.settle()
        XCTAssertEqual(rig.links.made.count, 2)
    }

    /// 待ちの間に別の道で試して、作れなかった（E27）場合も、古い待ちは明けない
    func testWaitCancelledWhenOtherPathFailsToMake() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        rig.links.made[0].finish(LinkClose(kind: .timeout))
        try await rig.clock.untilWaiting(1)
        rig.links.failNext = .badURL
        rig.cm.connectDisconnected()
        try await rig.clock.untilWaiting(0)
        rig.clock.advance(by: .seconds(3600))
        await rig.clock.settle()
        XCTAssertEqual(rig.links.attempts, 2)
    }

    /// PC を消すと、その PC の待ちだけ止まる。残りの PC の待ちは元の期限のまま
    func testRemovedWhileWaitingDoesNotDisturbOthers() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A"), rig.mach("B")])
        rig.links.made[0].finish(LinkClose(kind: .timeout))
        rig.links.made[1].finish(LinkClose(kind: .timeout))
        try await rig.clock.untilWaiting(2)
        rig.clock.advance(by: .seconds(1))
        rig.cm.setMachines([rig.mach("B")])
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .seconds(1))
        try await rig.until { rig.links.attempts == 3 }
        XCTAssertEqual(rig.links.made.count, 3)
        XCTAssertNil(rig.cm.sources["A"])
    }

    /// 待ちの間に PC を消しても、増えない
    func testRemovedWhileWaitingStopsWait() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        rig.links.made[0].finish(LinkClose(kind: .timeout))
        try await rig.clock.untilWaiting(1)
        rig.cm.setMachines([])
        try await rig.clock.untilWaiting(0)
        rig.clock.advance(by: .seconds(3600))
        await rig.clock.settle()
        XCTAssertEqual(rig.links.attempts, 1)
    }

    /// 消した PC の接続は、同期の close で閉じる（shutdown は使わない）。
    /// 片付けの知らせ（machineRemoved）は、先に呼ぶ lock の1回だけ。一覧の入れ替えは、もう一度知らせない
    func testSetMachinesRemovedConnectionIsClosedNotShutdown() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        rig.cm.lock(source: "A", reason: .machineRemoved)
        XCTAssertFalse(a.calls.contains(.close), "lock は、接続を閉じない")
        rig.cm.setMachines([])
        XCTAssertTrue(a.calls.contains(.close))
        XCTAssertFalse(a.calls.contains(where: { if case .shutdown = $0 { return true }; return false }))
        XCTAssertNil(rig.cm.sources["A"])
        XCTAssertEqual(rig.events.filter { $0 == .locked(source: "A", reason: .machineRemoved) }.count, 1)
        XCTAssertFalse(rig.cm.canReadBody(source: "A"))
        XCTAssertTrue(rig.store.items.isEmpty)
    }

    /// 新しい PC は、前面にいる時だけつなぎ始める
    func testSetMachinesNewPCConnectsOnlyWhenCanConnect() async throws {
        let rig = Rig()
        rig.cm.setMachines([rig.mach("A")])
        XCTAssertEqual(rig.links.attempts, 0)
        rig.cm.setForeground(true)
        XCTAssertEqual(rig.links.attempts, 1)
        XCTAssertEqual(rig.cm.sources["A"]?.auth, .connecting)
    }

    /// 裏にいる間は、どの道からもつながない
    func testBackgroundNeverConnects() async throws {
        let rig = Rig()
        rig.cm.setMachines([rig.mach("A")])
        rig.cm.connectDisconnected()
        rig.clock.advance(by: .seconds(3600))
        await rig.clock.settle()
        XCTAssertEqual(rig.links.attempts, 0)
    }

    /// 裏へ回る: 接続を固めて世代を無効にし、門を閉じる。終わりは shutdown で送り、close は使わない。前面がなければ、閉じ終わってもつながない
    func testBeginShutdownFreezesAndShutsDownWithoutReconnect() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A"), rig.mach("B")])
        let a = rig.links.made[0], b = rig.links.made[1]
        try await makeOperable(rig, "A", a)
        try await handshake(rig, "B", b)
        rig.cm.setForeground(false)
        let targets = rig.cm.beginShutdown()
        XCTAssertEqual(targets.map(\.source), ["A", "B"])
        XCTAssertEqual(targets.first?.wasOperable, true)
        XCTAssertEqual(targets.last?.wasOperable, false)
        XCTAssertTrue(a.calls.contains(.setOperable(false)))
        XCTAssertFalse(a.calls.contains(.close))
        let final = cmsg("operate_end")
        await rig.cm.finishShutdown(finals: ["A": [final]], deadline: .seconds(2))
        XCTAssertTrue(a.calls.contains(.shutdown([final])))
        XCTAssertTrue(b.calls.contains(.shutdown([])))
        XCTAssertEqual(rig.links.attempts, 2)
        XCTAssertTrue(rig.cm.canConnect == false)
    }

    /// 閉じる処理の途中で前面へ戻ったら、閉じ終わった時に PC ごとに1つだけつなぐ
    func testFinishShutdownConnectsOncePerPCWhenForegroundDuringClosing() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A"), rig.mach("B")])
        let a = rig.links.made[0], b = rig.links.made[1]
        try await makeOperable(rig, "A", a)
        try await handshake(rig, "B", b)
        rig.cm.setForeground(false)
        _ = rig.cm.beginShutdown()
        a.setShutdownHold(true)
        b.setShutdownHold(true)
        let job = Task { await rig.cm.finishShutdown(finals: [:], deadline: .seconds(2)) }
        try await rig.until { a.calls.contains(where: { if case .shutdown = $0 { return true }; return false }) && b.calls.contains(where: { if case .shutdown = $0 { return true }; return false }) }
        rig.cm.setForeground(true)
        XCTAssertEqual(rig.links.attempts, 2)   // 閉じ終わるまではつながない
        a.releaseShutdown()
        b.releaseShutdown()
        await job.value
        XCTAssertEqual(rig.links.attempts, 4)
        XCTAssertEqual(rig.links.made.count, 4)
    }

    /// 閉じる処理の途中で、前面へ戻り、鍵を作り直し、成功させても、閉じ終わるまでつながない
    func testFinishShutdownWaitsForKeyChangeAndForeground() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        rig.cm.setForeground(false)
        _ = rig.cm.beginShutdown()
        a.setShutdownHold(true)
        let job = Task { await rig.cm.finishShutdown(finals: [:], deadline: .seconds(2)) }
        try await rig.until { a.calls.contains(where: { if case .shutdown = $0 { return true }; return false }) }
        rig.cm.setForeground(true)
        rig.cm.resetForKeyChange()
        rig.cm.keyChangeFinished()
        XCTAssertEqual(rig.links.attempts, 1)
        a.releaseShutdown()
        await job.value
        XCTAssertEqual(rig.links.attempts, 2)
    }

    /// 2回目の finishShutdown は shutdown を呼ばず、同じ終わりを待つ。つなぐのは、印を下ろした回の1回だけ
    func testSecondFinishShutdownWaitsWithoutSecondShutdown() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        rig.cm.setForeground(false)
        _ = rig.cm.beginShutdown()
        a.setShutdownHold(true)
        let first = Task { await rig.cm.finishShutdown(finals: [:], deadline: .seconds(2)) }
        try await rig.until { a.calls.contains(where: { if case .shutdown = $0 { return true }; return false }) }
        rig.cm.setForeground(true)
        rig.cm.setForeground(false)
        let extra = rig.cm.beginShutdown()
        XCTAssertTrue(extra.isEmpty)
        let second = Task { await rig.cm.finishShutdown(finals: [:], deadline: .seconds(2)) }
        rig.cm.setForeground(true)
        a.releaseShutdown()
        await first.value
        await second.value
        XCTAssertEqual(a.calls.filter { if case .shutdown = $0 { return true }; return false }.count, 1)
        XCTAssertEqual(rig.links.attempts, 2)
    }

    /// (エ) つなぐのは、印を下ろした回だけ: 止めたままの閉じる処理を、前面の出し入れと2回目の裏へ回すを重ねても、
    /// 閉じ終わった時の1回だけつなぎ、その1回が作れなければ（E27）そこで止まる
    func testFinishShutdownConnectsOnlyOnTheLoweringCall() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        rig.cm.setForeground(false)
        _ = rig.cm.beginShutdown()
        a.setShutdownHold(true)
        let first = Task { await rig.cm.finishShutdown(finals: [:], deadline: .seconds(2)) }
        try await rig.until { a.calls.contains(where: { if case .shutdown = $0 { return true }; return false }) }
        rig.cm.setForeground(true)
        rig.cm.setForeground(false)
        _ = rig.cm.beginShutdown()
        let second = Task { await rig.cm.finishShutdown(finals: [:], deadline: .seconds(2)) }
        rig.cm.setForeground(true)
        rig.links.failNext = .badURL
        a.releaseShutdown()
        await first.value
        await second.value
        XCTAssertEqual(rig.links.attempts, 2)   // 閉じ終わった時の1回だけ（失敗した）
        XCTAssertTrue(rig.links.made.count == 1)
        XCTAssertEqual(rig.cm.sources["A"]?.lastClose, .setupFailed)
        XCTAssertEqual(rig.clock.waiting, 0)
    }

    /// 裏にいる間は、閉じ終わるまでも、待ちの時間が進んでも、つながない。閉じ終わった後も、前面でなければ始めない
    func testBackgroundShutdownNoConnectFromAnyPath() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        rig.cm.setForeground(false)
        _ = rig.cm.beginShutdown()
        rig.cm.connectDisconnected()
        rig.clock.advance(by: .seconds(3600))
        await rig.clock.settle()
        await rig.cm.finishShutdown(finals: [:], deadline: .seconds(2))
        rig.cm.connectDisconnected()
        rig.clock.advance(by: .seconds(3600))
        await rig.clock.settle()
        XCTAssertEqual(rig.links.attempts, 1)
    }

    /// beat は、つなぎ直して握手が終わったら 0 に戻る
    func testBeatResetsOnReconnect() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await handshake(rig, "A", a)
        a.emit(.message(cmsg("beat", ["n": .int(3)])))
        try await rig.until { rig.cm.sources["A"]?.beat == 3 }
        a.finish(LinkClose(kind: .timeout))
        try await rig.until { rig.cm.sources["A"]?.auth == .disconnected }
        try await rig.clock.untilWaiting(1)
        rig.cm.connectDisconnected()
        try await handshake(rig, "A", rig.links.made[1])
        XCTAssertEqual(rig.cm.sources["A"]?.beat, 0)
    }

    /// 鍵の作り直しが失敗したままの閉じる処理の終わりでは、つながない
    func testFinishShutdownDoesNotConnectWhileKeyChangeBlocked() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        _ = rig.cm.beginShutdown()
        rig.cm.resetForKeyChange()
        await rig.cm.finishShutdown(finals: [:], deadline: .seconds(2))
        XCTAssertEqual(rig.links.attempts, 1)
        rig.cm.keyChangeFinished()
        XCTAssertEqual(rig.links.attempts, 2)
    }

    /// 3つの条件（前面・閉じる処理・鍵の禁止）の8通りで canConnect を比べる
    func testCanConnectOverAllEightCombinations() async throws {
        for bits in 0..<8 {
            let rig = Rig()
            let fg = bits & 1 != 0, closing = bits & 2 != 0, key = bits & 4 != 0
            if fg { rig.cm.setForeground(true) }
            if closing { _ = rig.cm.beginShutdown() }
            if key { rig.cm.resetForKeyChange() }
            XCTAssertEqual(rig.cm.canConnect, fg && !closing && !key, "組み合わせ \(bits)")
        }
    }

    /// 裏へ回っている間の鍵の作り直しは、前面へ戻っても、閉じ終わっても、つながない（鍵の禁止は解けるまで残る）
    func testKeyChangeBlockSurvivesBackground() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        rig.cm.resetForKeyChange()
        XCTAssertEqual(rig.links.attempts, 1)
        rig.cm.setForeground(false)
        rig.cm.setForeground(true)
        XCTAssertEqual(rig.links.attempts, 1)
    }

    // MARK: 署名（unlock）

    /// 署名を待つ間に裏へ回る・鍵を作り直すと、署名が成功しても失敗しても .invalidated。operate は1通も出ない
    func testSignatureInvalidatedByShutdownOrKeyChange() async throws {
        let cases: [(Result<Data, any Error>, Bool)] = [
            (.success(Data([1, 2])), false),
            (.failure(OperateSignError.cancelled), false),
            (.failure(OperateSignError.keyInvalidated), false),
            (.success(Data([1, 2])), true),
        ]
        for (result, reset) in cases {
            let rig = Rig()
            rig.cm.setForeground(true)
            rig.cm.setMachines([rig.mach("A")])
            let a = rig.links.made[0]
            try await handshake(rig, "A", a)
            let signer = FakeSigner()
            signer.setHold(true)
            let job = Task { await rig.cm.unlock(signer: signer, includeSuppressed: true) }
            try await rig.until { signer.messages.count == 1 }
            if reset { rig.cm.resetForKeyChange() } else { _ = rig.cm.beginShutdown() }
            signer.release(result)
            let r = await job.value
            XCTAssertEqual(r, .invalidated)
            XCTAssertFalse(a.calls.contains(where: { if case .send = $0 { return true }; return false }))
        }
    }

    /// 組み合わせの表「署名」のオ: 署名を待つ間に鍵がかかっても（接続は同じ世代のまま）、返った署名をその PC に1通送る
    func testSignatureHeldThroughLockIsStillSentToTheSameGeneration() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await handshake(rig, "A", a)
        let signer = FakeSigner()
        signer.setHold(true)
        let job = Task { await rig.cm.unlock(signer: signer, includeSuppressed: true) }
        try await rig.until { signer.messages.count == 1 }
        rig.cm.lock(source: "A", reason: .operateRequired)
        signer.release(.success(Data([1, 2])))
        let r = await job.value
        XCTAssertEqual(r, .sent(1))
        XCTAssertEqual(a.accepted.map { $0.string("type") }, ["operate"])
        XCTAssertEqual(rig.cm.sources["A"]?.auth, .awaitingOperateOK)
    }

    /// 前面にいない間に切れたら、読めていた本文も残さない（見出しだけにする）
    func testE19_lossWhileNotInForegroundKeepsNoBody() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        a.emit(.message(cmsg("snapshot", decisionsPayload(["d1"]))))
        try await rig.until { rig.store.items.count == 1 }
        rig.cm.setForeground(false)
        a.finish(LinkClose(kind: .other))
        try await rig.until { rig.events.contains(.transportLost(source: "A")) }
        XCTAssertFalse(rig.cm.canReadBody(source: "A"))
        XCTAssertEqual(rig.store.items.map(\.headingOnly), [true])
        XCTAssertEqual(rig.store.items.map(\.readOnly), [false])
    }

    /// 番号が進んでいないなら、署名の失敗は、その理由を返す（cancelled・keyInvalidated・ほかの例外は使えない）
    func testSignatureFailureReasonsWhenNumberUnchanged() async throws {
        struct PlainFailure: Error, Sendable {}
        let cases: [(Result<Data, any Error>, UnlockResult)] = [
            (.failure(OperateSignError.cancelled), .cancelled),
            (.failure(OperateSignError.keyInvalidated), .keyInvalidated),
            (.failure(OperateSignError.unavailable("x")), .unavailable("x")),
        ]
        for (result, expected) in cases {
            let rig = Rig()
            rig.cm.setForeground(true)
            rig.cm.setMachines([rig.mach("A")])
            let a = rig.links.made[0]
            try await handshake(rig, "A", a)
            let signer = FakeSigner()
            signer.setResult(result)
            let r = await rig.cm.unlock(signer: signer, includeSuppressed: true)
            XCTAssertEqual(r, expected)
            XCTAssertEqual(rig.cm.sources["A"]?.auth, .headingsOnly)
        }
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        try await handshake(rig, "A", rig.links.made[0])
        let signer = FakeSigner()
        signer.setResult(.failure(PlainFailure()))
        let r = await rig.cm.unlock(signer: signer, includeSuppressed: true)
        if case .unavailable = r {} else { XCTFail("一般の例外は使えないと同じ: \(r)") }
    }

    /// 署名の途中で A だけ切れてつなぎ直すと、返った署名は、同じ世代の B にだけ送られる
    func testSignatureAfterReconnectSendsOnlyToSameGeneration() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A"), rig.mach("B")])
        let a = rig.links.made[0], b = rig.links.made[1]
        try await handshake(rig, "A", a, byte: 1)
        try await handshake(rig, "B", b, byte: 2)
        let signer = FakeSigner()
        signer.setHold(true)
        let job = Task { await rig.cm.unlock(signer: signer, includeSuppressed: true) }
        try await rig.until { signer.messages.count == 1 }
        a.finish(LinkClose(kind: .timeout))
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .seconds(2))
        try await rig.until { rig.links.made.count == 3 }
        try await handshake(rig, "A", rig.links.made[2], byte: 3)
        signer.release(.success(Data([9])))
        let r = await job.value
        XCTAssertEqual(r, .sent(1))
        XCTAssertFalse(a.calls.contains(where: { if case .send = $0 { return true }; return false }))
        XCTAssertFalse(rig.links.made[2].calls.contains(where: { if case .send = $0 { return true }; return false }))
        XCTAssertEqual(b.accepted.first?.string("type"), "operate")
    }

    /// 相手は、署名を集めた時点の PC だけ。署名の途中に握手が終わった PC は、次の認証で入る
    func testSignatureCandidatesFixedAtStart() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A"), rig.mach("B")])
        let a = rig.links.made[0], b = rig.links.made[1]
        try await handshake(rig, "A", a, byte: 1)
        let signer = FakeSigner()
        signer.setHold(true)
        let job = Task { await rig.cm.unlock(signer: signer, includeSuppressed: true) }
        try await rig.until { signer.messages.count == 1 }
        try await handshake(rig, "B", b, byte: 2)
        signer.release(.success(Data([9])))
        let r = await job.value
        XCTAssertEqual(r, .sent(1))
        XCTAssertEqual(rig.cm.sources["B"]?.auth, .headingsOnly)
        XCTAssertTrue(b.accepted.isEmpty)
    }

    /// 相手が居なければ .nothingToUnlock。署名は呼ばない
    func testNothingToUnlockWithoutHandshake() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let signer = FakeSigner()
        let r = await rig.cm.unlock(signer: signer, includeSuppressed: true)
        XCTAssertEqual(r, .nothingToUnlock)
        XCTAssertTrue(signer.messages.isEmpty)
    }

    /// 握手の hash が 64 バイトでない PC は、署名に入れない（値を見て捨てる）
    func testUnlockRejectsHashOfWrongLength() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        a.emit(.ready(handshakeHash: Data(repeating: 1, count: 32)))
        try await rig.until { rig.cm.sources["A"]?.auth == .headingsOnly }
        let signer = FakeSigner()
        let r = await rig.cm.unlock(signer: signer, includeSuppressed: true)
        XCTAssertEqual(r, .nothingToUnlock)
        XCTAssertTrue(signer.messages.isEmpty)
    }

    /// 送る列に積めなかった PC は数えず、見出しだけのまま。1台も積めなければ .nothingToUnlock
    func testOperateRefusedIsNotCounted() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A"), rig.mach("B")])
        let a = rig.links.made[0], b = rig.links.made[1]
        try await handshake(rig, "A", a, byte: 1)
        try await handshake(rig, "B", b, byte: 2)
        a.setAccepts(false)
        let r = await rig.cm.unlock(signer: FakeSigner(), includeSuppressed: true)
        XCTAssertEqual(r, .sent(1))
        XCTAssertEqual(rig.cm.sources["A"]?.auth, .headingsOnly)
        XCTAssertEqual(rig.cm.sources["B"]?.auth, .awaitingOperateOK)
        b.setAccepts(false)
        let c = rig.links.made.count
        XCTAssertEqual(c, 2)
        let r2 = await rig.cm.unlock(signer: FakeSigner(), includeSuppressed: true)
        XCTAssertEqual(r2, .nothingToUnlock)
    }

    /// 一度に署名に入るのは、先頭の8台。9台目は次の認証で入る
    func testNineMachinesEightPerSignature() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        let ids = (0..<9).map { "P\($0)" }
        rig.cm.setMachines(ids.map(rig.mach))
        for (i, _) in ids.enumerated() {
            try await handshake(rig, ids[i], rig.links.made[i], byte: UInt8(i + 1))
        }
        let signer = FakeSigner()
        let r1 = await rig.cm.unlock(signer: signer, includeSuppressed: true); XCTAssertEqual(r1, .sent(8))
        XCTAssertTrue(rig.links.made[8].accepted.isEmpty)
        let r2 = await rig.cm.unlock(signer: signer, includeSuppressed: true); XCTAssertEqual(r2, .sent(1))
        XCTAssertEqual(rig.links.made[8].accepted.first?.string("type"), "operate")
    }

    /// 自動の認証では、止めている PC を外す。利用者が押したときは含める
    func testSuppressedSkippedUnlessIncluded() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A"), rig.mach("B")])
        let a = rig.links.made[0], b = rig.links.made[1]
        try await handshake(rig, "A", a, byte: 1)
        try await handshake(rig, "B", b, byte: 2)
        rig.cm.suppressAutoUnlock(source: "A")
        let r3 = await rig.cm.unlock(signer: FakeSigner(), includeSuppressed: false); XCTAssertEqual(r3, .sent(1))
        XCTAssertTrue(a.accepted.isEmpty)
        XCTAssertEqual(b.accepted.count, 1)
        let r4 = await rig.cm.unlock(signer: FakeSigner(), includeSuppressed: true); XCTAssertEqual(r4, .sent(1))
        XCTAssertEqual(a.accepted.count, 1)
    }

    /// 署名を送るのは、今の世代・握手済み・見出しだけの PC。二回目の署名は、送ったものを含めない
    func testUnlockSendsSameHashesToEachTarget() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A"), rig.mach("B")])
        try await handshake(rig, "A", rig.links.made[0], byte: 1)
        try await handshake(rig, "B", rig.links.made[1], byte: 2)
        let signer = FakeSigner()
        let r5 = await rig.cm.unlock(signer: signer, includeSuppressed: true); XCTAssertEqual(r5, .sent(2))
        XCTAssertEqual(signer.messages.count, 1)
        XCTAssertEqual(rig.links.made[0].accepted.first, rig.links.made[1].accepted.first)
    }

    // MARK: 送信の門

    /// 門: 握手だけなら小さい通は送れ、大きい通は断る。操作できてからは大きい通も送れる。古い世代・切れた後は断る
    func testSendRules() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        let big = cmsg("answer", ["data": .string(String(repeating: "a", count: 60_000))])
        let small = cmsg("later", ["id": .string("x")])
        XCTAssertFalse(rig.cm.send(small, to: "A", generation: rig.cm.sources["A"]?.generation ?? 0))   // 握手の前
        try await handshake(rig, "A", a)
        let gen = rig.cm.sources["A"]?.generation ?? -1
        XCTAssertTrue(rig.cm.send(small, to: "A", generation: gen))
        XCTAssertFalse(rig.cm.send(big, to: "A", generation: gen))
        XCTAssertFalse(rig.cm.send(small, to: "A", generation: gen + 99))
        XCTAssertEqual(a.accepted.count, 1)
        try await makeOperable(rig, "A", a)
        XCTAssertTrue(rig.cm.send(big, to: "A", generation: gen))
        a.finish(LinkClose(kind: .timeout))
        try await rig.until { rig.cm.sources["A"]?.auth == .disconnected }
        XCTAssertFalse(rig.cm.send(small, to: "A", generation: gen))
    }

    /// 送り先が断った通は、送らなかったものとして数え、calls には残る
    func testRefusedSendStaysInCallsOnly() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await handshake(rig, "A", a)
        a.setAccepts(false)
        let gen = rig.cm.sources["A"]?.generation ?? -1
        XCTAssertFalse(rig.cm.send(cmsg("later", ["id": .string("x")]), to: "A", generation: gen))
        XCTAssertTrue(a.accepted.isEmpty)
        XCTAssertEqual(a.calls.filter { if case .send = $0 { return true }; return false }.count, 1)
    }

    // MARK: beat・最後の値・見出しの印

    /// beat: 0 以上の整数だけを入れる。型違い・null・負・小数（整数でない）・大きすぎる値は、前の値のまま
    func testE25BeatValues() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await handshake(rig, "A", a)
        a.emit(.message(cmsg("beat", ["n": .int(5)])))
        try await rig.until { rig.cm.sources["A"]?.beat == 5 }
        let rejected: [JSONValue] = [.string("7"), .null, .int(-1), .double(1e30), .double(2.5), .bool(true), .array([])]
        for v in rejected {
            a.emit(.message(cmsg("beat", ["n": v])))
        }
        a.emit(.message(cmsg("beat")))
        await rig.clock.settle()
        XCTAssertEqual(rig.cm.sources["A"]?.beat, 5)
        a.emit(.message(cmsg("beat", ["n": .int(Int64.max)])))
        try await rig.until { rig.cm.sources["A"]?.beat == Int(Int64.max) }
        a.emit(.message(cmsg("beat", ["n": .double(3.0)])))
        try await rig.until { rig.cm.sources["A"]?.beat == 3 }
    }

    /// lastError は握手で消え、lastClose は、つながったら nil に戻る
    func testLastErrorAndLastCloseClearedByHandshake() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.links.failNext = .badURL
        rig.cm.setMachines([rig.mach("A")])
        try await rig.until { rig.events.contains(.locked(source: "A", reason: .prepareFailed)) }
        XCTAssertNotNil(rig.cm.sources["A"]?.lastError)
        rig.cm.connectDisconnected()
        try await handshake(rig, "A", rig.links.made[0])
        XCTAssertNil(rig.cm.sources["A"]?.lastError)
        XCTAssertNil(rig.cm.sources["A"]?.lastClose)
        rig.links.made[0].finish(LinkClose(kind: .timeout))
        try await rig.until { rig.cm.sources["A"]?.lastClose == .timeout }
        rig.cm.connectDisconnected()
        try await handshake(rig, "A", rig.links.made[1])
        XCTAssertNil(rig.cm.sources["A"]?.lastClose)
    }

    /// hasSnapshot: 今の世代で snapshot を受けた時だけ true。切れた・鍵がかかった・つなぎ直したら false
    func testHasSnapshotFollowsConnection() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        a.emit(.message(cmsg("snapshot", decisionsPayload(["d1"]))))
        try await rig.until { rig.cm.hasSnapshot(source: "A") }
        rig.cm.lock(source: "A", reason: .operateExpired)
        XCTAssertFalse(rig.cm.hasSnapshot(source: "A"))
    }

    /// canReadBody: 操作できた PC の本文は、切れても・つなぎ直して鍵がかかっても読める。②③と E27 で false
    func testCanReadBodyRules() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await handshake(rig, "A", a)
        XCTAssertFalse(rig.cm.canReadBody(source: "A"))
        a.finish(LinkClose(kind: .timeout))   // 見出しだけで切れた
        try await rig.until { rig.events.contains(.transportLost(source: "A")) }
        XCTAssertFalse(rig.cm.canReadBody(source: "A"))
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .seconds(2))
        try await rig.until { rig.links.made.count == 2 }
        try await makeOperable(rig, "A", rig.links.made[1])
        XCTAssertTrue(rig.cm.canReadBody(source: "A"))
        rig.links.made[1].finish(LinkClose(kind: .timeout))
        try await rig.until { rig.events.filter { $0 == .transportLost(source: "A") }.count == 2 }
        XCTAssertTrue(rig.cm.canReadBody(source: "A"))
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .seconds(2))
        try await rig.until { rig.links.made.count == 3 }
        try await handshake(rig, "A", rig.links.made[2])
        XCTAssertTrue(rig.cm.canReadBody(source: "A"))
        rig.cm.lockAllStores()
        XCTAssertFalse(rig.cm.canReadBody(source: "A"))
    }

    /// isLocked: 見出しだけの判断待ちは、いつも見出し。本文のあるものは、読めない時だけ見出し
    func testIsLockedDecision() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        let full = Decision(source: "A", raw: .object([:]), id: "A~d1", remoteId: "d1", headingOnly: false, readOnly: false)
        let heading = Decision(source: "A", raw: .object([:]), id: "A~d2", remoteId: "d2", headingOnly: true, readOnly: false)
        XCTAssertFalse(rig.cm.isLocked(full))
        XCTAssertTrue(rig.cm.isLocked(heading))
        rig.cm.lock(source: "A", reason: .operateExpired)
        XCTAssertTrue(rig.cm.isLocked(full))
    }

    /// ②は、その PC だけに効く。ほかの PC の状態と本文は変えない
    func testLockDoesNotTouchOtherPC() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A"), rig.mach("B")])
        let a = rig.links.made[0], b = rig.links.made[1]
        try await makeOperable(rig, "A", a, signer: FakeSigner())
        try await makeOperable(rig, "B", b, signer: FakeSigner())
        b.emit(.message(cmsg("snapshot", decisionsPayload(["d1"]))))
        try await rig.until { rig.store.items.count == 1 }
        rig.cm.lock(source: "A", reason: .operateExpired)
        XCTAssertEqual(rig.cm.sources["B"]?.auth, .operable)
        XCTAssertTrue(rig.cm.canReadBody(source: "B"))
        XCTAssertFalse(b.calls.contains(.setOperable(false)))
        XCTAssertFalse(rig.store.items.first?.headingOnly ?? true)
    }

    /// 握手の前の PC は、②で状態を変えない（つなぎ中のまま）
    func testLockWhileConnectingKeepsConnecting() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        rig.cm.lock(source: "A", reason: .operateRequired)
        XCTAssertEqual(rig.cm.sources["A"]?.auth, .connecting)
    }

    /// 鍵の作り直しを、E18 の古い接続で受けた operate_ok 以外に、結果だけで確かめる（上の E23 試験と同じ道）

    // MARK: 出来事の順

    /// 受信の順: operate_expired・operate rejected・answer_result を受けてすぐ終わると、メッセージが先に知らされる。
    /// operate_expired は、受け手が本文を閉じるので、閲覧のみで残らない
    func testReceiveOrderMessageBeforeTransportLost() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.autoLockOperateExpired = true
        rig.cm.setMachines([rig.mach("A"), rig.mach("B"), rig.mach("C")])
        let links = [rig.links.made[0], rig.links.made[1], rig.links.made[2]]
        let signer = FakeSigner()
        for (i, id) in ["A", "B", "C"].enumerated() { try await handshake(rig, id, links[i], byte: UInt8(i + 1)) }
        _ = await rig.cm.unlock(signer: signer, includeSuppressed: true)
        for (i, id) in ["A", "B", "C"].enumerated() {
            links[i].emit(.message(cmsg("operate_ok")))
            try await rig.until { rig.cm.sources[id]?.auth == .operable }
        }
        links[0].emit(.message(cmsg("snapshot", decisionsPayload(["d1"]))))
        try await rig.until { rig.store.items.count == 1 }
        links[0].emit(.message(cmsg("operate_expired")))
        links[0].finish(LinkClose(kind: .timeout))
        links[1].emit(.message(cmsg("error", ["message": .string("operate rejected")])))
        links[1].finish(LinkClose(kind: .closedByBridge))
        links[2].emit(.message(cmsg("answer_result")))
        links[2].finish(LinkClose(kind: .timeout))
        try await rig.until { rig.events.filter { if case .transportLost = $0 { return true }; return false }.count == 3 }
        for id in ["A", "B", "C"] {
            let m = rig.events.firstIndex(where: { if case .message(let s, _, _) = $0 { return s == id }; return false })
            let t = rig.events.firstIndex(of: .transportLost(source: id))
            XCTAssertNotNil(m); XCTAssertNotNil(t)
            if let m, let t { XCTAssertLessThan(m, t, id) }
        }
        XCTAssertTrue(rig.store.items.allSatisfy { !$0.readOnly })
    }

    /// 出来事の順: 鍵をかけた後で閉じる処理（close）・知らせの順を、呼ばれた順の記録で比べる
    func testRemovedMachineRecordsCloseOrder() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        rig.cm.setMachines([])
        let t = rig.traceSnapshot()
        let gate = t.lastIndex(of: "L0:setOperable(false)")
        let close = t.lastIndex(of: "L0:close")
        XCTAssertNotNil(gate)
        XCTAssertNotNil(close)
        if let g = gate, let c = close { XCTAssertLessThan(g, c) }
    }

    // MARK: 試験の土台に使う、知らせの型（Equatable の比べに使う）

    func testEventsAreEquatableForTests() {
        XCTAssertEqual(ConnectionEvent.transportLost(source: "A"), .transportLost(source: "A"))
        XCTAssertNotEqual(ConnectionEvent.transportLost(source: "A"), .transportLost(source: "B"))
    }

    /// つなぎ直しの待ちは、切れた時から数える（待ちの Task が走り出す前に時刻が進んでも、その分を足さない）
    func testRetryWaitCountsFromTheTimeItWasArmed() async throws {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        let cm = rig.cm, clock = rig.clock
        rig.cm.onEvent = { e in
            // 知らせの後、同じ同期の処理の中で待ちが張られる。その直後（Task が走り出す前）に時刻を進める
            if case .transportLost = e { Task { @MainActor in _ = cm; clock.advance(by: .seconds(2)) } }
        }
        rig.links.made[0].finish(LinkClose(kind: .timeout))
        try await rig.until { rig.links.attempts == 2 }
        XCTAssertEqual(rig.links.attempts, 2)
    }
}
