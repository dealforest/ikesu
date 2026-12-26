import Foundation
import os
import IkesuProtocol
import IkesuCore

public enum LinkEvent: Sendable {
    case ready(handshakeHash: Data)
    case message(JSONValue)
}   // 終わりの知らせはここに流さない（RelayLinking.closed()）
public enum LinkCloseKind: Sendable, Equatable {   // 設計 7.6 の「切れた理由の見分け」の表
    case unauthorized, revoked, rateLimited, unknownPolicy, closedByBridge, bridgeAway   // 相手の応答から classify が決める ここから下は、自分で閉じたときに RelayLink が自分で決める（classify は返さない）。扱いは設計 7.6 の表の「こちらで閉じた」の行
    // ここから下は、自分で閉じたときに RelayLink が自分で決める（classify は返さない）。扱いは設計 7.6 の表の「こちらで閉じた」の行
    case timeout   // 応答の期限（つなぐ・握手・operate_ok・screen_opened・beat）→ E19
    case protocolViolation   // 復号の失敗・文字の1通・大きすぎる平文・分割の決まり違反・JSON でない → E21
    case overflow   // 受信の流れがあふれた → E21（閲覧のみで残さない）
    case renewal   // 上限に達して自分で閉じた（握手から renewLimit、送った通が sendLimit）→ **E19 と同じ**（ふつうに切れたときと同じ道。専用の手順は無い）
    case local   // shutdown・close()（呼ぶ側が先に世代を無効にしているので、E18 で捨てられる）
    case other   // 上のどれでもない → E19。**送信待ちの列があふれて自分で閉じたときも、これ**（設計 7.6「切れた理由の見分け」）
    case setupFailed           // 接続を作れなかった（LinkMaking が投げた。URL を作れない・Noise の鍵を読めない）。classify は返さない。ConnectionManager は、状態を「切れている」にした後で、**自分の lock(source:reason:)（理由は .prepareFailed） を通す**（② の手順。DecisionStore.lock と .locked の知らせ → Coordinator が下書き・送った時の中身・**確定した回答の送信待ち**・詳細・メディアを片付ける）。設計 7.6 E27
}
public struct LinkClose: Sendable, Equatable {
    public var kind: LinkCloseKind
    public var code: Int?   // WebSocket の閉じる番号
    public var httpStatus: Int?   // つなぐときの HTTP の状態（読めたとき）
    public var closeReason: String?   // 相手が付けた理由の文字（読めたとき）
    public var message: String   // 記録と帯のための短い文。unauthorized は「中継に入れませんでした」、revoked は「この端末は PC の登録から外されています。もう一度登録してください」、timeout は「PC の応答がありません（<待っていた種類>）」（K/RelayLink.kt:46-55）。ほかは空でよい（画面の文言は設計 6.7 の表から出す）
    public init(kind: LinkCloseKind, code: Int? = nil, httpStatus: Int? = nil, closeReason: String? = nil, message: String = "") {
        self.kind = kind
        self.code = code
        self.httpStatus = httpStatus
        self.closeReason = closeReason
        self.message = message
    }
    /// 相手の応答から決まった終わりに、文を付ける（internal）
    static func fromPeer(kind: LinkCloseKind, code: Int?, httpStatus: Int?, closeReason: String?) -> LinkClose {
        let message: String
        switch kind {
        case .unauthorized: message = "中継に入れませんでした"
        case .revoked: message = "この端末は PC の登録から外されています。もう一度登録してください"
        default: message = ""
        }
        return LinkClose(kind: kind, code: code, httpStatus: httpStatus, closeReason: closeReason, message: message)
    }
    /// 純粋な関数。設計 7.6「切れた理由の見分け」の表のうち、**相手の応答の行だけ**を決める（こちらで閉じた行・接続を作れなかった行は、起きた所が自分で種類を決める）
    public static func classify(code: Int?, httpStatus: Int?, closeReason: String?) -> LinkCloseKind {
        switch httpStatus {
        case 401?: return .unauthorized
        case 403?: return .revoked
        case 429?: return .other   // 中継の接続の枠が一杯。ふつうの切断と同じ種類
        default: break             // 断られていなければ（101 など）、番号で決める
        }
        switch code {
        case 1008?:
            switch closeReason {
            case "device revoked": return .revoked
            case "rate limit": return .rateLimited
            default: return .unknownPolicy
            }
        case 1000?:
            return closeReason == "closed by bridge" ? .closedByBridge : .other
        case 1001?, 1012?, 1013?:
            return .bridgeAway
        default:
            return .other   // いきなり切れた（番号なし）・どれでもない
        }
    }
}
public struct LinkTimeouts: Sendable {   // 既定: relay 30, reply 20（秒）、renewLimit 24時間、sendLimit 2^31 - 65,536。試験で小さくできる
    public var relay: Duration   // つなぎ始めてから WebSocket が開くまで（K/RelayLink.kt:74）
    public var reply: Duration   // 握手の返事・operate_ok・screen_opened・beat。**返事の期限は、その通の最初の片を task.send に渡す直前から数える**（列に積んだ時からではない。K/RelayLink.kt:143-147）。**error での消し方**: sequence のキーがある error（値が null を含む）は、どの期限も消さない。キーが無い error は、UnsequencedError.classify が laterNotFound・fileSaveFailed・staleBeat なら消さず、operateRequired・operateRejected・permissionDenied・other なら operate_ok・screen_opened の期限を消す。**ただし permissionDenied は、この接続で screen_opened が1回でも届いた後なら、どの期限も消さない**（前の画面への入力・ファイルへの返事で、開く要求への返事ではない）
    public var ping: Duration    // ping の間隔（45秒）。**次の ping の時点で、前の ping の返事が来ていなければ .timeout で閉じる**（K/RelayLink.kt:184）
    public var sendStall: Duration   // 1回の task.send がこれだけ返らなければ .timeout で閉じる（20秒。K/RelayLink.kt:135-140）。どちらも、閉じた後は E19 と同じ
    public var renewLimit: Duration   // 握手からこれだけたったら、自分で閉じる（kind は renewal）
    public var sendLimit: UInt64   // 送った通がこの数に達したら、自分で閉じる（kind は renewal。K/RelayCrypto.kt:95 の上限の手前）
    public init(relay: Duration, reply: Duration, renewLimit: Duration, sendLimit: UInt64, ping: Duration = .seconds(45), sendStall: Duration = .seconds(20)) {
        self.relay = relay
        self.reply = reply
        self.renewLimit = renewLimit
        self.sendLimit = sendLimit
        self.ping = ping
        self.sendStall = sendStall
    }
    public static let standard = LinkTimeouts(relay: .seconds(30), reply: .seconds(20), renewLimit: .seconds(24 * 3600), sendLimit: (1 << 31) - 65_536)
}
public protocol RelayLinking: AnyObject, Sendable {   // ConnectionManager・PairingFlow が使う形。試験では偽物に差し替える
    var events: AsyncStream<LinkEvent> { get }   // ready・message。256 件まで。接続が終わると、受信済みのものを出し終えてから閉じる
    func closed() async -> LinkClose   // 終わったら返る。必ず1回だけ決まり、何度呼んでも同じ値。使う側は、events を最後まで読んでからこれを待つ（設計 7.6「受信と終わりの順」）
    func start()
    func send(_ message: JSONValue) -> Bool   // 同期。列に積めたら true（届いた返事ではない）
    func setOperable(_ on: Bool)   // 同期。送信の門（設計 4.1）
    func shutdown(final: [JSONValue], deadline: Duration) async   // 設計 4.1「RelayLink を閉じる」
    func close()   // 同期。**送信待ちを全部捨てて、その場で閉じる**（終わりのメッセージは送らない）。**shutdown を使うのは、裏へ回る時の1つだけ**で、ほかの、こちらから閉じる所（PC を消した・鍵を作り直した、など）は、全部これ
}

