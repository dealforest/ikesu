import Foundation
import os
import IkesuProtocol
import IkesuCore
import IkesuLink
import IkesuFeatures

/// 偽物が呼ばれた順を、1つの配列に書く。どの偽物（MainActor でも、ほかの Task からでも）からも書けるように、ロックの中で書く
final class Recorder: Sendable {
    private let entries = OSAllocatedUnfairLock(initialState: [String]())
    var log: [String] { entries.withLock { $0 } }
    func add(_ s: String) { entries.withLock { $0.append(s) } }
}

/// 偽物に、試験が投げさせる失敗。中身は持たない（記録にも、帯にも、この値の文は入らない）
struct FakeFailure: Error, Equatable {}

/// 偽の接続。events・closed()・shutdown・send の成否を、試験から選べる。呼ばれた順は、持っている Recorder（attach）へも書く
final class FakeLink: RelayLinking {
    struct State: Sendable {
        var sent: [JSONValue] = []; var log: [String] = []; var close: LinkClose?; var accepts = true
        var rec: Recorder?
        var holdShutdown = false; var shutdownWaiters: [CheckedContinuation<Void, Never>] = []
        var closeWaiters: [CheckedContinuation<LinkClose, Never>] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let continuation: AsyncStream<LinkEvent>.Continuation
    let events: AsyncStream<LinkEvent>
    init() { (events, continuation) = AsyncStream<LinkEvent>.makeStream(bufferingPolicy: .bufferingOldest(256)) }   // 256 件まで（RelayLinking のコメント）
    var sent: [JSONValue] { state.withLock { $0.sent } }
    /// 偽の接続が呼ばれた順（start・send・shutdown・close。send は種類だけ）
    var log: [String] { state.withLock { $0.log } }
    func attach(_ rec: Recorder) { state.withLock { $0.rec = rec } }
    /// **次からの send の成否を変える**（false の間、send は sent に記録だけして false を返す = 送る列に積めなかった。IkesuLinkTests の FakeLink.setAccepts と同じ決まり）
    func setAccepts(_ on: Bool) { state.withLock { $0.accepts = on } }
    /// 受信の流れに1件流す
    func emit(_ e: LinkEvent) { continuation.yield(e) }
    /// 終わりを決める（closed() が返る）。2回目以降は、最初の値のまま（closed() は何度呼んでも同じ値）
    func finish(_ c: LinkClose) {
        let (value, waiters) = state.withLock { s -> (LinkClose, [CheckedContinuation<LinkClose, Never>]) in
            if let existing = s.close { return (existing, []) }
            s.close = c
            let w = s.closeWaiters
            s.closeWaiters = []
            return (c, w)
        }
        waiters.forEach { $0.resume(returning: value) }
        continuation.finish()
    }
    /// 終わるまで待つ（finish が呼ばれるまで返らない）
    func closed() async -> LinkClose {
        await withCheckedContinuation { (c: CheckedContinuation<LinkClose, Never>) in
            let ready: LinkClose? = state.withLock { s in
                if let close = s.close { return close }
                s.closeWaiters.append(c)
                return nil
            }
            if let ready { c.resume(returning: ready) }
        }
    }
    func start() { record("start") }
    func send(_ message: JSONValue) -> Bool {
        let kind = message["type"]?.stringValue ?? "?"
        return state.withLock { s in
            s.sent.append(message)
            s.log.append("send:\(kind)")
            s.rec?.add("send:\(kind)")
            return s.accepts
        }
    }
    func setOperable(_ on: Bool) { record("operable:\(on)") }
    /// 試験が holdShutdown(true) にしている間は、返らない（releaseShutdown で放すまで）。記録は、呼ばれた時点で書く
    func shutdown(final messages: [JSONValue], deadline: Duration) async {
        let kinds = messages.map { $0["type"]?.stringValue ?? "?" }.joined(separator: ",")
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let pass: Bool = state.withLock { s in
                s.log.append("shutdown:\(kinds)")
                s.rec?.add("shutdown")
                if s.holdShutdown { s.shutdownWaiters.append(c); return false }
                return true
            }
            if pass { c.resume() }
        }
    }
    /// shutdown を止める（on）。止めている間に来た shutdown は、releaseShutdown で放すまで返らない
    func holdShutdown(_ on: Bool) { state.withLock { $0.holdShutdown = on } }
    /// 止まっている shutdown を、全部返す。以後の shutdown は、止めていなければ返る
    func releaseShutdown() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.holdShutdown = false
            let w = s.shutdownWaiters
            s.shutdownWaiters = []
            return w
        }
        waiters.forEach { $0.resume() }
    }
    /// 同期。その場で閉じる（終わりの知らせは .local。送信待ちは捨てる = 送らない）
    func close() {
        record("close")
        finish(LinkClose(kind: .local))
    }
    private func record(_ s: String) {
        state.withLock { st in
            st.log.append(s)
            st.rec?.add(s)
        }
    }
}

