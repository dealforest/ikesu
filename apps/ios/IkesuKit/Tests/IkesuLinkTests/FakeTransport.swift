import Foundation
import os
@testable import IkesuLink

/// 偽の WebSocket（IkesuLinkTests の試験用）。送った通を記録し、受ける通・閉じ方・止め方を試験から決める。
/// 閉じると、止めている送信・ping・受けを失敗として戻す（本物の転送と同じ）
final class FakeTransport: WebSocketTransport {
    /// 試験が決める、ふつうでない所の止め方（待ちの Task を残さないため、必ず閉じる）
    struct SentWaiter: Sendable { let count: Int; let done: CheckedContinuation<Void, Never> }

    private struct State: Sendable {
        var sent: [Data] = []
        var sentWaiters: [SentWaiter] = []
        var inbox: [Data] = []
        var receiveCount = 0
        var receiveWaiters: [SentWaiter] = []
        var terminal: (any Error & Sendable)?
        var receivers: [CheckedContinuation<Data, any Error>] = []
        var closed = false
        var closeCode: Int?
        var info = WebSocketCloseInfo()
        var holdSends = false
        var releasedCount = 0   // この番号までの送信は、もう止めない（releaseHeldSendsOnce が決める）
        var heldSends: [CheckedContinuation<Void, any Error>] = []
        var sendDelay: Duration?
        var connectStatus: Int?
        var connectHang = false
        var connectWaiters: [CheckedContinuation<Void, any Error>] = []
        var pingHang = false
        var sendFailure: (any Error & Sendable)?
        var pingFailure: (any Error & Sendable)?
        var pingWaiters: [CheckedContinuation<Void, any Error>] = []
    }
    /// 閉じた後に来る失敗（試験が閉じた = FakeTransportClosed）
    struct FakeTransportClosed: Error, Sendable, Equatable {}

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let clock: (any Clock<Duration>)?

    init(clock: (any Clock<Duration>)? = nil) { self.clock = clock }

    // MARK: 転送の口（RelayLink が呼ぶ）

