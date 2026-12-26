import Foundation
import Observation
import IkesuProtocol
import IkesuCore
public enum AuthState: Equatable, Sendable { case disconnected, connecting, headingsOnly, awaitingOperateOK, operable }
public enum LockReason: Equatable, Sendable { case operateExpired, operateRequired, operateRejected, revoked, unknownPolicyClose, overflow, protocolViolation, machineRemoved, keyRegenerated, prepareFailed }   // E21 の3つ（理由不明の 1008 = unknownPolicyClose、受信のあふれ = overflow、復号の失敗・形の違う通 = protocolViolation）は、扱いは同じで、理由だけを区別する。prepareFailed = 接続を作れなかった（E27。**専用の道を作らず、② と同じ片付けを通す**。閉じる接続が無いだけ）
public enum ConnectionEvent: Equatable, Sendable {   // Coordinator（T19）へ知らせる出来事。1つずつ、起きた順に
    case handshakeDone(source: String)   // E1
    case becameOperable(source: String)   // E5 の (1)(2) が済んだ
    case message(source: String, generation: Int, JSONValue)   // このクラスが自分で扱わないメッセージ全部（今の世代のものだけ）
    case transportLost(source: String)   // E19 の (1)(2) が済んだ
    case locked(source: String, reason: LockReason)   // ②の手順の 1〜3 が済んだ
    case decisionsChanged(source: String)   // E2・E7 で DecisionStore に入れた後（notice・snapshot を受け入れたたび。無視した E3・E8 では出さない）
}
public enum UnlockResult: Equatable, Sendable {
    case sent(Int)               // operate を送れた PC の数（send が false を返した PC は数えず、headingsOnly のまま）
    case nothingToUnlock
    case cancelled               // 利用者が認証をやめた
    case invalidated             // 署名を待っている間に無効になった（裏へ回った・鍵を作り直した = 署名の番号が進んだ）。呼ぶ側は、印・鍵・状態に何もしない
    case keyInvalidated          // 鍵が無効と分かった（E23）
    case unavailable(String)
}
/// 1本の接続（作ってから閉じ終わるまで）。世代と握手の印を持つ。ConnectionManager の中だけで使う
@MainActor private final class LiveConnection {
    let source: String
    let generation: Int
    let link: any RelayLinking
    var task: Task<Void, Never>?
    var handshakeDone = false
    var handshakeHash = Data()
    var snapshotSeen = false
    init(source: String, generation: Int, link: any RelayLinking) {
        self.source = source
        self.generation = generation
        self.link = link
    }
}
/// 裏へ回ったときに固めた接続。閉じる処理（shutdown）は1回だけ始め、終わりを共有する
@MainActor private final class FrozenConnection {
    let source: String
    let link: any RelayLinking
    var closeTask: Task<Void, Never>?
    var finished = false
    init(source: String, link: any RelayLinking) {
        self.source = source
        self.link = link
    }
}
@MainActor @Observable public final class ConnectionManager {
    public struct Source: Equatable, Sendable {
        public let machine: Machine
        public var auth: AuthState
        public var generation: Int
        public var lastError: String?
        public var lastClose: LinkCloseKind?   // 最後に切れた理由。つながったら nil に戻す。設計 6.7 の文言の表が、「中継に入れなかった」（unauthorized）などの行を選ぶのに使う
        public var beat: Int
        public var revoked: Bool   // 取り消しの印。E20 で立ち、**握手が終わった時（E1）にだけ**下りる。**立っている間は、その後の接続が、どの理由で終わっても（lastClose が timeout・setupFailed などに変わっても）、Backoff のつなぎ直しを予約しない**。試すのは「接続を始める条件」のきっかけ（前面へ戻った・回線が戻った）だけ。表示も、この印が先（設計 6.7 の表の 3 の行）
        public var autoUnlockSuppressed: Bool
    }
    @ObservationIgnored private let links: any LinkMaking
    @ObservationIgnored private let store: DecisionStore
    @ObservationIgnored private let clock: any Clock<Duration>
    public init(links: any LinkMaking, store: DecisionStore, clock: any Clock<Duration> = ContinuousClock()) {
        self.links = links
        self.store = store
        self.clock = clock
    }
    public private(set) var sources: [String: Source] = [:]   // 鍵は Machine.id（登録の UUID）
    @ObservationIgnored private var machines: [Machine] = []   // 今の一覧（並びの順が署名の順）
    @ObservationIgnored private var live: [String: LiveConnection] = [:]   // 今の接続（PC ごとに1つ）
    @ObservationIgnored private var frozen: [FrozenConnection] = []   // 裏へ回る閉じる処理の対象（終わるまで残る）
    @ObservationIgnored private var retryTasks: [String: Task<Void, Never>] = [:]   // つなぎ直しの待ち（PC ごとに1つ）
    @ObservationIgnored private var attempts: [String: Int] = [:]   // つなぎ直しの回数（上限 6 で止める）
    @ObservationIgnored private var readable: Set<String> = []   // 本文を読めている PC（canReadBody）
    @ObservationIgnored private var nextGeneration = 0
    @ObservationIgnored private var signNumber = 0   // 署名の番号（裏へ回る・鍵を作り直すと進む）
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var closing = false   // 「閉じる処理がある」
    @ObservationIgnored private var keyChangeBlocked = false   // 「鍵の変更による禁止」
    @ObservationIgnored private var foregroundReturnedWhileClosing = false   // 閉じる処理の途中で前面へ戻った（閉じ終わった時の1回が、その分）
    @ObservationIgnored public var onEvent: ((ConnectionEvent) -> Void)?