/// Noise の状態を持つ actor。seal と open は、この中で1つずつ順に行う（番号の順を守る）
private actor NoiseWire {
    private var session: NoiseSession
    init(_ session: NoiseSession) { self.session = session }
    func first() throws -> Data { try session.first() }
    func finish(_ reply: Data) throws { try session.finish(reply) }
    func openValue(_ frame: Data) throws -> JSONValue? { try session.openValue(frame) }
    func seal(_ body: Data) throws -> [Data] { try session.seal(json: body) }
    func handshakeHash() -> Data { session.handshakeHash ?? Data() }
}

/// 送信待ちの1件。body は JSON の本体（seal が先頭を付ける）
private struct OutboxItem: Sendable {
    let body: Data
    let final: Bool
    let replyKey: String?   // operate なら operate_ok、screen_open なら screen_opened（その通の最初の片を渡す直前から数える）
}

/// 期限・ping の待ち1つ。token で、古い待ちの起こしを捨てる
private struct ArmedTimer: Sendable {
    let token: Int
    let task: Task<Void, Never>
}

/// 同期で読む状態（すべて1つの鍵で守る）
private struct LinkState: Sendable {
    var started = false
    var ready = false
    var operable = false
    var closed = false
    var shuttingDown = false
    var batchActive = false          // 分割の通を暗号にしてから、最後の片を送り終えるまで
    var result: LinkClose?
    var waiters: [CheckedContinuation<LinkClose, Never>] = []
    var pendingCount = 0             // 送信待ちの列の通数（送っている途中の1通は数えない）
    var pendingBytes = 0
    var sentFrames: UInt64 = 0       // 送った片の数（sendLimit の数え方）
    var screenOpenedSeen = false     // この接続で screen_opened が1回でも届いたか
    var pingOutstanding = false
    var nextToken = 0
    var timers: [String: ArmedTimer] = [:]
}