/// 偽の接続を作る。makeLink・makePairingLink は、試験が投げさせられる（E27）。投げた時は、記録にも接続の一覧にも何も足さない
@MainActor final class FakeLinks: LinkMaking {
    var made: [FakeLink] = []
    var rec: Recorder?
    var makeError: Error?   // 入れると、次からの makeLink・makePairingLink が、これを投げる（nil で元に戻す）
    func makeLink(for machine: Machine) throws -> any RelayLinking {
        if let e = makeError { throw e }
        return add(name: "makeLink:\(machine.id)")
    }
    func makePairingLink(code: PairingCode, noisePrivateKey: Data) throws -> any RelayLinking {
        if let e = makeError { throw e }
        return add(name: "makePairing")
    }
    private func add(name: String) -> FakeLink {
        let l = FakeLink()
        if let rec { l.attach(rec) }
        rec?.add(name)
        made.append(l)
        return l
    }
}

final class FakeSecrets: SecretStoring {
    private let state = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])
    func read(_ key: String) throws -> Data? { state.withLock { $0[key] } }
    func write(_ key: String, _ value: Data) throws { state.withLock { $0[key] = value } }
    func delete(_ key: String) throws { state.withLock { $0[key] = nil } }   // 無い時も投げない（SecretStoring のコメント）
}