    func connect() async throws {
        if let status = state.withLock({ $0.connectStatus }) { throw HTTPRejected(status: status) }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            let action: Int = state.withLock { s in   // 0 = 開いた, 1 = 閉じた, 2 = 止めて待つ
                if s.closed { return 1 }
                if s.connectHang { s.connectWaiters.append(c); return 2 }
                return 0
            }
            if action == 0 { c.resume() } else if action == 1 { c.resume(throwing: FakeTransportClosed()) }
        }
    }

    func send(_ data: Data) async throws {
        let (number, ready): (Int, [SentWaiter]) = state.withLock { s in
            s.sent.append(data)
            let hit = s.sentWaiters.filter { $0.count <= s.sent.count }
            s.sentWaiters.removeAll { $0.count <= s.sent.count }
            return (s.sent.count, hit)
        }
        for w in ready { w.done.resume() }
        if let delay = state.withLock({ $0.sendDelay }), let clock {
            try await clock.sleep(for: delay)
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            let action: Int = state.withLock { s in
                if s.closed { return 1 }
                if s.sendFailure != nil { return 3 }
                if s.holdSends, number > s.releasedCount { s.heldSends.append(c); return 2 }
                return 0
            }
            if action == 3 { c.resume(throwing: state.withLock { $0.sendFailure! }) ; return }
            if action == 0 { c.resume() } else if action == 1 { c.resume(throwing: FakeTransportClosed()) }
        }
    }

    func receive() async throws -> Data {
        let woken: [SentWaiter] = state.withLock { s in
            s.receiveCount += 1
            let hit = s.receiveWaiters.filter { $0.count <= s.receiveCount }
            s.receiveWaiters.removeAll { $0.count <= s.receiveCount }
            return hit
        }
        for w in woken { w.done.resume() }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, any Error>) in
            enum Step { case frame(Data), fail(any Error & Sendable), park }
            let step: Step = state.withLock { s in
                if !s.inbox.isEmpty { return .frame(s.inbox.removeFirst()) }
                if let t = s.terminal { return .fail(t) }
                if s.closed { return .fail(FakeTransportClosed()) }
                s.receivers.append(c)
                return .park
            }
            switch step {
            case .frame(let d): c.resume(returning: d)
            case .fail(let e): c.resume(throwing: e)
            case .park: break
            }
        }
    }

    func ping() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            let action: Int = state.withLock { s in
                if s.closed { return 1 }
                if s.pingFailure != nil { return 3 }
                if s.pingHang { s.pingWaiters.append(c); return 2 }
                return 0
            }
            if action == 3 { c.resume(throwing: state.withLock { $0.pingFailure! }); return }
            if action == 0 { c.resume() } else if action == 1 { c.resume(throwing: FakeTransportClosed()) }
        }
    }

    func close(code: Int) {
        let parked: (
            receivers: [CheckedContinuation<Data, any Error>],
            sends: [CheckedContinuation<Void, any Error>],
            pings: [CheckedContinuation<Void, any Error>],
            connects: [CheckedContinuation<Void, any Error>]
        ) = state.withLock { s in
            s.closed = true
            s.closeCode = code
            let r = (s.receivers, s.heldSends, s.pingWaiters, s.connectWaiters)
            s.receivers = []
            s.heldSends = []
            s.pingWaiters = []
            s.connectWaiters = []
            return r
        }
        for c in parked.receivers { c.resume(throwing: FakeTransportClosed()) }
        for c in parked.sends { c.resume(throwing: FakeTransportClosed()) }
        for c in parked.pings { c.resume(throwing: FakeTransportClosed()) }
        for c in parked.connects { c.resume(throwing: FakeTransportClosed()) }
        // 閉じた後は受けの呼び出しが増えないので、待ちの目印も起こす（閉じた先で待ち続けないため）
        let counted = state.withLock { s -> [SentWaiter] in
            let w = s.receiveWaiters
            s.receiveWaiters = []
            return w
        }
        for w in counted { w.done.resume() }
    }

    var closeInfo: WebSocketCloseInfo { state.withLock { $0.info } }

    // MARK: 試験の口

    /// 記録した送信（転送に渡された順）
    var sent: [Data] { state.withLock { $0.sent } }
    /// 閉じるときに渡された番号
    var closeCode: Int? { state.withLock { $0.closeCode } }
    var isClosed: Bool { state.withLock { $0.closed } }

    /// 転送に渡された通が n 通になるまで待つ（状態が変わった時に起こされる）
    func untilSent(_ n: Int) async throws {
        try await withDeadline { await self.untilSentUnbounded(n) }
    }

    private func untilSentUnbounded(_ n: Int) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let now: Bool = state.withLock { s in
                if s.sent.count >= n { return true }
                s.sentWaiters.append(SentWaiter(count: n, done: c))
                return false
            }
            if now { c.resume() }
        }
    }

    /// 受けの呼び出しが n 回になるまで待つ。受けの呼び出しは、前の通を処理し終えた後に入るので、
    /// 「n 回目の受け」に入ったことは、n - 1 通までを処理し終えたことの目印になる
    var receiveCount: Int { state.withLock { $0.receiveCount } }

    func untilReceiveCount(_ n: Int) async throws {
        try await withDeadline { await self.untilReceiveCountUnbounded(n) }
    }

    private func untilReceiveCountUnbounded(_ n: Int) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let now: Bool = state.withLock { s in
                if s.receiveCount >= n || s.closed { return true }   // 閉じた後は、受けの呼び出しが増えない
                s.receiveWaiters.append(SentWaiter(count: n, done: c))
                return false
            }
            if now { c.resume() }
        }
    }

    /// これからの送信を、解除されるまで止める（転送の中で止まる）
    func setHoldSends(_ on: Bool) { state.withLock { $0.holdSends = on } }

    /// 止めている送信を全部返す。以後の送信は止めない
    func releaseHeldSends() {
        let held: [CheckedContinuation<Void, any Error>] = state.withLock { s in
            s.holdSends = false
            let h = s.heldSends
            s.heldSends = []
            return h
        }
        for c in held { c.resume() }
    }

    /// 今までに渡された送信だけを返す（記録された後、まだ止まる所に着いていない物も通す）。次の送信は、また止める
    func releaseHeldSendsOnce() {
        let held: [CheckedContinuation<Void, any Error>] = state.withLock { s in
            s.releasedCount = s.sent.count
            let h = s.heldSends
            s.heldSends = []
            return h
        }
        for c in held { c.resume() }
    }

    /// 1通ごとに、この長さだけ clock で待ってから返す（試験の偽の時計で進める）
    func setSendDelay(_ d: Duration?) { state.withLock { $0.sendDelay = d } }

    /// 次の ping に返事をしない（閉じるまで止める）
    func setPingHang(_ on: Bool) { state.withLock { $0.pingHang = on } }

    /// 次の接続を止める（閉じるまで）
    func setConnectHang(_ on: Bool) { state.withLock { $0.connectHang = on } }

    /// 接続を HTTP の状態で断る（nil で断らない）
    func setConnectStatus(_ status: Int?) { state.withLock { $0.connectStatus = status } }

    /// 次の送信を、閉じ方（番号・理由）と一緒に失敗させる（転送の中の失敗と同じ。閉じた理由も、この info で読める）
    func failSends(_ error: any Error & Sendable, info: WebSocketCloseInfo) {
        state.withLock { s in
            s.sendFailure = error
            s.info = info
        }
    }

    /// 次の ping を、閉じ方と一緒に失敗させる
    func failPings(_ error: any Error & Sendable, info: WebSocketCloseInfo) {
        state.withLock { s in
            s.pingFailure = error
            s.info = info
        }
    }

    /// 相手から1通届く（受けの待ちがあれば、すぐ渡す）
    func deliver(_ data: Data) {
        let waiter: CheckedContinuation<Data, any Error>? = state.withLock { s in
            if !s.receivers.isEmpty { return s.receivers.removeFirst() }
            s.inbox.append(data)
            return nil
        }
        waiter?.resume(returning: data)
    }

    /// 相手が閉じた・受けの失敗（文字の1通など）。届いている通は先に渡す
    func failReceive(_ error: any Error & Sendable, info: WebSocketCloseInfo) {
        let waiters: [CheckedContinuation<Data, any Error>] = state.withLock { s in
            s.info = info
            s.terminal = error
            let w = s.receivers
            s.receivers = []
            return s.inbox.isEmpty ? w : []
        }
        for c in waiters { c.resume(throwing: error) }
    }
}