/// 1本の WebSocket（中継経由で bridge と Noise IK の接続）。`final class`。状態は `LinkState` の鍵の中、Noise は `NoiseWire` の actor の中
public final class RelayLink: RelayLinking {
    private let transport: any WebSocketTransport
    private let timeouts: LinkTimeouts
    private let clock: any Clock<Duration>
    private let preHandshaken: Bool
    let eventQueue: EventQueue   // internal（試験が、断った数を見る）。 受信待ち（件数 256・量 160,000,000 まで。events はこの列を取り出す）
    private let outbox: AsyncStream<OutboxItem>
    private let outboxContinuation: AsyncStream<OutboxItem>.Continuation
    private let state = OSAllocatedUnfairLock(initialState: LinkState())
    private let wire: NoiseWire?

    private init(transport: any WebSocketTransport, wire: NoiseWire?, preHandshaken: Bool, timeouts: LinkTimeouts, clock: any Clock<Duration>,
                 eventLimits: (count: Int, bytes: Int) = (EventQueue.defaultMaxCount, EventQueue.defaultMaxBytes)) {
        self.transport = transport
        self.wire = wire
        self.preHandshaken = preHandshaken
        self.timeouts = timeouts
        self.clock = clock
        self.eventQueue = EventQueue(maxCount: eventLimits.count, maxBytes: eventLimits.bytes)
        (outbox, outboxContinuation) = AsyncStream<OutboxItem>.makeStream()
    }

    public convenience init(url: URL, tag: String?, room: Data, bridgePublicKey: Data, staticPrivateKey: Data, timeouts: LinkTimeouts = .standard) {
        // 鍵が読めない時は、start() で setupFailed にする（init は投げない）
        let session = try? NoiseSession(room: room, bridgePublicKey: bridgePublicKey, staticPrivateKey: staticPrivateKey)
        self.init(transport: URLWebSocketTransport(url: url, tag: tag), wire: session.map { NoiseWire($0) }, preHandshaken: false, timeouts: timeouts, clock: ContinuousClock())
    }

    /// 試験用（internal）。握手の済んだ NoiseSession を受け、start() で握手を飛ばして ready を流す。受信待ちの上限も変えられる
    convenience init(transport: any WebSocketTransport, session: NoiseSession, timeouts: LinkTimeouts, clock: any Clock<Duration>,
                     eventLimits: (count: Int, bytes: Int) = (EventQueue.defaultMaxCount, EventQueue.defaultMaxBytes)) {
        self.init(transport: transport, wire: NoiseWire(session), preHandshaken: true, timeouts: timeouts, clock: clock, eventLimits: eventLimits)
    }