/// 偽の署名役。呼ばれた回数を数える。試験が結果を選ぶ: setOutcome（止めていない時に返す結果）、setHold（止める）、resolveNext（止めている一番古い署名へ結果を返す）
final class FakeSigner: OperateSigning {
    enum Outcome: Sendable, Equatable { case signed(Data), cancelled, keyInvalidated, unavailable(String) }
    struct State: Sendable {
        var calls = 0; var hold = false; var outcome: Outcome = .signed(Data())
        var pending: [CheckedContinuation<Outcome, Never>] = []
        var reasons: [String] = []   // sign が受けた reason（認証の表示の文）を、呼ばれた順に
        var rec: Recorder?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// sign が呼ばれた回数（止めている間の分も入る。減らない）
    var calls: Int { state.withLock { $0.calls } }
    /// 結果を返さずに止めている署名の数
    var pendingCount: Int { state.withLock { $0.pending.count } }
    /// sign が受けた reason（呼ばれた順）
    var reasons: [String] { state.withLock { $0.reasons } }
    func attach(_ rec: Recorder) { state.withLock { $0.rec = rec } }
    func setOutcome(_ o: Outcome) { state.withLock { $0.outcome = o } }
    func setHold(_ on: Bool) { state.withLock { $0.hold = on } }
    /// 止めている一番古い署名に、結果を返す。待っている物が無ければ false
    @discardableResult func resolveNext(_ o: Outcome) -> Bool {
        let next: CheckedContinuation<Outcome, Never>? = state.withLock { s in
            guard !s.pending.isEmpty else { return nil }
            return s.pending.removeFirst()
        }
        guard let next else { return false }
        next.resume(returning: o)
        return true
    }
    func sign(_ message: Data, reason: String) async throws -> Data {
        let outcome = await withCheckedContinuation { (c: CheckedContinuation<Outcome, Never>) in
            let now: Outcome? = state.withLock { s in
                s.calls += 1
                s.reasons.append(reason)
                s.rec?.add("sign")
                if s.hold { s.pending.append(c); return nil }
                return s.outcome
            }
            if let now { c.resume(returning: now) }
        }
        switch outcome {
        case .signed(let d): return d
        case .cancelled: throw OperateSignError.cancelled
        case .keyInvalidated: throw OperateSignError.keyInvalidated
        case .unavailable(let text): throw OperateSignError.unavailable(text)
        }
    }
}

/// 偽の鍵。**公開鍵は、reset() のたびに替わる**（中身は、作り直した回数の1バイト）。resets は、reset() が呼ばれた回数。**reset() が成功したら、exists は true**（作り直すと、鍵がある）。
/// 試験が投げさせられる: setFailures（publicSPKI・reset が、その失敗を投げる。失敗した reset は、resets と公開鍵の番号は進むが、exists は変えない）。署名は signing（FakeSigner）
final class FakeOperateKey: OperateKeyProviding {
    struct State: Sendable {
        var exists = false; var serial: UInt8 = 0; var resets = 0
        var spkiFailure: OperateKeyFailure?; var resetFailure: OperateKeyFailure?
        var rec: Recorder?
        var signerAsks = 0   // signer() が呼ばれた回数（署名役を頼んだ数。署名の開始より前に数える）
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// この鍵の署名役（signer() が返す物と同じ。試験は、呼ばれた回数や結果をここで見て・選ぶ）
    let signing = FakeSigner()
    var exists: Bool { state.withLock { $0.exists } }
    var resets: Int { state.withLock { $0.resets } }
    /// signer() が呼ばれた回数（認証の開始を頼んだ数。署名の Task より前に増える）
    var signerAskCount: Int { state.withLock { $0.signerAsks } }
    func attach(_ rec: Recorder) { state.withLock { $0.rec = rec }; signing.attach(rec) }
    /// 次からの publicSPKI・reset を失敗させる（nil で元に戻す）
    func setFailures(publicSPKI: OperateKeyFailure?, reset: OperateKeyFailure?) {
        state.withLock { $0.spkiFailure = publicSPKI; $0.resetFailure = reset }
    }
    func publicSPKI() throws -> Data {
        try state.withLock { s in
            if let f = s.spkiFailure { throw f }
            s.exists = true
            return Data([s.serial])
        }
    }
    func signer() -> any OperateSigning { state.withLock { $0.signerAsks += 1 }; return signing }
    func existingSPKI() -> Data? { state.withLock { $0.exists ? Data([$0.serial]) : nil } }
    func reset() throws {
        try state.withLock { s in
            s.resets += 1
            s.serial &+= 1
            s.rec?.add("key.reset")
            if let f = s.resetFailure { throw f }
            s.exists = true
        }
    }
}

/// 偽の保存。試験が投げさせられる（load・save・preserveUnreadable）。投げた呼び出しは、記録にも、中身にも、何も足さない
final class FakeMachines: MachinePersisting {
    struct State: Sendable {
        var machines: [Machine] = []
        var loadFails = false; var saveFails = false; var preserveFails = false
        var preserved = 0
        var rec: Recorder?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// 今保存されている一覧（save が成功した後の値）
    var stored: [Machine] { state.withLock { $0.machines } }
    /// preserveUnreadable が成功した回数
    var preserved: Int { state.withLock { $0.preserved } }
    func attach(_ rec: Recorder) { state.withLock { $0.rec = rec } }
    /// 次からの呼び出しを失敗させる（引数に渡した物だけ変える。true で失敗、false で成功）
    func setFails(load: Bool? = nil, save: Bool? = nil, preserve: Bool? = nil) {
        state.withLock { s in
            if let load { s.loadFails = load }
            if let save { s.saveFails = save }
            if let preserve { s.preserveFails = preserve }
        }
    }
    func load() throws -> [Machine] {
        try state.withLock { s in
            if s.loadFails { throw FakeFailure() }
            s.rec?.add("load")
            return s.machines
        }
    }
    func save(_ machines: [Machine]) throws {
        try state.withLock { s in
            if s.saveFails { throw FakeFailure() }
            s.machines = machines
            s.rec?.add("save")
        }
    }
    func preserveUnreadable() throws {
        try state.withLock { s in
            if s.preserveFails { throw FakeFailure() }
            s.preserved += 1
            s.rec?.add("preserve")
        }
    }
}

struct FakePrefs: PreferencesStoring { func double(_ key: String) -> Double? { nil }; func set(_ value: Double, _ key: String) {} }
/// 値を覚える保存の偽物（試験が読み戻す。確かめてから送る・文字の大きさ などの設定の試験が使う）
final class MemoryPrefs: PreferencesStoring, Sendable {
    private let values = OSAllocatedUnfairLock<[String: Double]>(initialState: [:])
    init(_ initial: [String: Double] = [:]) { values.withLock { $0 = initial } }
    func double(_ key: String) -> Double? { values.withLock { $0[key] } }
    func set(_ value: Double, _ key: String) { values.withLock { $0[key] = value } }
}
/// 偽の回線。emit(true/false) で、onChange に知らせを渡す（前に受けた値と比べるのは AppModel）
@MainActor final class FakePath: PathMonitoring {
    var onChange: ((Bool) -> Void)?
    var rec: Recorder?
    private(set) var starts = 0
    func start() { starts += 1; rec?.add("path.start") }
    func stop() { rec?.add("path.stop") }
    func emit(_ up: Bool) { onChange?(up) }
}
/// 偽の後ろ台（BackgroundTasking）。begin は、1回ごとに違う id を返す。expireNow で、今の期限を起こす（渡された expiration を呼ぶ）
@MainActor final class FakeBackground: BackgroundTasking {
    let rec: Recorder; init(_ r: Recorder) { rec = r }
    private var nextId = 0
    private var expiration: (@MainActor () -> Void)?
    func begin(_ name: String, expiration: @escaping @MainActor () -> Void) -> Int {
        nextId += 1
        self.expiration = expiration
        rec.add("begin")
        return nextId
    }
    func end(_ id: Int) { rec.add("end:\(id)") }
    /// 期限を起こす（最後に begin で渡された expiration を呼ぶ）
    func expireNow() { expiration?() }
}
@MainActor final class FakePasteboard: PasteboardAccessing { var string: String?; func setString(_ s: String) { string = s } }
@MainActor final class FakeURLs: URLOpening { var opened: [URL] = []; func open(_ url: URL) { opened.append(url) } }
@MainActor final class FakeCover: PrivacyCovering {
    let rec: Recorder; init(_ r: Recorder) { rec = r }
    var isShown = false
    func show(message: String?) { isShown = true; rec.add("cover.show") }
    func hide() { isShown = false; rec.add("cover.hide") }
}
/// 偽の読み取り。読み取り1回ごとに、start で渡された2つの閉包を持つ。deliver・fail で、今の読み取りへ知らせる。stop の後は、知らせは届かない
@MainActor final class FakeQR: QRScanning {
    var readiness = QRReadiness.ready
    var rec: Recorder?
    private(set) var starts = 0
    private var onText: (@MainActor (String) -> Void)?
    private var onFailure: (@MainActor () -> Void)?
    func prepare() async -> QRReadiness { readiness }
    func start(onText: @escaping @MainActor (String) -> Void, onFailure: @escaping @MainActor () -> Void) {
        starts += 1
        rec?.add("qr.start")
        self.onText = onText
        self.onFailure = onFailure
    }
    func stop() { rec?.add("qr.stop"); onText = nil; onFailure = nil }
    func deliver(_ text: String) { onText?(text) }
    func fail() { onFailure?() }
}
/// 偽の音声。prepare の答え（readiness。無ければ accessGranted で ready か denied）・券の start・取っ手の結果を、試験が選ぶ（startFailure・stopFailure は、投げる値。text は、結果が返す文字）
@MainActor final class FakeSpeech: SpeechRecognizing {
    var readiness: SpeechReadiness?
    var accessGranted = true
    var text = ""   // 結果が返す文字（空 = 聞き取れなかった）
    var startFailure: SpeechFailure?
    var stopFailure: SpeechFailure?
    var rec: Recorder?
    private(set) var running = false
    private(set) var prepareCalls = 0
    private(set) var installCalls = 0
    var installFailure: Error?
    /// 今の録音の結果の送り先（試験が途中の文字を送る）
    var eventSink: (@MainActor (SpeechEvent) -> Void)?
    /// 途中の文字を、今の録音に送る（録音していない時は何もしない）
    func partial(_ text: String) { eventSink?(.partial(text)) }
    /// 準備の途中で止める門（試験が「準備中」を見てから、進める）。無ければ、すぐ終わる
    var prepareGate: (@MainActor () async -> Void)?
    /// 結果を返す前で止める門（試験が「文字にしている最中」を見てから、返す）。無ければ、すぐ返す
    var stopGate: (@MainActor () async -> Void)?
    func prepare() async -> SpeechReadiness {
        prepareCalls += 1
        await prepareGate?()
        if let readiness { return readiness }
        return accessGranted ? .ready(FakeTicket(speech: self)) : .denied
    }
    /// 取得の途中で止める門（試験が「取得中」の知らせを見てから、取得を進める）。無ければ、すぐ終わる
    var installGate: (@MainActor () async -> Void)?
    func installModel() async throws {
        installCalls += 1
        await installGate?()
        if let installFailure { throw installFailure }
    }
    fileprivate func started() { running = true; rec?.add("speech.start") }
    fileprivate func startFailed() { running = false }
    fileprivate func stopped() { running = false; rec?.add("speech.stop") }
    fileprivate func cancelled() { running = false; rec?.add("speech.cancel") }
}
/// 偽の券。1枚で1回だけ start する（startFailure なら投げる）
@MainActor final class FakeTicket: PreparedSpeech {
    private weak var speech: FakeSpeech?
    private(set) var startCalls = 0
    private(set) var discardCalls = 0
    private var used = false
    init(speech: FakeSpeech) { self.speech = speech }
    func start(onEvent: @escaping @MainActor (SpeechEvent) -> Void) throws -> any SpeechRecording {
        startCalls += 1
        guard let speech, !used else { throw SpeechFailure.failed("券は1回だけ使える") }
        used = true
        if let f = speech.startFailure { speech.startFailed(); throw f }
        speech.eventSink = onEvent
        speech.started()
        return FakeRecording(speech: speech)
    }
    func discard() { discardCalls += 1 }
}
/// 偽の取っ手。stopAudio・result・cancel は、この録音にだけ効く
@MainActor final class FakeRecording: SpeechRecording {
    private weak var speech: FakeSpeech?
    private var finished = false
    init(speech: FakeSpeech) { self.speech = speech }
    func stopAudio() { speech?.stopped() }
    func result() async throws -> String {
        if let f = speech?.stopFailure { throw f }
        await speech?.stopGate?()
        return speech?.text ?? ""
    }
    func cancel() {
        guard !finished else { return }
        finished = true
        speech?.cancelled()
    }
}
@MainActor final class FakeTerminal: TerminalRendering {
    let rec: Recorder; init(_ r: Recorder) { rec = r }
    func feed(_ data: Data) { rec.add("feed") }
    var hasWaitingOutput = false
    var outputOverflowed = false
    var gridSize = (cols: 80, rows: 24)
    func reset() { rec.add("reset") }
    var text = ""   // 画面の文字（既定は空。ペインの文字の試験が入れる）
    func snapshot() -> TerminalScreenData { TerminalScreenData.fromText(text, cols: 80, rows: 24) }
    var fontSize: Double = 12
    var cellSize: (width: Double, height: Double) { (8, 16) }
    var cursorKeysApplicationMode = false
    var onReply: ((Data) -> Void)?
    var onSize: ((Int, Int) -> Void)?
    var onCellSize: ((Int, Int) -> Void)?
    var onDisplayable: ((Bool) -> Void)?
}
/// 偽の片付け先（LockSweeping）。呼ばれた片付けを scopes に残し、rec にも書く
@MainActor final class FakeSweeper: LockSweeping {
    var scopes: [SweepScope] = []
    var rec: Recorder?
    func sweep(_ scope: SweepScope) {
        scopes.append(scope)
        rec?.add("sweep:\(FakeSweeper.name(of: scope))")
    }
    static func name(of scope: SweepScope) -> String {
        switch scope {
        case .transportLost(let source): return "transportLost:\(source)"
        case .machine(let source, let reason): return "machine:\(source):\(reason)"
        case .all: return "all"
        }
    }
}
/// 偽の今見ている PC の知らせ（SelectionObserving）
@MainActor final class FakeSelection: SelectionObserving {
    var seen: [String?] = []
    var rec: Recorder?
    func selectedMachineChanged(to source: String?) { seen.append(source); rec?.add("select:\(source ?? "nil")") }
}

/// 偽の時計。**中身と試験の書き方は、IkesuLinkTests/FakeClock.swift と同じ**（試験ターゲットが別なので、同じ物をここにも置く。片方だけを変えない）
final class FakeClock: Clock {
    typealias Duration = Swift.Duration
    struct Instant: InstantProtocol {
        var offset: Swift.Duration
        func advanced(by d: Swift.Duration) -> Instant { Instant(offset: offset + d) }
        func duration(to other: Instant) -> Swift.Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }
    struct WaitTimeout: Error { let wanted: Int; let waiting: Int }
    private struct State: Sendable {
        var now: Swift.Duration = .zero
        var nextID = 0
        var started = 0
        var sleepers: [Int: (deadline: Swift.Duration, wake: CheckedContinuation<Void, any Error>)] = [:]
        var cancelled: Set<Int> = []
        var watchers: [Int: (wanted: Int, done: CheckedContinuation<Bool, Never>)] = [:]
        /// 待ちの数が変わった後に呼ぶ。数が合った見張りを外して返す（ロックの外で起こす）
        mutating func matched() -> [CheckedContinuation<Bool, Never>] {
            let hit = watchers.filter { $0.value.wanted == sleepers.count }
            for k in hit.keys { watchers[k] = nil }
            return hit.values.map { $0.done }
        }
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    var now: Instant { Instant(offset: state.withLock { $0.now }) }
    var minimumResolution: Swift.Duration { .zero }
    /// 今、待っている sleep の数（期限が来て起こされた物・取り消された物は、入らない）
    var waiting: Int { state.withLock { $0.sleepers.count } }
    /// 今までに始まった sleep の総数（起こされた物・取り消された物も入る。減らない）
    var started: Int { state.withLock { $0.started } }
    /// ほかの Task に、順を 1000 回譲る。**起きない事を見る時だけ使う**（始まる事を待つ時は untilWaiting。こちらは、混んだ時に必ず間に合う保証が無い）。**間違った作りを見つけるための物で、「始まらない」ことの保証ではない**
    func settle() async { for _ in 0..<1000 { await Task.yield() } }
    func sleep(until deadline: Instant, tolerance: Swift.Duration?) async throws {
        let id = state.withLock { s in s.nextID += 1; s.started += 1; return s.nextID }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                let (act, seen): (Int, [CheckedContinuation<Bool, Never>]) = state.withLock { s in
                    if s.cancelled.remove(id) != nil { return (2, []) }
                    if s.now >= deadline.offset { return (1, []) }
                    s.sleepers[id] = (deadline.offset, c); return (0, s.matched())
                }
                if act == 1 { c.resume() } else if act == 2 { c.resume(throwing: CancellationError()) }
                seen.forEach { $0.resume(returning: true) }
            }
        } onCancel: {
            let (c, seen): (CheckedContinuation<Void, any Error>?, [CheckedContinuation<Bool, Never>]) = state.withLock { s in
                guard let w = s.sleepers.removeValue(forKey: id) else { s.cancelled.insert(id); return (nil, []) }
                return (w.wake, s.matched())
            }
            c?.resume(throwing: CancellationError())
            seen.forEach { $0.resume(returning: true) }
        }
    }
    /// 時刻だけを進める。待っている sleep は起こさない（期限の判定が、結果の側だけで決まる事を見る）。起こすのは advance(by:)
    func moveTimeOnly(by d: Swift.Duration) { state.withLock { $0.now += d } }
    /// 時刻を進め、期限の来た sleep を、期限の早い順に起こす。**起こした先が次の sleep を始めるのは、この後**（待たない。次の待ちは untilWaiting で待つ）
    func advance(by d: Swift.Duration) {
        let (due, seen): ([CheckedContinuation<Void, any Error>], [CheckedContinuation<Bool, Never>]) = state.withLock { s in
            s.now += d
            let hit = s.sleepers.filter { $0.value.deadline <= s.now }.sorted { ($0.value.deadline, $0.key) < ($1.value.deadline, $1.key) }
            for (k, _) in hit { s.sleepers[k] = nil }
            return (hit.map { $0.value.wake }, s.matched())
        }
        due.forEach { $0.resume() }
        seen.forEach { $0.resume(returning: true) }
    }
    /// 待っている sleep が、ちょうど n 個になるまで待つ。**順を譲って回すのではなく、数が変わった時に起こされる**。上限（本当の時間）までに n にならなければ、失敗として投げる
    func untilWaiting(_ n: Int, timeout: Swift.Duration = .seconds(2)) async throws {
        let id = state.withLock { s in s.nextID += 1; return s.nextID }
        let limit = Task { [state] in
            try await Task.sleep(for: timeout)
            let c = state.withLock { s in s.watchers.removeValue(forKey: id)?.done }
            c?.resume(returning: false)
        }
        let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            let now = state.withLock { s -> Bool in
                if s.sleepers.count == n { return true }
                s.watchers[id] = (n, c); return false
            }
            if now { c.resume(returning: true) }
        }
        limit.cancel()
        if !ok { throw WaitTimeout(wanted: n, waiting: waiting) }
    }
}
/// 試験の材料一式。`World().deps()` で、AppModel に渡す Dependencies を作る。偽物は、ここの1つずつを持ち、記録は rec へ同じ配列に書く
@MainActor struct World {
    let rec: Recorder
    let links: FakeLinks
    let key: FakeOperateKey
    let machines: FakeMachines
    let path: FakePath
    let background: FakeBackground
    let cover: FakeCover
    let qr: FakeQR
    let speech: FakeSpeech
    let reminders: FakeReminders
    let pasteboard: FakePasteboard
    let urls: FakeURLs
    let clock: FakeClock
    /// 壁の時計（Date）。試験が進める（deps.now が読む）
    let wallNow = OSAllocatedUnfairLock(initialState: Date())
    /// この World だけの置き場（temporaryDirectory の下。作るたびに違う名前。試験が後片付けする）
    let mediaRoot: URL
    private let ids = OSAllocatedUnfairLock(initialState: 0)
    init() {
        mediaRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ikesu-features-\(UUID().uuidString)", isDirectory: true)
        let r = Recorder()
        rec = r
        links = FakeLinks(); links.rec = r
        key = FakeOperateKey(); key.attach(r)
        machines = FakeMachines(); machines.attach(r)
        path = FakePath(); path.rec = r
        background = FakeBackground(r)
        cover = FakeCover(r)
        qr = FakeQR(); qr.rec = r
        speech = FakeSpeech(); speech.rec = r
        reminders = FakeReminders()
        pasteboard = FakePasteboard()
        urls = FakeURLs()
        clock = FakeClock()
    }
    func deps() -> Dependencies {
        let ids = self.ids
        let wall = self.wallNow
        return Dependencies(secrets: FakeSecrets(), operateKey: key, machines: machines, preferences: FakePrefs(), path: path,
                            background: background, pasteboard: pasteboard, urls: urls, cover: cover, qr: qr,
                            speech: speech, reminders: reminders, links: links, clock: clock, mediaRoot: mediaRoot,
                            urlPolicy: RelayURLPolicy(), deviceName: "test",
                            newId: { ids.withLock { n in n += 1; return "id\(n)" } }, now: { wall.withLock { $0 } })
    }
}

/// 通知の偽物。呼び出しごとに番号を付け、答えは試験が返す（時点を別々に進める）。試験の終わりに resolveAll() で、残った待ちを全部返す
@MainActor final class FakeReminders: ReminderScheduling {
    private(set) var calls: [String] = []
    /// OS に予約が残っている（add が受けられ、まだ鳴っていない）
    private(set) var pending = false
    /// 鳴って、届いた通知が残っている
    private(set) var delivered = false
    private var prepareCount = 0
    private var addCount = 0
    private var prepareWaiters: [Int: CheckedContinuation<ReminderPermission, Never>] = [:]
    private var addWaiters: [Int: CheckedContinuation<Bool, Never>] = [:]

