import Foundation
import os
import IkesuProtocol
import IkesuLink
/// 偽の接続。呼ばれた順を記録し、試験から ready・メッセージ・終わりを流せる
/// 門（setOperable）は、本物の RelayLink と同じく、大きな通（JSON の本体が 60,000 バイト以上）を門が閉じている間は断る
final class FakeLink: RelayLinking {
    enum Call: Equatable, Sendable { case start, send(JSONValue), setOperable(Bool), shutdown([JSONValue]), close }
    struct State: Sendable {
        var calls: [Call] = []; var accepts = true; var acceptsOnly: Int?; var accepted: [JSONValue] = []; var close: LinkClose?; var recorder: (@Sendable (Call) -> Void)?
        var gateOpen = false   // 門（大きな通を送ってよいか）
        var holdShutdown = false; var shutdownWaiters: [CheckedContinuation<Void, Never>] = []   // 試験が shutdown を止めて、戻すタイミングを決める
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let continuation: AsyncStream<LinkEvent>.Continuation
    private let closeStream: AsyncStream<LinkClose>
    private let closeContinuation: AsyncStream<LinkClose>.Continuation
    let events: AsyncStream<LinkEvent>
    init() {
        (events, continuation) = AsyncStream<LinkEvent>.makeStream()
        (closeStream, closeContinuation) = AsyncStream<LinkClose>.makeStream()
    }
    var calls: [Call] { state.withLock { $0.calls } }
    /// **次からの send の成否を変える**（false の間、send は記録だけして false を返す = 送る列に積めなかった）
    func setAccepts(_ on: Bool) { state.withLock { $0.accepts = on } }
    /// **次の n 通だけ受け付け、その後は false**（分けた通の途中から積めなくなる時。nil で元に戻す）
    func setAcceptsOnly(next n: Int?) { state.withLock { $0.acceptsOnly = n } }
    /// **send が true を返した通だけ**（calls は、断った通も記録する = 「送ろうとした通」。試験は、この2つを別々に数える）
    var accepted: [JSONValue] { state.withLock { $0.accepted } }
    /// **試験の側の共通の記録へ書く口**。入れると、start・send・setOperable・shutdown・close を、呼ばれた時にそのまま渡す（端末への onReset・onScreenBytes と同じ配列に並べて、順を比べるため）
    func setRecorder(_ r: (@Sendable (Call) -> Void)?) { state.withLock { $0.recorder = r } }
    /// shutdown を、試験が戻すまで止める（true の間に呼ばれた shutdown は、releaseShutdown() まで戻らない）
    func setShutdownHold(_ on: Bool) { state.withLock { $0.holdShutdown = on } }
    /// 止めている shutdown を全部戻す
    func releaseShutdown() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.holdShutdown = false
            let w = s.shutdownWaiters
            s.shutdownWaiters = []
            return w
        }
        waiters.forEach { $0.resume() }
    }
    private func note(_ c: Call) -> (@Sendable (Call) -> Void)? { state.withLock { $0.calls.append(c); return $0.recorder } }
    func emit(_ e: LinkEvent) { continuation.yield(e) }
    func finish(_ c: LinkClose) { state.withLock { $0.close = c }; continuation.finish(); closeContinuation.yield(c); closeContinuation.finish() }
    func closed() async -> LinkClose {
        if let c = state.withLock({ $0.close }) { return c }
        for await c in closeStream { return c }
        return state.withLock { $0.close } ?? LinkClose(kind: .other)
    }
    func start() { note(.start)?(.start) }
    func send(_ message: JSONValue) -> Bool {
        note(.send(message))?(.send(message))
        let big = message.serialized().count >= 60_000
        return state.withLock { s in
            var ok = s.accepts && (!big || s.gateOpen)
            if ok, let n = s.acceptsOnly { if n > 0 { s.acceptsOnly = n - 1 } else { ok = false } }
            if ok { s.accepted.append(message) }
            return ok
        }
    }
    func setOperable(_ on: Bool) {
        state.withLock { $0.gateOpen = on }
        note(.setOperable(on))?(.setOperable(on))
    }
    func shutdown(final: [JSONValue], deadline: Duration) async {
        note(.shutdown(final))?(.shutdown(final))
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let go = state.withLock { s -> Bool in
                if s.holdShutdown { s.shutdownWaiters.append(c); return false }
                return true
            }
            if go { c.resume() }
        }
    }
    func close() { note(.close)?(.close) }
}
/// 偽の接続を作る口。`failNext` に入れた LinkMakeError を、次の1回だけ投げる（投げた回も attempts に数える）
@MainActor final class FakeLinks: LinkMaking {
    var made: [FakeLink] = []
    var attempts = 0   // makeLink・makePairingLink が呼ばれた数（投げた回も数える）
    /// **次の1回だけ投げさせる**（投げたら nil に戻る）
    var failNext: LinkMakeError?
    /// 作った直後（start の前）に呼ぶ。試験が記録の口（setRecorder）を入れるのに使う
    var onMake: ((FakeLink) -> Void)?
    private func make() throws -> any RelayLinking {
        attempts += 1
        if let e = failNext { failNext = nil; throw e }
        let l = FakeLink()
        made.append(l)
        onMake?(l)
        return l
    }
    func makeLink(for machine: Machine) throws -> any RelayLinking { try make() }
    func makePairingLink(code: PairingCode, noisePrivateKey: Data) throws -> any RelayLinking { try make() }
}
/// 偽の署名（OperateSigning）。結果を試験から決め、止めた署名を試験から返せる。`messages` は、呼ばれた署名の元の文
final class FakeSigner: OperateSigning {
    struct State: Sendable {
        var result: Result<Data, any Error> = .success(Data([0x30, 0x02, 0x01, 0x01]))
        var hold = false
        var pending: CheckedContinuation<Data, any Error>?
        var messages: [Data] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var messages: [Data] { state.withLock { $0.messages } }
    /// 次からの署名の結果（止めていない時）
    func setResult(_ r: Result<Data, any Error>) { state.withLock { $0.result = r } }
    /// true の間の署名は、release(_:) まで返らない
    func setHold(_ on: Bool) { state.withLock { $0.hold = on } }
    /// 止めている署名を、この結果で返す（止めていなければ、次からの結果になる）
    func release(_ r: Result<Data, any Error>) {
        let p = state.withLock { s -> CheckedContinuation<Data, any Error>? in
            s.hold = false
            s.result = r
            let p = s.pending
            s.pending = nil
            return p
        }
        p?.resume(with: r)
    }
    func sign(_ message: Data, reason: String) async throws -> Data {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, any Error>) in
            let immediate: Result<Data, any Error>? = state.withLock { s in
                s.messages.append(message)
                if s.hold { s.pending = c; return nil }
                return s.result
            }
            if let r = immediate { c.resume(with: r) }
        }
    }
}