    /// 試験用（internal）。握手から試す（偽の転送で、握手の返事・期限・壊れた返事を確かめる）。鍵が読めなければ start() で setupFailed
    convenience init(transport: any WebSocketTransport, room: Data, bridgePublicKey: Data, staticPrivateKey: Data, timeouts: LinkTimeouts, clock: any Clock<Duration>) {
        let session = try? NoiseSession(room: room, bridgePublicKey: bridgePublicKey, staticPrivateKey: staticPrivateKey)
        self.init(transport: transport, wire: session.map { NoiseWire($0) }, preHandshaken: false, timeouts: timeouts, clock: clock)
    }

    /// 受けた通の流れ。積んである物は全部、順に取り出せる（終わった後は、残りを読んでから流れが終わる）。取り出す側が取り消したら、流れは終わる
    public var events: AsyncStream<LinkEvent> {
        let queue = eventQueue
        return AsyncStream(unfolding: { await queue.next() }, onCancel: { queue.cancel() })
    }

    public func closed() async -> LinkClose {
        await withCheckedContinuation { (c: CheckedContinuation<LinkClose, Never>) in
            let done: LinkClose? = state.withLock { s in
                if let r = s.result { return r }
                s.waiters.append(c)
                return nil
            }
            if let done { c.resume(returning: done) }
        }
    }

    public func start() {
        let action: (run: Bool, failed: Bool) = state.withLock { s in
            if s.started || s.closed { return (false, false) }
            s.started = true
            return (true, wire == nil && !preHandshaken)
        }
        if action.failed {
            finish(LinkClose(kind: .setupFailed), code: 1000)
            return
        }
        guard action.run, let wire else { return }
        Task { await self.run(wire) }
    }

    public func send(_ message: JSONValue) -> Bool {
        let body = message.serialized()
        let gated = body.count >= NoiseSession.maxPlain   // 60,000 バイト以上は分割が要るので、門が開いている時だけ
        let replyKey: String?
        switch message["type"]?.stringValue {
        case "operate": replyKey = "operate_ok"
        case "screen_open": replyKey = "screen_opened"
        default: replyKey = nil
        }
        enum Outcome { case queued, rejected, overflow }
        let outcome: Outcome = state.withLock { s in
            guard s.ready, !s.closed, !s.shuttingDown else { return .rejected }
            if body.count > NoiseSession.maxMessage { return .rejected }   // 1通の上限。列に積まず、接続は閉じない
            if gated && !s.operable { return .rejected }
            if s.pendingCount + 1 > 256 || s.pendingBytes + body.count > 160_000_000 { return .overflow }
            s.pendingCount += 1
            s.pendingBytes += body.count
            if case .enqueued = outboxContinuation.yield(OutboxItem(body: body, final: false, replyKey: replyKey)) { return .queued }
            s.pendingCount -= 1
            s.pendingBytes -= body.count
            return .rejected
        }
        switch outcome {
        case .queued: return true
        case .rejected: return false
        case .overflow:
            finish(LinkClose(kind: .other), code: 1000)   // 送信待ちがあふれた = ふつうの切断（E19）
            return false
        }
    }

    public func setOperable(_ on: Bool) {
        state.withLock { $0.operable = on }
    }

    public func shutdown(final: [JSONValue], deadline: Duration) async {
        enum Plan { case none, closeNow, flush }
        let plan: Plan = state.withLock { s in
            if s.closed { return .none }
            // 分割の途中（暗号にした片が残っている）・まだ握手が済んでいない時は、終わりのメッセージを送らずに閉じる
            if s.batchActive || !s.ready { return .closeNow }
            s.shuttingDown = true
            for json in final {
                let body = json.serialized()
                s.pendingCount += 1
                s.pendingBytes += body.count
                _ = outboxContinuation.yield(OutboxItem(body: body, final: true, replyKey: nil))
            }
            outboxContinuation.finish()   // 送り終えたら、送る Task が閉じる（finish(.local)）
            armTimer(&s, "shutdown", after: deadline)
            return .flush
        }
        switch plan {
        case .none: break
        case .closeNow: finish(LinkClose(kind: .local), code: 1000)
        case .flush: break
        }
        _ = await closed()
    }