    func prepare() async -> ReminderPermission {
        calls.append("prepare")
        let n = prepareCount
        prepareCount += 1
        return await withCheckedContinuation { prepareWaiters[n] = $0 }
    }
    /// 答えが来る前に OS が受けた（予約が残る）。replyAdd の前に呼んでよい
    func acceptAdd(_ n: Int) { pending = true }
    func add(after: Duration) async -> Bool {
        calls.append("add")
        let n = addCount
        addCount += 1
        return await withCheckedContinuation { addWaiters[n] = $0 }
    }
    /// 残っている物だけを消す（OS は、無い予約を消しても何も起きない。何も無い時は記録しない）
    func cancelPending() { if pending { calls.append("cancel"); pending = false } }
    func clearDelivered() { if delivered { calls.append("clear"); delivered = false } }

    /// 鳴った（届いた）。予約は無くなり、届いた分が残る
    func deliver() { pending = false; delivered = true }

    /// n 番目の prepare に答える
    func replyPrepare(_ n: Int, _ permission: ReminderPermission) { prepareWaiters.removeValue(forKey: n)?.resume(returning: permission) }
    /// n 番目の add に答える（ok が false なら、予約は残らない）
    func replyAdd(_ n: Int, _ ok: Bool) { if !ok { pending = false }; addWaiters.removeValue(forKey: n)?.resume(returning: ok) }

    /// 試験の終わりに、返していない答えを全部返す（呼んだ側の Task が終わるまで待つのは、試験の役目）
    func resolveAll() {
        for c in prepareWaiters.values { c.resume(returning: .failed) }
        prepareWaiters = [:]
        for c in addWaiters.values { c.resume(returning: false) }
        addWaiters = [:]
    }
}
