import XCTest
import IkesuProtocol
import IkesuLink

/// ConnectionManager の条件を1つずつ外した時に落ちる試験（待ちの数・閉じる処理の終わり・門・遅れて届いた物）
@MainActor
final class ConnectionManagerEdgeTests: XCTestCase {
    private func rig(_ ids: String...) -> Rig {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines(ids.map { rig.mach($0) })
        return rig
    }

    // MARK: つなぎ直しの待ち

    /// 前面へ戻ると、つなぎ直しの回数が 0 に戻る（次の失敗の待ちは、また2秒から）
    func testForegroundReturnResetsTheAttemptCount() async throws {
        let rig = rig("A")
        for (i, seconds) in [2, 4, 8].enumerated() {
            rig.links.made[i].finish(LinkClose(kind: .timeout))
            try await rig.clock.untilWaiting(1)
            rig.clock.advance(by: .seconds(seconds))
            try await rig.until { rig.links.made.count == i + 2 }
        }
        rig.links.made[3].finish(LinkClose(kind: .timeout))   // 次の待ちは16秒
        try await rig.clock.untilWaiting(1)
        rig.cm.setForeground(false)
        rig.cm.setForeground(true)
        XCTAssertEqual(rig.links.made.count, 5)
        try await rig.clock.untilWaiting(0)
        rig.links.made[4].finish(LinkClose(kind: .timeout))
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .seconds(2))
        try await rig.until { rig.links.made.count == 6 }
    }

    /// 裏へ回る・鍵を変える、のどちらでも、つなぎ直しの待ちは全部の PC で止まる
    func testShutdownAndKeyChangeStopEveryWait() async throws {
        for keyChange in [false, true] {
            let rig = rig("A", "B")
            rig.links.made[0].finish(LinkClose(kind: .timeout))
            rig.links.made[1].finish(LinkClose(kind: .rateLimited))
            try await rig.clock.untilWaiting(2)
            if keyChange { rig.cm.resetForKeyChange() } else { _ = rig.cm.beginShutdown() }
            try await rig.clock.untilWaiting(0)
            rig.clock.advance(by: .seconds(120))
            await rig.clock.settle()
            XCTAssertEqual(rig.links.made.count, 2)   // どちらの PC も、つなぎ直していない
        }
    }

    /// 中継の回数の上限（1008 rate limit）で閉じられた後は、初回から60秒待つ
    func testRateLimitedWaitsSixtySecondsFromTheFirstTime() async throws {
        let rig = rig("A")
        rig.links.made[0].finish(LinkClose(kind: .rateLimited))
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .seconds(59))
        await rig.clock.settle()
        XCTAssertEqual(rig.links.made.count, 1)
        rig.clock.advance(by: .seconds(1))
        try await rig.until { rig.links.made.count == 2 }
    }

    /// 相手が居ない（2秒おき）の間は、つなぎ直しの回数を増やさない: その後のふつうの失敗の待ちは、2秒から始まる
    func testBridgeAwayDoesNotCountTowardTheOrdinaryBackoff() async throws {
        let rig = rig("A")
        for i in 0..<3 {
            rig.links.made[i].finish(LinkClose(kind: .bridgeAway))
            try await rig.clock.untilWaiting(1)
            rig.clock.advance(by: .seconds(2))
            try await rig.until { rig.links.made.count == i + 2 }
        }
        rig.links.made[3].finish(LinkClose(kind: .timeout))
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .milliseconds(1_999))
        await rig.clock.settle()
        XCTAssertEqual(rig.links.made.count, 4)
        rig.clock.advance(by: .milliseconds(1))
        try await rig.until { rig.links.made.count == 5 }
    }

    /// つないだ後に「準備できなかった」で終わった時も、接続を作れなかった時と同じ: 予約せず、前面へ戻った時に試す
    func testSetupFailedCloseIsNotRetriedUntilForegroundReturn() async throws {
        let rig = rig("A")
        rig.links.made[0].finish(LinkClose(kind: .setupFailed))
        try await rig.until { rig.events.contains(.locked(source: "A", reason: .prepareFailed)) }
        await rig.clock.settle()
        XCTAssertEqual(rig.clock.started, 0)
        XCTAssertEqual(rig.cm.sources["A"]?.lastClose, .setupFailed)
        XCTAssertFalse(rig.events.contains(.transportLost(source: "A")))
        rig.cm.setForeground(false)
        rig.cm.setForeground(true)
        XCTAssertEqual(rig.links.made.count, 2)
    }

    // MARK: 閉じる処理の終わり

    /// 取り消された PC と、接続を作れなかった PC を1台ずつ用意する（A = 取り消し、B = 作れない、C = つながっている）
    private func oneShotRig() async throws -> Rig {
        let rig = Rig()
        rig.cm.setForeground(true)
        rig.cm.setMachines([rig.mach("A")])
        rig.links.made[0].finish(LinkClose(kind: .revoked))
        try await rig.until { rig.cm.sources["A"]?.revoked == true }
        rig.links.failNext = .badURL
        rig.cm.setMachines([rig.mach("A"), rig.mach("B")])
        rig.cm.setMachines([rig.mach("A"), rig.mach("B"), rig.mach("C")])
        XCTAssertEqual(rig.cm.sources["B"]?.lastClose, .setupFailed)
        XCTAssertEqual(rig.cm.sources["C"]?.auth, .connecting)
        return rig
    }

    /// 閉じている途中に前面へ戻っていたら、閉じ終わった時の1回が「前面へ戻った」分になる（取り消し・作れなかった PC も試す）
    func testForegroundReturnDuringClosingTriesOneShotMachinesAtTheEnd() async throws {
        let rig = try await oneShotRig()
        rig.cm.setForeground(false)
        XCTAssertEqual(rig.cm.beginShutdown().map(\.source), ["C"])
        rig.cm.setForeground(true)
        XCTAssertEqual(rig.links.attempts, 3)
        await rig.cm.finishShutdown(finals: [:], deadline: .seconds(2))
        XCTAssertEqual(rig.links.attempts, 6)
        XCTAssertEqual(["A", "B", "C"].map { rig.cm.sources[$0]?.auth }, [.connecting, .connecting, .connecting])
        // 覚えた分は1回で使い切る: 次の閉じる処理の終わりでは、また作れなくなった PC を試さない
        rig.links.made.last?.finish(LinkClose(kind: .setupFailed))
        try await rig.until { rig.cm.sources["C"]?.lastClose == .setupFailed }
        _ = rig.cm.beginShutdown()
        await rig.cm.finishShutdown(finals: [:], deadline: .seconds(2))
        XCTAssertEqual(rig.cm.sources["C"]?.auth, .disconnected)
    }

    /// 前面へ戻った合図が無い閉じ終わり・鍵の変更の終わりでは、取り消し・作れなかった PC を試さない
    func testOneShotMachinesAreNotTriedWithoutForegroundReturn() async throws {
        let rig = try await oneShotRig()
        _ = rig.cm.beginShutdown()
        await rig.cm.finishShutdown(finals: [:], deadline: .seconds(2))
        XCTAssertEqual(rig.links.attempts, 4)   // C だけ
        rig.cm.resetForKeyChange()
        rig.cm.keyChangeFinished()
        XCTAssertEqual(rig.links.attempts, 5)   // C だけ
        XCTAssertEqual(rig.cm.sources["A"]?.auth, .disconnected)
        XCTAssertEqual(rig.cm.sources["B"]?.auth, .disconnected)
    }

    /// 閉じる処理が無い時の finishShutdown は、何もしない（つなぎ直しの待ちを飛ばして、つなぎ始めない）
    func testFinishShutdownWithNothingClosingDoesNotConnect() async throws {
        let rig = rig("A")
        rig.links.made[0].finish(LinkClose(kind: .timeout))
        try await rig.clock.untilWaiting(1)
        await rig.cm.finishShutdown(finals: [:], deadline: .seconds(2))
        XCTAssertEqual(rig.links.made.count, 1)
        XCTAssertEqual(rig.clock.waiting, 1)
    }

    /// 猶予の期限の知らせ: まだ閉じている途中の接続だけを、その場で閉じる
    func testExpireShutdownClosesOnlyTheUnfinished() async throws {
        let rig = rig("A", "B")
        let a = rig.links.made[0], b = rig.links.made[1]
        b.setShutdownHold(true)
        _ = rig.cm.beginShutdown()
        let job = Task { await rig.cm.finishShutdown(finals: [:], deadline: .seconds(2)) }
        try await rig.until { a.calls.contains(.shutdown([])) && b.calls.contains(.shutdown([])) }
        await rig.clock.settle()   // A の閉じる処理が終わったことが伝わるまで
        rig.cm.expireShutdown()
        XCTAssertFalse(a.calls.contains(.close))
        XCTAssertTrue(b.calls.contains(.close))
        b.releaseShutdown()
        await job.value
    }

    // MARK: 本文と門

    /// 裏へ回ると、入っている判断待ちの本文は全部見出しだけになる
    func testLockAllStoresTurnsBodiesIntoHeadings() async throws {
        let rig = rig("A")
        let a = rig.links.made[0]
        try await makeOperable(rig, "A", a)
        a.emit(.message(cmsg("snapshot", decisionsPayload(["d1", "d2"]))))
        try await rig.until { rig.store.items.count == 2 }
        XCTAssertEqual(rig.store.items.map(\.headingOnly), [false, false])
        rig.cm.lockAllStores()
        XCTAssertEqual(rig.store.items.map(\.headingOnly), [true, true])
        XCTAssertFalse(rig.cm.canReadBody(source: "A"))
    }

    /// 通信が切れた・鍵を変えた、のどちらでも、送信の門を閉じる（鍵の変更では、門 → close の順）
    func testGateIsClosedOnLossAndOnKeyChange() async throws {
        let lost = rig("A")
        try await makeOperable(lost, "A", lost.links.made[0])
        lost.links.made[0].finish(LinkClose(kind: .other))
        try await lost.until { lost.events.contains(.transportLost(source: "A")) }
        XCTAssertEqual(lost.links.made[0].calls.last, .setOperable(false))

        let changed = rig("A")
        try await makeOperable(changed, "A", changed.links.made[0])
        changed.cm.resetForKeyChange()
        XCTAssertEqual(Array(changed.links.made[0].calls.suffix(2)), [.setOperable(false), .close])
    }

    /// 署名を送って返事を待っている間の notice でも、見出しが入る
    func testNoticeWhileAwaitingOperateOKFillsHeadings() async throws {
        let rig = rig("A")
        let a = rig.links.made[0]
        try await handshake(rig, "A", a)
        _ = await rig.cm.unlock(signer: FakeSigner(), includeSuppressed: true)
        XCTAssertEqual(rig.cm.sources["A"]?.auth, .awaitingOperateOK)
        a.emit(.message(cmsg("notice", decisionsPayload(["d1"]))))
        try await rig.until { rig.store.items.count == 1 }
        XCTAssertEqual(rig.store.items.map(\.headingOnly), [true])
    }

    // MARK: 遅れて届いた物

    /// 世代を無効にした時に、まだ読まれずに残っていたメッセージも捨てる
    func testBufferedMessagesOfADroppedConnectionAreDiscarded() async throws {
        for keyChange in [false, true] {
            let rig = rig("A")
            let a = rig.links.made[0]
            try await makeOperable(rig, "A", a)
            a.emit(.message(cmsg("answer_result", ["sequence": .string("s1")])))   // 読まれる前に、すぐ捨てる
            if keyChange { rig.cm.resetForKeyChange() } else { _ = rig.cm.beginShutdown() }
            await rig.clock.settle()
            XCTAssertFalse(rig.hasEvent { if case .message = $0 { return true }; return false })
        }
    }

    /// 署名が2つ重なり、先に返った方で操作できるようになった PC には、後から返った署名を送らない
    func testLateSignatureIsNotSentToAnAlreadyOperableMachine() async throws {
        let rig = rig("A")
        let a = rig.links.made[0]
        try await handshake(rig, "A", a)
        let late = FakeSigner()
        late.setHold(true)
        let job = Task { await rig.cm.unlock(signer: late, includeSuppressed: true) }
        try await rig.until { late.messages.count == 1 }
        let first = await rig.cm.unlock(signer: FakeSigner(), includeSuppressed: true)
        XCTAssertEqual(first, .sent(1))
        a.emit(.message(cmsg("operate_ok")))
        try await rig.until { rig.cm.sources["A"]?.auth == .operable }
        late.release(.success(Data([1, 2])))
        let second = await job.value
        XCTAssertEqual(second, .nothingToUnlock)
        XCTAssertEqual(a.accepted.count, 1)
        XCTAssertEqual(rig.cm.sources["A"]?.auth, .operable)
    }
}