    /// 一覧の入れ替え。消えた PC は、世代を無効 → 門を閉じる → close() → 実体を外す、の順で、同期に行う。
    /// ② の片付けは知らせない（消す側が、先に lock(source:reason: .machineRemoved) を1回呼ぶ。ここでも知らせると、片付けが2回届く）
    public func setMachines(_ newList: [Machine]) {
        let keep = Set(newList.map(\.id))
        for m in machines where !keep.contains(m.id) { dropMachine(m.id) }
        let known = Set(machines.map(\.id))
        machines = newList
        for m in newList where sources[m.id] == nil {
            sources[m.id] = Source(machine: m, auth: .disconnected, generation: 0, lastError: nil, lastClose: nil, beat: 0, revoked: false, autoUnlockSuppressed: false)
        }
        for m in newList where !known.contains(m.id) { tryConnect(m.id) }   // 新しい PC は、前面にいてつなげる時だけ
    }
    /// 前面にいるか。前の値が false で true に変わったときだけ、つなぎ直しの回数を 0 に戻し、つなぎ始める
    public func setForeground(_ on: Bool) {
        let was = foreground
        foreground = on
        guard on, !was else { return }
        for id in machines.map(\.id) { attempts[id] = 0 }
        if closing { foregroundReturnedWhileClosing = true; return }
        connectAll(includeOneShot: true)
    }
    /// 接続を始める条件（3つ）: 前面にいる && 閉じる処理が無い && 鍵の変更による禁止が無い。接続を作る所は、必ずこれを通る
    public var canConnect: Bool { foreground && !closing && !keyChangeBlocked }
    /// 回線が戻った・前面に戻った。つなぎ直しの回数を 0 に戻し、今つなぐ（canConnect でなければ何もしない）
    public func connectDisconnected() {
        guard canConnect else { return }
        for id in machines.map(\.id) { attempts[id] = 0 }
        connectAll(includeOneShot: true)
    }
    public struct ShutdownTarget: Equatable, Sendable { public let source: String; public let generation: Int; public let wasOperable: Bool }
    /// 裏へ回る（③の 2〜4）: 署名の番号を進め、つなぎ直しを止め、閉じる処理を立て、今の接続を固めて世代を無効にし、門を閉じる
    public func beginShutdown() -> [ShutdownTarget] {
        signNumber += 1
        for id in Array(retryTasks.keys) { cancelRetry(id) }
        closing = true
        var newly: [ShutdownTarget] = []
        for m in machines {
            guard let conn = live.removeValue(forKey: m.id) else { continue }
            conn.task?.cancel()
            conn.link.setOperable(false)
            let wasOperable = sources[m.id]?.auth == .operable
            sources[m.id]?.auth = .disconnected
            frozen.append(FrozenConnection(source: m.id, link: conn.link))
            newly.append(ShutdownTarget(source: m.id, generation: conn.generation, wasOperable: wasOperable))
        }
        return newly
    }
    /// 裏へ回った時の、判断待ちの見出しだけへの片付け（③の 5）
    public func lockAllStores() {
        for m in machines {
            readable.remove(m.id)
            store.lock(source: m.id)
        }
    }
    /// 閉じる処理（③の 7〜9）。固めた接続ごとに shutdown を1回だけ始め、全部閉じたら印を下ろし、印を下ろした回だけつなぐ
    public func finishShutdown(finals: [String: [JSONValue]], deadline: Duration) async {
        while true {
            for entry in frozen where entry.closeTask == nil {
                let final = finals[entry.source] ?? []
                let link = entry.link
                entry.closeTask = Task {
                    await link.shutdown(final: final, deadline: deadline)
                    entry.finished = true
                }
            }
            guard let pending = frozen.first(where: { !$0.finished }), let task = pending.closeTask else { break }
            await task.value
        }
        guard closing else { return }   // 別の回が印を下ろした
        closing = false
        frozen.removeAll()
        let includeOneShot = foregroundReturnedWhileClosing
        foregroundReturnedWhileClosing = false
        connectAll(includeOneShot: includeOneShot)
    }
    /// 猶予の期限の知らせ: 閉じ終わっていない接続を、その場で閉じる
    public func expireShutdown() {
        for entry in frozen where !entry.finished { entry.link.close() }
    }
    /// 鍵の作り直し（E23 の (1)〜(4)）: 署名の番号を進め、待ちを止め、禁止を立て、生きている接続を同期で閉じ、PC ごとに見出しだけにする
    public func resetForKeyChange() {
        signNumber += 1
        for id in Array(retryTasks.keys) { cancelRetry(id) }
        keyChangeBlocked = true
        for m in machines {
            guard let conn = live.removeValue(forKey: m.id) else { continue }
            conn.task?.cancel()
            conn.link.setOperable(false)
            conn.link.close()
        }
        for m in machines {
            sources[m.id]?.autoUnlockSuppressed = true
            lockSource(m.id, reason: .keyRegenerated)
        }
    }
    /// 鍵を変え終えた（E23 の (6)）。禁止を解き、取り消し・E27 の PC は試さずに、つなぐ
    public func keyChangeFinished() {
        keyChangeBlocked = false
        connectAll(includeOneShot: false)
    }
    /// ②の手順（1台の鍵）。見出しだけにし、知らせる。握手の前の接続は状態を変えない
    public func lock(source: String, reason: LockReason) { lockSource(source, reason: reason) }
    public func suppressAutoUnlock(source: String?) {
        for id in machines.map(\.id) where source == nil || source == id {
            sources[id]?.autoUnlockSuppressed = true
        }
    }
    /// その PC が、今の世代で snapshot を1回でも受け入れたか
    public func hasSnapshot(source: String) -> Bool { live[source]?.snapshotSeen ?? false }
    /// **その PC の本文が読めるか（この判定は、ここ1つ）**: 操作できた間は true（切れて残した本文も true）。②③・E27 で false
    public func canReadBody(source: String) -> Bool { readable.contains(source) }
    /// **その判断待ちを、見出しだけで出すか（この判定は、ここ1つ）**
    public func isLocked(_ decision: Decision) -> Bool { !canReadBody(source: decision.source) || decision.headingOnly }
    /// 署名（認証）。相手を集めるのは、最初の await より前に1回だけ。署名の番号が進んでいたら .invalidated で、何も変えない
    public func unlock(signer: any OperateSigning, includeSuppressed: Bool) async -> UnlockResult {
        var targets: [(id: String, generation: Int, hash: Data)] = []
        for m in machines {
            guard targets.count < 8, let conn = live[m.id], conn.handshakeDone, sources[m.id]?.auth == .headingsOnly else { continue }
            if !includeSuppressed, sources[m.id]?.autoUnlockSuppressed == true { continue }
            guard conn.handshakeHash.count == 64 else { continue }
            targets.append((m.id, conn.generation, conn.handshakeHash))
        }
        guard !targets.isEmpty else { return .nothingToUnlock }
        let hashes = targets.map(\.hash)
        let message: Data
        do { message = try RelayMath.operateMessage(hashes: hashes) } catch { return .unavailable(String(describing: error)) }
        let number = signNumber
        let result: Result<Data, any Error>
        do { result = .success(try await signer.sign(message, reason: "顔・指紋で、判断待ちの中身と操作を開きます")) } catch { result = .failure(error) }
        guard signNumber == number else { return .invalidated }
        switch result {
        case .failure(let error):
            if let e = error as? OperateSignError {
                switch e {
                case .cancelled: return .cancelled
                case .keyInvalidated: return .keyInvalidated
                case .unavailable(let text): return .unavailable(text)
                }
            }
            return .unavailable(String(describing: error))
        case .success(let signature):
            guard !signature.isEmpty else { return .unavailable("署名できませんでした") }
            var sent = 0
            for t in targets {
                guard let conn = live[t.id], conn.generation == t.generation, sources[t.id]?.auth == .headingsOnly else { continue }
                if conn.link.send(Outgoing.operate(hashes: hashes, signatureDER: signature)) {
                    sources[t.id]?.auth = .awaitingOperateOK
                    sent += 1
                }
            }
            return sent == 0 ? .nothingToUnlock : .sent(sent)
        }
    }
    /// 送信（同期）。今の世代で握手済みの接続だけ。大きな通の門と列の満杯は、RelayLinking.send が判断する
    public func send(_ message: JSONValue, to source: String, generation: Int) -> Bool {
        guard let conn = live[source], conn.generation == generation, conn.handshakeDone else { return false }
        return conn.link.send(message)
    }