    public func close() {
        finish(LinkClose(kind: .local), code: 1000)
    }

    // MARK: - 接続の流れ

    private func run(_ wire: NoiseWire) async {
        state.withLock { armTimer(&$0, "relay", after: timeouts.relay) }
        do {
            try await transport.connect()
        } catch {
            state.withLock { cancelTimer(&$0, "relay") }
            let info = transport.closeInfo
            let status = (error as? HTTPRejected)?.status ?? info.httpStatus
            let kind = LinkClose.classify(code: info.code, httpStatus: status, closeReason: info.reason)
            finish(LinkClose.fromPeer(kind: kind, code: info.code, httpStatus: status, closeReason: info.reason), code: 1000)
            return
        }
        state.withLock { cancelTimer(&$0, "relay") }

        if !preHandshaken {
            let first: Data
            do {
                first = try await wire.first()
            } catch {
                finish(LinkClose(kind: .protocolViolation, message: "通信を読めませんでした"), code: 1008)
                return
            }
            let reply: Data
            do {
                state.withLock { armTimer(&$0, "handshake", after: timeouts.reply) }
                try await transport.send(first)
                reply = try await transport.receive()
            } catch {
                // 握手の途中で切れた（1012 など）は、ふつうの切断として見分ける
                state.withLock { cancelTimer(&$0, "handshake") }
                if state.withLock({ $0.closed }) { return }
                handleReceiveFailure(error)
                return
            }
            state.withLock { cancelTimer(&$0, "handshake") }
            do {
                try await wire.finish(reply)
            } catch {
                finish(LinkClose(kind: .protocolViolation, message: "通信を読めませんでした"), code: 1008)   // 握手の返事を読めなかった
                return
            }
        }

        let hash = await wire.handshakeHash()
        let opened: Bool = state.withLock { s in
            if s.closed { return false }
            s.ready = true
            _ = eventQueue.push(.ready(handshakeHash: hash), weight: 0)
            armTimer(&s, "renewal", after: timeouts.renewLimit)
            armTimer(&s, "ping", after: timeouts.ping)
            return true
        }
        guard opened else { return }
        Task { await self.senderLoop(wire) }
        await receiveLoop(wire)
    }

    private func receiveLoop(_ wire: NoiseWire) async {
        while true {
            let frame: Data
            do {
                frame = try await transport.receive()
            } catch {
                handleReceiveFailure(error)
                return
            }
            let json: JSONValue
            do {
                guard let value = try await wire.openValue(frame) else { continue }   // 分割の途中。値は JSON のオブジェクト（openValue が確かめる）
                json = value
            } catch {
                finish(LinkClose(kind: .protocolViolation, message: "通信を読めませんでした"), code: 1008)
                return
            }
            guard case .object(let object) = json else {   // openValue が必ずオブジェクトを返すので、ここは通常は通らない（黙って捨てず、閉じる）
                finish(LinkClose(kind: .protocolViolation, message: "通信を読めませんでした"), code: 1008)
                return
            }
            guard let type = object["type"]?.stringValue, !type.isEmpty else { continue }   // type の無い通は捨てる
            enum Delivery { case delivered, closed, overflow(LinkClose, [CheckedContinuation<LinkClose, Never>]) }
            let weight = json.estimatedMemory   // 積む量（ロックの外で数える）
            let delivery: Delivery = state.withLock { s in
                if s.closed { return .closed }
                applyDeadlines(&s, type: type, object: object)
                switch eventQueue.push(.message(json), weight: weight) {
                case .enqueued: return .delivered
                case .overflow:   // 落とした時点で、終わりの理由も決める（ロックを離してから決めると、その間に期限などが「ふつうの切断」で終わらせ、落とした operate_expired に気づかず本文が残る）
                    let close = LinkClose(kind: .overflow)
                    return .overflow(close, settle(&s, close))
                case .closed: return .closed
                }
            }
            switch delivery {
            case .delivered: continue
            case .closed: return
            case .overflow(let close, let waiters):
                closeTransport(close, waiters, code: 1000)
                return
            }
        }
    }

