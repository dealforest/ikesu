import XCTest
@testable import IkesuLink
import IkesuProtocol

// 受信待ちの列（EventQueue）の試験。件数と量の上限（ちょうど・1超え・空の時の大きな1件）、取り出し、終わり、取り消し。
// 待つ所は withDeadline で上限をつける（壊れた実装で、試験が永久に止まらないように）。
final class EventQueueTests: XCTestCase {
    private let ev = LinkEvent.message(.object(["type": .string("beat")]))

    private func pushOK(_ q: EventQueue, weight: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(q.push(ev, weight: weight), .enqueued, "weight \(weight)", file: file, line: line)
    }

    func testCountLimitAcceptsExactlyTheLimitAndRejectsOneMore() {
        let q = EventQueue(maxCount: 3, maxBytes: 1_000_000)
        pushOK(q, weight: 1); pushOK(q, weight: 1); pushOK(q, weight: 1)
        XCTAssertEqual(q.push(ev, weight: 1), .overflow, "4件目は件数の上限を1超える")
        XCTAssertEqual(q.snapshotForTest.count, 3, "溢れた物は積まれない")
    }

    func testByteLimitAcceptsExactlyTheLimitAndRejectsOneMore() {
        let q = EventQueue(maxCount: 100, maxBytes: 10)
        pushOK(q, weight: 4); pushOK(q, weight: 6)           // ちょうど 10
        XCTAssertEqual(q.snapshotForTest.bytes, 10)
        XCTAssertEqual(q.push(ev, weight: 1), .overflow, "量が上限を1超える")
        XCTAssertEqual(q.snapshotForTest.bytes, 10, "溢れた物の分は足さない")
    }

    func testOneBigItemIsAcceptedWhenTheQueueIsEmpty() {
        let q = EventQueue(maxCount: 100, maxBytes: 10)
        XCTAssertEqual(q.push(ev, weight: 500), .enqueued, "待ちが空なら、量に関係なく1件は積む")
        XCTAssertEqual(q.push(ev, weight: 1), .overflow, "空でなくなったら、量の上限が効く")
    }

    func testTakingItemsReturnsTheirBytesAndAllowsPushingAgain() async throws {
        let q = EventQueue(maxCount: 2, maxBytes: 10)
        pushOK(q, weight: 6); pushOK(q, weight: 4)
        XCTAssertEqual(q.push(ev, weight: 1), .overflow)
        let first = try await withDeadline { await q.next() }
        XCTAssertNotNil(first)
        XCTAssertEqual(q.snapshotForTest.bytes, 4, "取り出した分は引く")
        pushOK(q, weight: 6)                                    // 取り出した後にまた積める（件数 2・量 10 の中）
        XCTAssertEqual(q.snapshotForTest.count, 2)
    }

    func testFinishKeepsStoredItemsThenEnds() async throws {
        let q = EventQueue(maxCount: 10, maxBytes: 1000)
        pushOK(q, weight: 1); pushOK(q, weight: 1); pushOK(q, weight: 1)
        q.finish()
        XCTAssertEqual(q.push(ev, weight: 1), .closed, "終わった後は積まない")
        var got = 0
        while true {   // 上限つき（取れない時は投げる）
            let e = try await withDeadline { await q.next() }
            if e == nil { break }
            got += 1
        }
        XCTAssertEqual(got, 3, "積んである物は全部受け取れて、その後で流れが終わる")
        let again = try await withDeadline { await q.next() }
        XCTAssertNil(again, "終わった後も nil のまま")
    }

    func testFinishWhileWaitingEndsTheWait() async throws {
        let q = EventQueue()
        let waiting = Task { await q.next() }
        q.finish()
        let value = try await withDeadline { await waiting.value }
        XCTAssertNil(value, "待っている間に終わったら、nil で終わる（永久に待たない）")
    }

    func testPushReachesTheWaiterWhetherItStartedBeforeOrAfterThePush() async throws {
        // 取り出しが先に始まっていても、後に始まっていても、積んだ1件は必ず届く（順番は問わない）
        let q = EventQueue(maxCount: 1, maxBytes: 1)
        let waiting = Task { await q.next() }
        XCTAssertEqual(q.push(ev, weight: 1), .enqueued)
        let got = try await withDeadline { await waiting.value }
        XCTAssertNotNil(got, "積んだ1件は取り出せる")
        XCTAssertEqual(q.snapshotForTest.bytes, 0, "取り出した分は引く")
        XCTAssertEqual(q.snapshotForTest.count, 0)
    }

    func testCancelledWaiterGetsNilAndLaterPushesAreClosed() async throws {
        let q = EventQueue()
        let waiting = Task { await q.next() }
        waiting.cancel()
        let value = try await withDeadline { await waiting.value }
        XCTAssertNil(value, "待っている Task が取り消されたら、流れは終わる")
        XCTAssertEqual(q.push(ev, weight: 1), .closed, "取り消した後の積みは closed（受け手がいない）")
    }

    func testCancelDropsTheRemainingItems() async throws {
        let q = EventQueue(maxCount: 10, maxBytes: 100)
        pushOK(q, weight: 30); pushOK(q, weight: 30)
        q.cancel()
        XCTAssertEqual(q.snapshotForTest.count, 0)
        XCTAssertEqual(q.snapshotForTest.bytes, 0)
        let value = try await withDeadline { await q.next() }
        XCTAssertNil(value)
    }

    func testTwoConcurrentWaitersDoNotHangOrCrash() async throws {
        // 2つの Task が同時に取り出すことは無いが、起きても、落ちず・固まらず、どちらも終わる
        let q = EventQueue()
        let a = Task { await q.next() }
        let b = Task { await q.next() }
        XCTAssertEqual(q.push(ev, weight: 1), .enqueued)
        q.finish()
        let (x, y) = try await withDeadline { () -> (LinkEvent?, LinkEvent?) in (await a.value, await b.value) }
        let got = [x, y].compactMap { $0 }
        XCTAssertLessThanOrEqual(got.count, 1, "積んだ1件を、2つが同時に取ることはない")
    }
}