    // MARK: 内部の処理（接続を作るのは、この中の1つの関数だけ）

    /// 接続を試す唯一の道。始めに、その PC の待ちを取り消し、canConnect・一覧・切れている、の3つを見る
    private func tryConnect(_ id: String) {
        cancelRetry(id)
        guard canConnect, let machine = machines.first(where: { $0.id == id }), sources[id]?.auth == .disconnected, live[id] == nil else { return }
        startConnection(machine)
    }
    private func connectAll(includeOneShot: Bool) {
        for id in machines.map(\.id) {
            if !includeOneShot, isOneShot(id) { continue }
            tryConnect(id)
        }
    }
    /// 前面へ戻った・回線が戻った・閉じ終わった時だけ試す PC（取り消しの印・E27）
    private func isOneShot(_ id: String) -> Bool {
        guard let s = sources[id] else { return false }
        return s.revoked || s.lastClose == .setupFailed
    }
    private func startConnection(_ machine: Machine) {
        let id = machine.id
        let link: any RelayLinking
        do {
            link = try links.makeLink(for: machine)
        } catch {
            // E27: 接続を作らず、切れている・準備できなかった、として ② の片付けを通す。つなぎ直しは予約しない
            sources[id]?.auth = .disconnected
            sources[id]?.lastClose = .setupFailed
            sources[id]?.lastError = String(describing: error)
            lockSource(id, reason: .prepareFailed)
            return
        }
        nextGeneration += 1
        let conn = LiveConnection(source: id, generation: nextGeneration, link: link)
        live[id] = conn
        sources[id]?.auth = .connecting
        sources[id]?.generation = conn.generation
        // 受信と終わりの順: 受信の流れを最後まで読んでから、終わりの値を適用する（2つの Task に分けない）
        conn.task = Task { [weak self] in
            for await event in link.events {
                guard let self else { return }
                self.handle(event, from: conn)
            }
            guard let self else { return }
            let close = await link.closed()
            self.handleClose(close, from: conn)
        }
        link.start()
    }
    /// 接続の出来事（今の世代のものだけ来る）
    private func handle(_ event: LinkEvent, from conn: LiveConnection) {
        guard live[conn.source] === conn else { return }   // E18
        switch event {
        case .ready(let hash):
            // E1: 握手が終わった
            guard sources[conn.source]?.auth == .connecting, !conn.handshakeDone else { return }
            conn.handshakeDone = true
            conn.handshakeHash = hash
            attempts[conn.source] = 0
            sources[conn.source]?.auth = .headingsOnly
            sources[conn.source]?.beat = 0
            sources[conn.source]?.lastError = nil
            sources[conn.source]?.lastClose = nil
            sources[conn.source]?.revoked = false
            emit(.handshakeDone(source: conn.source))
        case .message(let json):
            guard conn.handshakeDone, let source = sources[conn.source] else { return }
            let id = conn.source
            switch json.string("type") {
            case "notice":
                // E2・E3: 見出しだけ・operate_ok 待ちの時だけ入れる
                guard source.auth == .headingsOnly || source.auth == .awaitingOperateOK else { return }
                store.applyNotice(source: id, machineName: source.machine.name, message: json)
                emit(.decisionsChanged(source: id))
            case "snapshot":
                // E7・E8
                guard source.auth == .operable else { return }
                store.applySnapshot(source: id, machineName: source.machine.name, message: json)
                conn.snapshotSeen = true
                emit(.decisionsChanged(source: id))
            case "operate_ok":
                // E5・E6: 署名を送った後の operate_ok だけ。状態 → 門 → 知らせ の順
                guard source.auth == .awaitingOperateOK else { return }
                sources[id]?.auth = .operable
                sources[id]?.autoUnlockSuppressed = false
                readable.insert(id)
                conn.link.setOperable(true)
                emit(.becameOperable(source: id))
            case "beat":
                // E25: 0 以上の整数だけ。それ以外は前の値のまま
                if let n = json["n"]?.intValue, n >= 0 { sources[id]?.beat = Int(n) }
            default:
                emit(.message(source: id, generation: conn.generation, json))
            }
        }
    }
    /// 接続の終わり（今の世代のものだけ来る）。終わりの種類で E19・E20・E21・E27 を分ける
    private func handleClose(_ close: LinkClose, from conn: LiveConnection) {
        let id = conn.source
        guard live[id] === conn else { return }   // 先に捨てた接続（E18）
        live[id] = nil
        conn.link.setOperable(false)   // 門を閉じる
        guard sources[id] != nil else { return }
        sources[id]?.auth = .disconnected
        switch close.kind {
        case .local:
            return   // 自分で捨てた終わり: 何も知らせない
        case .revoked:
            // E20: 取り消し。見出しも捨てて、つなぎ直しは予約しない
            sources[id]?.lastClose = .revoked
            sources[id]?.revoked = true
            lockSource(id, reason: .revoked)
        case .unknownPolicy, .overflow, .protocolViolation:
            // E21: 本文を閉じて残さず、理由を区別して知らせ、待ちで試す
            sources[id]?.lastClose = close.kind
            let reason: LockReason = close.kind == .unknownPolicy ? .unknownPolicyClose : (close.kind == .overflow ? .overflow : .protocolViolation)
            lockSource(id, reason: reason)
            scheduleRetry(id, bridgeAway: false, slow: false)
        case .setupFailed:
            sources[id]?.lastClose = .setupFailed
            lockSource(id, reason: .prepareFailed)
        case .timeout, .other, .renewal, .unauthorized, .rateLimited, .closedByBridge, .bridgeAway:
            // E19（E26 を含む）: 閲覧のみで残すか見出しだけか、①の判定で決める。待ちで試す
            sources[id]?.lastClose = close.kind
            switch ReadRetentionPolicy.onTransportLost(inForeground: foreground, wasOperable: readable.contains(id)) {
            case .softRetain: store.markReadOnly(source: id)
            case .hardLock:
                readable.remove(id)
                store.lock(source: id)
            }
            emit(.transportLost(source: id))
            scheduleRetry(id, bridgeAway: close.kind == .bridgeAway, slow: close.kind == .unauthorized || close.kind == .rateLimited)
        }
    }
    /// ②の手順（1台の鍵）。門を閉じ、状態を決め、見出し・本文の印を直し、知らせる
    private func lockSource(_ id: String, reason: LockReason) {
        guard sources[id] != nil else { return }
        if let conn = live[id] {
            conn.link.setOperable(false)
            if conn.handshakeDone {
                sources[id]?.auth = .headingsOnly
                conn.snapshotSeen = false
            }
        } else {
            sources[id]?.auth = .disconnected
        }
        readable.remove(id)
        switch reason {
        case .revoked, .machineRemoved: store.remove(source: id)
        default: store.lock(source: id)
        }
        emit(.locked(source: id, reason: reason))
    }
    /// 登録を消す（同期）。世代を無効にしてから閉じ、状態を捨てる
    private func dropMachine(_ id: String) {
        cancelRetry(id)
        if let conn = live.removeValue(forKey: id) {
            conn.task?.cancel()
            conn.link.setOperable(false)
            conn.link.close()
        }
        sources[id] = nil
        readable.remove(id)
        attempts[id] = nil
    }
    /// つなぎ直しの待ち（PC ごとに1つ）。待ちから戻った時、取り消されていなければ試す
    private func scheduleRetry(_ id: String, bridgeAway: Bool, slow: Bool) {
        guard sources[id]?.revoked != true else { return }   // 取り消しの印が立っている間は予約しない
        cancelRetry(id)
        let n = attempts[id] ?? 0
        let delay = Backoff.delay(attempt: n, bridgeAway: bridgeAway, slow: slow)
        if !bridgeAway { attempts[id] = min(n, 5) + 1 }
        let wait = deadlineSleep(clock, after: delay)
        retryTasks[id] = Task { [weak self] in
            do { try await wait() } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.retryTasks[id] = nil
            self.tryConnect(id)
        }
    }
    private func cancelRetry(_ id: String) {
        retryTasks.removeValue(forKey: id)?.cancel()
    }
    private func emit(_ event: ConnectionEvent) {
        onEvent?(event)
    }
}