    private func handleReceiveFailure(_ error: any Error) {
        if error is TextFrameReceived {
            finish(LinkClose(kind: .protocolViolation, message: "中継から文字の1通が届きました"), code: 1008)
            return
        }
        handleTransportFailure()
    }

    /// 転送が失敗した（受け・送り・ping のどれでも同じ）。閉じた理由は転送が読んだ番号と理由で決める
    /// （番号が読めなければ、分類は other になる。送信の失敗でも、中継の「登録から外された」を見分けるため）
    private func handleTransportFailure() {
        let info = transport.closeInfo
        let kind = LinkClose.classify(code: info.code, httpStatus: info.httpStatus, closeReason: info.reason)
        finish(LinkClose.fromPeer(kind: kind, code: info.code, httpStatus: info.httpStatus, closeReason: info.reason), code: 1000)
    }

    /// 受けた通で、期限を消す・張る（Kotlin の received と同じ。error の消し方だけ設計 4.1 の決まり）
    private func applyDeadlines(_ s: inout LinkState, type: String, object: [String: JSONValue]) {
        switch type {
        case "error":
            if object.keys.contains("sequence") { return }   // sequence のキーがあれば、どの期限も消さない（値が null でも）
            let text = object["message"]?.stringValue ?? ""
            switch UnsequencedError.classify(message: text) {
            case .laterNotFound, .fileSaveFailed, .staleBeat:
                return
            case .permissionDenied:
                if s.screenOpenedSeen { return }
                cancelTimer(&s, "operate_ok")
                cancelTimer(&s, "screen_opened")
            case .operateRequired, .operateRejected, .other:
                cancelTimer(&s, "operate_ok")
                cancelTimer(&s, "screen_opened")
            }
        case "operate_ok":
            cancelTimer(&s, "operate_ok")
            cancelTimer(&s, "beat")
            armTimer(&s, "beat", after: timeouts.reply)
        case "beat":
            cancelTimer(&s, "beat")
            armTimer(&s, "beat", after: timeouts.reply)
        case "operate_expired":
            cancelTimer(&s, "beat")
            cancelTimer(&s, "screen_opened")
        case "screen_opened":
            // 画面の番号が読める時だけ、開く応答として受ける（ScreenSession.handle と同じ読み方）。読めなければ期限は残し、つなぎ直す
            guard ScreenRouting.screenNumber(.object(object)) != nil else { return }
            cancelTimer(&s, "screen_opened")
            s.screenOpenedSeen = true
        default:
            break
        }
    }

    /// 送る Task。1つずつ順に seal して送る（番号の順と送る順を同じにする）
    private func senderLoop(_ wire: NoiseWire) async {
        for await item in outbox {
            enum Step { case stop, drop, send }
            let step: Step = state.withLock { s in
                if s.closed { return .stop }
                s.pendingCount -= 1
                s.pendingBytes -= item.body.count
                if !item.final && s.shuttingDown { return .drop }
                s.batchActive = item.body.count > NoiseSession.maxPlain - 1
                return .send
            }
            switch step {
            case .stop: return
            case .drop: continue
            case .send: break
            }
            do {
                let parts = try await wire.seal(item.body)
                for (index, part) in parts.enumerated() {
                    if index == 0, let key = item.replyKey {
                        state.withLock { armTimer(&$0, key, after: timeouts.reply) }
                    }
                    if state.withLock({ $0.closed }) { return }
                    state.withLock { armTimer(&$0, "stall", after: timeouts.sendStall) }
                    try await transport.send(part)
                    let reachedLimit: Bool = state.withLock { s in   // 送り終えた印は、1つの区切りで全部変える（間に shutdown が入らない）
                        cancelTimer(&s, "stall")
                        if index == parts.count - 1 { s.batchActive = false }
                        s.sentFrames += 1
                        return s.sentFrames >= timeouts.sendLimit
                    }
                    if reachedLimit {
                        finish(LinkClose(kind: .renewal), code: 1000)
                        return
                    }
                    if parts.count > 1 {
                        try? await Task.sleep(for: .seconds(Double(part.count) / 3_000_000))   // 大きな通は 3 MB/秒まで（実時間）
                    }
                }
            } catch {
                if state.withLock({ $0.closed }) { return }
                handleTransportFailure()   // 送信できなかった。閉じた理由が読めれば、それで決める
                return
            }
        }
        // 送信待ちを送り切って流れが終わった（shutdown の終わりのメッセージ）
        finish(LinkClose(kind: .local), code: 1000)
    }

    // MARK: - 期限・ping・終わり

    /// 待ちを張る（同じ鍵の古い待ちは取り消す）。鍵の中で呼ぶ
    private func armTimer(_ s: inout LinkState, _ key: String, after duration: Duration) {
        s.nextToken += 1
        let token = s.nextToken
        // 期限の時刻は、ここ（呼んだ時）で決める。Task が走り出すのを待ってから数えない
        let wait = deadlineSleep(clock, after: duration)
        let task = Task { [weak self] in
            do { try await wait() } catch { return }
            self?.fire(key, token)
        }
        if let old = s.timers.updateValue(ArmedTimer(token: token, task: task), forKey: key) {
            old.task.cancel()
        }
    }

    private func cancelTimer(_ s: inout LinkState, _ key: String) {
        if let old = s.timers.removeValue(forKey: key) { old.task.cancel() }
    }

    private func fire(_ key: String, _ token: Int) {
        let current: Bool = state.withLock { s in
            guard let t = s.timers[key], t.token == token else { return false }
            s.timers[key] = nil
            return true
        }
        guard current else { return }
        switch key {
        case "renewal": finish(LinkClose(kind: .renewal), code: 1000)
        case "shutdown": finish(LinkClose(kind: .local), code: 1000)
        case "stall": finish(LinkClose(kind: .timeout, message: "送信が進みません"), code: 1000)
        case "ping": pingTick()
        default: finish(LinkClose(kind: .timeout, message: "PC の応答がありません（\(key)）"), code: 1000)
        }
    }

    /// ping の間隔ごと。前の ping の返事が来ていなければ閉じる（K/RelayLink.kt:184 の代わり）
    private func pingTick() {
        let outstanding: Bool = state.withLock { s in
            if s.closed { return true }
            if s.pingOutstanding { return true }
            s.pingOutstanding = true
            armTimer(&s, "ping", after: timeouts.ping)
            return false
        }
        if state.withLock({ $0.closed }) { return }
        if outstanding {
            finish(LinkClose(kind: .timeout, message: "PC の応答がありません（ping）"), code: 1000)
            return
        }
        Task {
            do {
                try await self.transport.ping()
                self.state.withLock { $0.pingOutstanding = false }
            } catch {
                if self.state.withLock({ $0.closed }) { return }
                self.handleTransportFailure()
            }
        }
    }

    /// 終わりを1回だけ決める。決まった時に待ちを全部起こし、流れを閉じ、転送を閉じる
    @discardableResult
    private func finish(_ close: LinkClose, code: Int) -> Bool {
        let waiters: [CheckedContinuation<LinkClose, Never>]? = state.withLock { s in
            s.closed ? nil : settle(&s, close)
        }
        guard let waiters else { return false }
        closeTransport(close, waiters, code: code)
        return true
    }

    /// 終わりを決める（ロックの中で、まだ終わっていない時だけ呼ぶ）。起こす相手を返す
    private func settle(_ s: inout LinkState, _ close: LinkClose) -> [CheckedContinuation<LinkClose, Never>] {
        s.closed = true
        s.result = close
        let waiters = s.waiters
        s.waiters = []
        for t in s.timers.values { t.task.cancel() }
        s.timers = [:]
        eventQueue.finish()
        outboxContinuation.finish()
        return waiters
    }

    /// 決まった後の、ロックの外の仕事: 転送を閉じて、待ちを起こす
    private func closeTransport(_ close: LinkClose, _ waiters: [CheckedContinuation<LinkClose, Never>], code: Int) {
        transport.close(code: code)
        for w in waiters { w.resume(returning: close) }
    }
}
