import AVFoundation
import IkesuCore
import IkesuFeatures
import os
import XCTest
@testable import Ikesu

// 新しい認識の口（SpeechAnalyzerAdapter・Recording）の試験。OS の部品は偽物に替え、呼ばれた順を SpeechCallLog に残す。
// 古いアダプタの試験（SFSpeechAdapterTests）は、そのまま残す（切り替えは V8）。

/// 偽の文字起こしの口。結果は試験が決める（finish）。取り消しは、待っている結果を取り消しとして返す（本物の口と同じ）
final class FakeTranscriptionPort: TranscriptionPort, Sendable {
    let partials: AsyncStream<String>
    private let outcome: AsyncStream<RunEnd>
    private let outcomeIn: AsyncStream<RunEnd>.Continuation
    private let log: SpeechCallLog
    private struct Counts: Sendable { var accepted = 0, endAudio = 0, cancel = 0, result = 0 }
    private let counts = OSAllocatedUnfairLock(initialState: Counts())

    private let partialsIn: AsyncStream<String>.Continuation
    /// 文字の流れが終わった（閉じられた・読み手に取り消された）時に立つ
    private let partialsEndedFlag: OSAllocatedUnfairLock<Bool>

    init(log: SpeechCallLog) {
        self.log = log
        let partialMade = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(1))
        let ended = OSAllocatedUnfairLock(initialState: false)
        partials = partialMade.stream
        partialsIn = partialMade.continuation
        partialsEndedFlag = ended
        partialMade.continuation.onTermination = { _ in ended.withLock { $0 = true } }
        let made = AsyncStream.makeStream(of: RunEnd.self, bufferingPolicy: .bufferingNewest(1))
        outcome = made.stream
        outcomeIn = made.continuation
    }

    var partialsEnded: Bool { partialsEndedFlag.withLock { $0 } }
    var acceptedFrames: Int { counts.withLock { $0.accepted } }
    var endAudioCount: Int { counts.withLock { $0.endAudio } }
    var cancelCount: Int { counts.withLock { $0.cancel } }
    /// result() を読み始めた回数（待ちが始まったことを、状態で見るため）
    var resultCalls: Int { counts.withLock { $0.result } }

    func begin() { log.add("port.begin") }
    func append(_ frame: TapFrame) { counts.withLock { $0.accepted += 1 } }
    func endAudio() {
        counts.withLock { $0.endAudio += 1 }
        log.add("port.endAudio")
    }
    func cancel() {
        counts.withLock { $0.cancel += 1 }
        log.add("port.cancel")
        outcomeIn.yield(.cancelled)
        outcomeIn.finish()
    }
    func result() async -> RunEnd {
        counts.withLock { $0.result += 1 }
        for await end in outcome { return end }
        return .cancelled
    }

    /// 試験が、途中の文字を流す（認識器が文字を変えた時の知らせ）
    func emitPartial(_ text: String) { partialsIn.yield(text) }

    /// 試験が、認識の結果を決める（先に決まったものだけが届く）
    func finish(_ end: RunEnd) {
        outcomeIn.yield(end)
        outcomeIn.finish()
        partialsIn.finish()   // 結果が決まれば、文字の流れも閉じる
    }
}

/// 偽の OS の録音・文字起こしの部品。呼ばれた順を log に残し、失敗は指定どおりに投げる
@MainActor final class FakeAnalyzerPlatform: AnalyzerPlatform {
    let log = SpeechCallLog()
    var status: SpeechModelStatus = .installed
    /// installModel() の後の状態（取り込めたか・取り込めなかったか）
    var installResult: SpeechModelStatus = .installed
    var micGranted = true
    var failInstall: Error?
    var failMakePort: Error?
    var failSession = false
    var failTap = false
    var failEngine = false
    /// エンジンが動いているか（開始で true、止めると false。システムが止めた試験は engineStoppedBySystem で作る）
    var engineRunning = false
    var tapError: Error = FakeSpeechError()
    private(set) var tapBlock: AudioTap?
    private(set) var ports: [FakeTranscriptionPort] = []
    private var deactivationHandlers: [Int: @MainActor () -> Void] = [:]
    private var retiredHandlers: [Int: @MainActor () -> Void] = [:]
    private var lastObserver = 0

    /// 待っている間に1回行う（取り消しの試験が、待っている間にやめるため）
    var duringModelStatus: (() async -> Void)?
    var duringMicrophone: (() async -> Void)?
    var duringMakePort: (() async -> Void)?
    /// 音声セッションを有効にする時に1回行う（始めている最中の中断の試験）
    var duringActivate: (() -> Void)?
    /// 始めている最中の各段で1回行う（観測の登録の後・tap の取り付けの中・エンジンの開始の中）
    var duringObserve: (() -> Void)?
    /// n 番目の認識の口（券から作られた順）。無ければ、範囲外で落とさず、試験の失敗にする（直接作った録音の口は、ここに無い）
    /// 作った認識器の強い参照を、記録から外す（持ち分が残していなければ、認識器は消える）
    func dropPortReferences() { ports.removeAll() }

    func port(_ n: Int, file: StaticString = #filePath, line: UInt = #line) -> FakeTranscriptionPort {
        if n < ports.count { return ports[n] }
        XCTFail("ports[\(n)] が無い（券から作られていない録音の口を、番号で使った）", file: file, line: line)
        return FakeTranscriptionPort(log: log)
    }
    /// 今いる観測の数（始めると1つ増え、外すと1つ減る）
    var observationCount: Int { deactivationHandlers.count }
    var duringTap: (() -> Void)?
    var duringEngine: (() -> Void)?
    /// 止める途中の所で1回行う（観測を外した後・tap を外した後）
    var duringStopObserving: (() -> Void)?
    var duringRemoveTap: (() -> Void)?

    func modelStatus() async -> SpeechModelStatus {
        log.add("model.status")
        await duringModelStatus?()
        return status
    }

    func requestMicrophone() async -> Bool {
        log.add("mic")
        await duringMicrophone?()
        return micGranted
    }

    func installModel() async throws {
        log.add("model.install")
        if let failInstall { throw failInstall }
        status = installResult
    }

    func makePort() async throws -> any TranscriptionPort {
        log.add("port.make")
        await duringMakePort?()
        if let failMakePort { throw failMakePort }
        let port = FakeTranscriptionPort(log: log)
        ports.append(port)
        return port
    }

    func activateSession() throws {
        log.add("session.activate")
        duringActivate?()
        if failSession { throw FakeSpeechError() }
    }

    func restoreSession() { log.add("session.restore") }

    func installTap(_ tap: @escaping AudioTap) throws {
        log.add("tap.install")
        if failTap { throw tapError }
        tapBlock = tap
        duringTap?()
    }

    func removeTap() {
        log.add("tap.remove")
        tapBlock = nil
        duringRemoveTap?()
    }

    var engineIsRunning: Bool { engineRunning }

    func startEngine() throws {
        log.add("engine.start")
        duringEngine?()
        if failEngine { throw FakeSpeechError() }
        engineRunning = true
    }

    func stopEngine() {
        log.add("engine.stop")
        engineRunning = false
    }

    /// システムや機器の変化で、エンジンだけが止まった（止まってから、観測の知らせが届く）
    func engineStoppedBySystem() {
        engineRunning = false
        fireDeactivation()
    }

    func observeDeactivation(_ handler: @escaping @MainActor () -> Void) -> Int {
        log.add("deactivation.observe")
        lastObserver += 1
        deactivationHandlers[lastObserver] = handler
        duringObserve?()
        return lastObserver
    }

    func stopObserving(_ id: Int) {
        log.add("deactivation.stop")
        retiredHandlers[id] = deactivationHandlers[id]
        deactivationHandlers[id] = nil
        duringStopObserving?()
    }

    /// 外した後に届いた、遅れた知らせ（外す前に OS が送ったものが、外した後に届く競合）
    func fireRetiredDeactivation() {
        for handler in retiredHandlers.values { handler() }
    }

    /// システムが音声を止めた（観測している全部に知らせる）
    func fireDeactivation() {
        for handler in deactivationHandlers.values { handler() }
    }
}

/// 録音装置の持ち主の登録の偽物。今の持ち主を、そのまま外から見せる（登録と解除の試験は、ここを見る）
@MainActor final class FakeOwnerRegistry: AudioOwnerRegistry {
    private(set) weak var current: Recording?
    private(set) var claims = 0
    private(set) var releases = 0
    private var currentLease: AudioLease?
    func claimAudio(_ recording: Recording, lease: AudioLease) throws {
        claims += 1
        if let old = current, old !== recording {
            if old.phase == .starting { throw SpeechFailure.failed("音声認識の準備ができていません") }   // 実物と同じ
            old.cancel()   // 前の持ち主を先に片付ける（実物と同じ）
        }
        currentLease?.release(endAudio: false)                      // 前の持ち分を片付ける（実物と同じ）
        currentLease = lease
        current = recording
    }
    func releaseAudio(_ lease: AudioLease) {
        releases += 1
        guard currentLease === lease else { return }   // 登録されているのが別の持ち分なら、外さない（実物と同じ）
        currentLease = nil
        current = nil
    }
}

/// 認識の4つの段の偽物（TranscriptionRun に入れる）。音を数え、読み役の結果を決め、取り消しの回数を数える
final class FakeAnalyzerSteps: RecognitionSteps, Sendable {
    typealias Input = Int
    private struct State: Sendable {
        var cancelNow = 0, received = 0, readEntered = 0, analyzeStarted = 0, delivered = 0
        var cancelled = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let pieces: [VoicePiece]
    /// わざと遅く失敗する設定（通常の偽物とは分ける）。入力が届くか取り消されるまで待ち、取り消しの後にも投げる
    private let slowFailure: (any Error)?

    /// slowFailure: 競合の試験のための、わざと遅い失敗（音が届いた後に、取り消しと競合して失敗する形）
    init(pieces: [VoicePiece] = [], slowFailure: (any Error)? = nil) {
        self.pieces = pieces
        self.slowFailure = slowFailure
    }

    var cancelCount: Int { state.withLock { $0.cancelNow } }
    var readEntered: Int { state.withLock { $0.readEntered } }
    var analyzeStarted: Int { state.withLock { $0.analyzeStarted } }
    var received: Int { state.withLock { $0.received } }
    var delivered: Int { state.withLock { $0.delivered } }

    func makeConverter() -> FrameConverter<Int> {
        FrameConverter(convert: { _ in [1] }, flush: { [] })
    }

    func analyze(_ inputs: TrackedInputs<Int>) async throws {
        // 作業を始めるかの判定と、始めた数の記録を、1つのロックで行う。取り消された後は、始めずに投げる（契約）
        let started = state.withLock { s -> Bool in
            if s.cancelled { return false }
            s.analyzeStarted += 1
            return true
        }
        guard started else { throw CancellationError() }
        for await _ in inputs {
            // 取り消された後に届いた入力は、数えずに読むのをやめる
            let counted = state.withLock { s -> Bool in
                if s.cancelled { return false }
                s.received += 1
                return true
            }
            if !counted { break }
        }
    }

    func readResults(_ onPiece: @escaping @Sendable (VoicePiece) throws -> Void) async throws {
        // 取り消し済みの入口は、作業を始めずに投げる（契約）
        if state.withLock({ $0.cancelled }) { throw CancellationError() }
        if let slowFailure {
            state.withLock { $0.readEntered += 1 }
            // 入力が来るか、取り消されるまで待つ。取り消しの後も、失敗を投げる（取り消しと失敗が競合する順）
            while state.withLock({ $0.received == 0 && !$0.cancelled }) { await Task.yield() }
            throw slowFailure
        }
        for piece in pieces {
            // 取り消された後は、結果を渡さない（判定と記録を1つのロックで行う）
            let deliver = state.withLock { s -> Bool in
                if s.cancelled { return false }
                s.delivered += 1
                return true
            }
            guard deliver else { return }
            try onPiece(piece)
        }
    }

    func cancelNow() async { state.withLock { $0.cancelNow += 1; $0.cancelled = true } }
}

/// 音声のスレッドの代わり: 別のスレッドで tap を1回呼び、終わったら知らせる（MainActor の閉包を別のスレッドから呼ぶと落ちる）
final class AudioTapRunner: NSObject {
    private let tap: AudioTap
    private let buffer: AVReadOnlyAudioPCMBuffer
    let done = DispatchSemaphore(value: 0)
    init(tap: @escaping AudioTap, buffer: AVReadOnlyAudioPCMBuffer) {
        self.tap = tap
        self.buffer = buffer
    }
    @objc func run() {
        tap(buffer, AVAudioTime(hostTime: 0))
        done.signal()
    }
}

/// 結果を、門の向こうで、決めた値で返す認識の列の偽物（取り消しの後に遅れて届く結果を、試験が作る）
final class GatedResultPort: TranscriptionPort, Sendable {
    let partials = AsyncStream<String> { $0.finish() }
    private let log: SpeechCallLog
    private let gate: TestGate
    private let late: RunEnd
    init(log: SpeechCallLog, gate: TestGate, late: RunEnd) {
        self.log = log
        self.gate = gate
        self.late = late
    }
    func begin() {}
    func append(_ frame: TapFrame) {}
    func endAudio() { log.add("port.endAudio") }
    func cancel() { log.add("port.cancel") }
    func result() async -> RunEnd {
        await gate.wait()
        return late
    }
    var acceptedFrames: Int { 0 }
}

/// 準備の Task を持つ箱（試験が、待っている間に取り消すため）
@MainActor final class PrepareTask {
    var task: Task<SpeechReadiness, Never>?
}

/// 試験の中で、準備ができなかった（試験の失敗として見る）
struct NotReady: Error {}

@MainActor final class SpeechAnalyzerAdapterTests: XCTestCase {
    private let startOrder = ["deactivation.observe", "session.activate", "port.begin", "tap.install", "engine.start"]
    private let stopOrder = ["deactivation.stop", "tap.remove", "engine.stop", "port.endAudio", "session.restore"]
    private let cancelOrder = ["deactivation.stop", "tap.remove", "engine.stop", "port.cancel", "session.restore"]

    /// 音を1つ、音声のスレッドから tap に渡す（tap が返るまで待つ）
    private func feedOneFrame(_ tap: AudioTap?, file: StaticString = #filePath, line: UInt = #line) throws {
        let tap = try XCTUnwrap(tap, file: file, line: line)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1), file: file, line: line)
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160), file: file, line: line)
        pcm.frameLength = 160
        let runner = AudioTapRunner(tap: tap, buffer: AVReadOnlyAudioPCMBuffer(copying: pcm))
        let thread = Thread(target: runner, selector: #selector(AudioTapRunner.run), object: nil)
        thread.qualityOfService = .userInteractive
        thread.start()
        XCTAssertEqual(runner.done.wait(timeout: .now() + 5), .success, "音声のスレッドから tap が5秒以内に返らない", file: file, line: line)
    }

    /// 準備して、券（録音1回分）を受け取る。準備できなければ失敗
    private func readyRecording(_ adapter: SpeechAnalyzerAdapter, file: StaticString = #filePath, line: UInt = #line) async throws -> Recording {
        guard case .ready(let ticket) = await adapter.prepare(), let recording = ticket as? Recording else {
            XCTFail("準備できなかった", file: file, line: line)
            throw NotReady()
        }
        return recording
    }

    /// 始める（録音のための聞き役は空）
    private func start(_ recording: Recording) throws -> any SpeechRecording {
        try recording.start(onEvent: { _ in })
    }

    /// 始めた時に投げた物（期待する型）を確かめる
    private func expectStartFailure(_ recording: Recording, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try start(recording), message, file: file, line: line)
    }

    // MARK: 準備

    func testPrepareIsReadyOnlyWhenSupportedMicGrantedAndModelInstalled() async {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        guard case .ready = await adapter.prepare() else { return XCTFail("使える時は、準備できる") }
        fake.micGranted = false
        guard case .denied = await adapter.prepare() else { return XCTFail("許可されていない時は、拒否") }
        fake.micGranted = true
        fake.status = .missing
        guard case .modelMissing = await adapter.prepare() else { return XCTFail("モデルが無い時は、モデルが無い") }
        fake.status = .unsupported
        guard case .unsupported = await adapter.prepare() else { return XCTFail("使えない端末は、使えない") }
    }

    func testUnsupportedNeverAsksForMicrophone() async {
        let fake = FakeAnalyzerPlatform()
        fake.status = .unsupported
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        guard case .unsupported = await adapter.prepare() else { return XCTFail("使えない端末は、使えない") }
        XCTAssertFalse(fake.log.all.contains("mic"), "使えない端末で、許可を聞いた")
    }

    func testCancelledBeforePrepareAsksNothing() async {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let task = Task { await adapter.prepare() }
        task.cancel()
        guard case .failed(let text) = await task.value else { return XCTFail("取り消した準備は、失敗で返る") }
        XCTAssertEqual(text, "")
        XCTAssertEqual(fake.log.all, [], "取り消した準備が、何かを呼んだ")
    }

    func testCancelledWhileCheckingModelAsksNothingAndMakesNoPort() async {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let holder = PrepareTask()
        fake.duringModelStatus = { holder.task?.cancel() }   // モデルを見ている間に、取り消す
        holder.task = Task { await adapter.prepare() }
        guard case .failed(let text) = await holder.task!.value else { return XCTFail("取り消した準備は、失敗で返る") }
        XCTAssertEqual(text, "")
        XCTAssertEqual(fake.log.all, ["model.status"], "モデルを見た後に、許可・認識器へ進んだ")
    }

    func testCancelledWhileAskingForMicrophoneDoesNotLoadTheModel() async {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let holder = PrepareTask()
        fake.duringMicrophone = { holder.task?.cancel() }   // 許可を待っている間に、取り消す
        holder.task = Task { await adapter.prepare() }
        guard case .failed = await holder.task!.value else { return XCTFail("取り消した準備は、失敗で返る") }
        XCTAssertEqual(fake.log.all, ["model.status", "mic"], "許可の後に、認識器を読んだ")
        XCTAssertTrue(fake.ports.isEmpty)
    }

    func testPrepareModelMissingDoesNotMakePort() async {
        let fake = FakeAnalyzerPlatform()
        fake.status = .missing
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        guard case .modelMissing = await adapter.prepare() else { return XCTFail("モデルが無い時は、モデルが無い") }
        XCTAssertFalse(fake.log.all.contains("port.make"), "モデルが無いのに、認識器を作った")
    }

    func testPrepareFailedCarriesTheReason() async {
        let fake = FakeAnalyzerPlatform()
        fake.failMakePort = SpeechFailure.failed("理由")
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        guard case .failed(let text) = await adapter.prepare() else { return XCTFail("認識器が作れない時は、失敗") }
        XCTAssertEqual(text, "理由")
    }

    func testPrepareNeverTouchesSessionTapOrEngine() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        _ = try await readyRecording(adapter)
        XCTAssertEqual(fake.log.all, ["model.status", "mic", "port.make"], "準備が、録音装置・音声セッション・観測に触った")
    }

    func testCancelledAfterPortWasMadeCancelsThatPortOnly() async {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let holder = PrepareTask()
        fake.duringMakePort = { holder.task?.cancel() }   // 認識器を作っている間に、取り消す
        holder.task = Task { await adapter.prepare() }
        guard case .failed = await holder.task!.value else { return XCTFail("取り消した準備は、失敗で返る") }
        XCTAssertEqual(fake.log.all, ["model.status", "mic", "port.make", "port.cancel"], "作った認識器を止める以外に、何かを呼んだ")
    }

    func testMakePortFailureReportsFailedWithoutTouchingSessionAndRetryWorks() async throws {
        let fake = FakeAnalyzerPlatform()
        fake.failMakePort = FakeSpeechError()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        guard case .failed = await adapter.prepare() else { return XCTFail("認識器が作れない時は、失敗") }
        XCTAssertFalse(fake.log.all.contains { $0.hasPrefix("session.") || $0.hasPrefix("tap.") || $0.hasPrefix("engine.") }, "失敗した準備が、音声の装置に触った")
        fake.failMakePort = nil
        _ = try await readyRecording(adapter)
    }

    // MARK: モデル

    func testInstallModelSucceedsOnlyWhenStatusBecomesInstalled() async throws {
        let fake = FakeAnalyzerPlatform()
        fake.status = .missing
        fake.installResult = .installed
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        try await adapter.installModel()
        XCTAssertEqual(fake.log.all, ["model.install", "model.status"])
    }

    func testInstallModelFailsWhenStatusStaysMissing() async {
        let fake = FakeAnalyzerPlatform()
        fake.status = .missing
        fake.installResult = .missing
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        do {
            try await adapter.installModel()
            XCTFail("入らなかったのに、成功した")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed(""))
        }
    }

    func testInstallModelPassesThroughFailure() async {
        let fake = FakeAnalyzerPlatform()
        fake.failInstall = FakeSpeechError()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        do {
            try await adapter.installModel()
            XCTFail("取り込みの失敗が、届かなかった")
        } catch {
            XCTAssertTrue(error is FakeSpeechError)
        }
    }

    func testModulePickPrefersTranscriberThenDictationThenNone() {
        let cases: [(Bool, Bool, Bool, SpeechModulePick)] = [
            (true, true, true, .transcriber), (true, true, false, .transcriber),
            (true, false, true, .dictation), (true, false, false, .none),
            (false, true, true, .dictation), (false, true, false, .none),
            (false, false, true, .dictation), (false, false, false, .none),
        ]
        for (available, transcriberLocale, dictationLocale, expected) in cases {
            XCTAssertEqual(SpeechModulePick.choose(transcriberAvailable: available, transcriberHasLocale: transcriberLocale,
                                                   dictationHasLocale: dictationLocale), expected,
                           "\(available)・\(transcriberLocale)・\(dictationLocale)")
        }
    }

    // MARK: 始める・止める・取り消す

    func testStartFailureAtSessionCleansUpOnceAndRestarts() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        fake.failSession = true
        let failing = try await readyRecording(adapter)
        fake.log.clear()
        XCTAssertThrowsError(try start(failing)) { XCTAssertEqual($0 as? SpeechFailure, .failed(SpeechAnalyzerAdapter.text(of: FakeSpeechError())), "投げた物が違う（SpeechFailure の文であること）") }
        XCTAssertEqual(fake.log.all, ["deactivation.observe", "session.activate", "deactivation.stop", "tap.remove", "engine.stop", "port.cancel", "session.restore"])
        fake.failSession = false
        let next = try await readyRecording(adapter)
        fake.log.clear()
        _ = try start(next)
        XCTAssertEqual(fake.log.all, startOrder, "片付けの後に、新しい券で始められない")
        next.cancel()
    }

    func testStartFailureAtTapCleansUpOnceAndRestarts() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        fake.failTap = true
        let failing = try await readyRecording(adapter)
        fake.log.clear()
        XCTAssertThrowsError(try start(failing)) { XCTAssertEqual($0 as? SpeechFailure, .failed(SpeechAnalyzerAdapter.text(of: FakeSpeechError())), "投げた物が違う（SpeechFailure の文であること）") }
        XCTAssertEqual(fake.log.all, ["deactivation.observe", "session.activate", "port.begin", "tap.install",
                                      "deactivation.stop", "tap.remove", "engine.stop", "port.cancel", "session.restore"])
        fake.failTap = false
        let next = try await readyRecording(adapter)
        fake.log.clear()
        _ = try start(next)
        XCTAssertEqual(fake.log.all, startOrder, "片付けの後に、新しい券で始められない")
        next.cancel()
    }

    func testStartFailureAtEngineCleansUpOnceAndRestarts() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        fake.failEngine = true
        let failing = try await readyRecording(adapter)
        fake.log.clear()
        XCTAssertThrowsError(try start(failing)) { XCTAssertEqual($0 as? SpeechFailure, .failed(SpeechAnalyzerAdapter.text(of: FakeSpeechError())), "投げた物が違う（SpeechFailure の文であること）") }
        XCTAssertEqual(fake.log.all, ["deactivation.observe", "session.activate", "port.begin", "tap.install", "engine.start",
                                      "deactivation.stop", "tap.remove", "engine.stop", "port.cancel", "session.restore"])
        fake.failEngine = false
        let next = try await readyRecording(adapter)
        fake.log.clear()
        _ = try start(next)
        XCTAssertEqual(fake.log.all, startOrder, "片付けの後に、新しい券で始められない")
        next.cancel()
    }

    /// 実物の登録（アダプタ）: 古い録音の解除は、新しい録音の登録を外さない（前の録音は、新しい録音が取り消す）
    func testReleaseOfOldRecordingDoesNotUnregisterTheNewOneAdapterPath() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let first = try await readyRecording(adapter)
        let firstStarted = try start(first)
        try feedOneFrame(fake.tapBlock)   // 最初の録音にも音が届く
        let second = try await readyRecording(adapter)
        let secondStarted = try start(second)   // 前の録音を取り消して、登録し直す
        firstStarted.cancel()                    // 終わった録音の取り消し。登録されている録音を外してはいけない
        adapter.releaseAudio(AudioLease(platform: fake, port: FakeTranscriptionPort(log: fake.log)))   // 登録されていない持ち分の解除（登録されているのは別の持ち分）
        let third = try await readyRecording(adapter)
        fake.log.clear()
        _ = try start(third)
        XCTAssertEqual(fake.log.all, cancelOrder + startOrder, "新しい録音が登録されていない（古い録音の解除が外した）")
        secondStarted.cancel()
        third.cancel()
    }

    func testMicUnavailableAtTapCleansUpOnceAndRestarts() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        fake.failTap = true
        fake.tapError = SpeechFailure.failed("マイクを使えません")
        let failing = try await readyRecording(adapter)
        fake.log.clear()
        do {
            _ = try start(failing)
            XCTFail("マイクが使えないのに、始まった")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed("マイクを使えません"), "投げた物が違う")
        }
        XCTAssertEqual(fake.log.all, ["deactivation.observe", "session.activate", "port.begin", "tap.install",
                                      "deactivation.stop", "tap.remove", "engine.stop", "port.cancel", "session.restore"])
        fake.failTap = false   // マイクが使えるようになった。次の券は、同じ端末で始められる
        let next = try await readyRecording(adapter)
        fake.log.clear()
        _ = try start(next)
        XCTAssertEqual(fake.log.all, startOrder, "マイクの失敗の後に、新しい券で始められない")
        next.cancel()
    }

    func testInterruptedWhileStartingFailsBeforeNextStep() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        fake.duringActivate = { fake.fireDeactivation() }   // 音声セッションを有効にしている間に、システムが止める
        let recording = try await readyRecording(adapter)
        fake.log.clear()
        do {
            _ = try start(recording)
            XCTFail("中断されたのに、始まった")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed("電話などで音声が止められました"))
        }
        XCTAssertEqual(fake.log.all, ["deactivation.observe", "session.activate", "deactivation.stop", "tap.remove",
                                      "engine.stop", "port.cancel", "session.restore"], "中断の後も、次の段へ進んだ")
    }

    /// 途中の文字は、録音中だけ知らせる。止めた後・取り消した後に届いても、知らせない（V5b）
    func testPartialIsReportedWhileRecordingOnly() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        var events: [SpeechEvent] = []
        let recording = try await readyRecording(adapter)
        let started = try recording.start(onEvent: { events.append($0) })
        fake.port(0).emitPartial("途中")
        let shown = await waitUntil { events.count == 1 }
        XCTAssertTrue(shown, "録音中の途中の文字が、知らせられていない")
        XCTAssertEqual(events, [.partial("途中")])
        try feedOneFrame(fake.tapBlock)
        started.stopAudio()
        fake.port(0).emitPartial("止めた後")
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(events, [.partial("途中")], "止めた後の文字を知らせた")
        let second = try await readyRecording(adapter)
        var secondEvents: [SpeechEvent] = []
        let secondStarted = try second.start(onEvent: { secondEvents.append($0) })
        second.cancel()
        fake.port(1).emitPartial("取り消した後")
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(secondEvents, [], "取り消した後の文字を知らせた")
        withExtendedLifetime(secondStarted) {}   // 確かめの後まで、録音を生かす
    }

    /// 取っ手を録音中に全部手放すと、録音装置を1回片付け、認識器を1回止め、録音は解放される（V5a 指摘4）
    func testDroppingTheLastHandleWhileRecordingCleansUpOnceAndReleasesTheRecording() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        weak var released: Recording?
        var holder: Recording? = try await readyRecording(adapter)
        released = holder
        _ = try holder?.start(onEvent: { _ in })
        fake.log.clear()
        holder = nil   // ログを消した後に、最後の取っ手を手放す
        XCTAssertNil(released, "取っ手を全部手放したのに、録音が残った")
        XCTAssertEqual(fake.log.all, cancelOrder, "片付けが1回分ではない")
        let next = try await readyRecording(adapter)
        fake.log.clear()
        _ = try next.start(onEvent: { _ in })
        XCTAssertEqual(fake.log.all, startOrder, "片付けの後に、新しい券で始められない")
        next.cancel()
    }

    /// 結果を待っている人（result の呼び出し）がいる間は、取っ手を手放しても録音は残り、結果が返る（指摘4）
    func testResultWaitingKeepsTheRecordingAlive() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        weak var released: Recording?
        let waiting: Task<String, Error>
        do {
            let recording = try await readyRecording(adapter)
            released = recording
            _ = try recording.start(onEvent: { _ in })
            waiting = Task { try await recording.result() }
        }
        XCTAssertNotNil(released, "結果を待っているのに、録音が解放された")
        XCTAssertFalse(fake.log.all.contains("tap.remove"), "結果を待っている間に、録音装置を片付けた")
        fake.port(0).finish(.failed("待ちの失敗"))
        do {
            _ = try await valueWithin(waiting)
            XCTFail("失敗の結果が返らなかった")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed("待ちの失敗"))
        }
        XCTAssertNil(released, "結果を返した後も、録音が残っている")
    }

    /// 止めた後に、取っ手を手放しても、結果を待つ人がいれば結果が返る（止めた録音は、待つ人が保つ）（指摘4）
    func testStoppedRecordingReturnsResultToTheWaiterAfterHandlesAreDropped() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let waiting: Task<String, Error>
        do {
            let recording = try await readyRecording(adapter)
            _ = try recording.start(onEvent: { _ in })
            try feedOneFrame(fake.tapBlock)
            recording.stopAudio()
            waiting = Task { try await recording.result() }
        }
        fake.port(0).finish(.finished("本文"))
        let text = try await valueWithin(waiting)
        XCTAssertEqual(text, "本文", "待つ人がいるのに、結果が返らなかった")
    }

    /// 古い持ち分を、新しい持ち分が登録された後に解除しても、装置の記録は増えない。片付けは1回だけ（V5a 指摘1）
    func testReleasingOldLeaseAfterNewClaimAddsNoDeviceCalls() async throws {
        try checkReleasingOldLeaseAfterNewClaimAddsNoDeviceCalls(FakeOwnerRegistry(), FakeAnalyzerPlatform())
    }

    /// 同じ試験を、実物の SpeechAnalyzerAdapter の登録で流す（V4 指摘11）
    func testReleasingOldLeaseAfterNewClaimAddsNoDeviceCallsOnAdapter() async throws {
        let fake = FakeAnalyzerPlatform()
        try checkReleasingOldLeaseAfterNewClaimAddsNoDeviceCalls(SpeechAnalyzerAdapter(platform: fake), fake)
    }

    private func checkReleasingOldLeaseAfterNewClaimAddsNoDeviceCalls(_ registry: any AudioOwnerRegistry, _ fake: FakeAnalyzerPlatform) throws {
        let oldPort = FakeTranscriptionPort(log: fake.log)
        let newPort = FakeTranscriptionPort(log: fake.log)
        let oldLease = AudioLease(platform: fake, port: oldPort)
        let newLease = AudioLease(platform: fake, port: newPort)
        try registry.claimAudio(Recording(platform: fake, port: oldPort, registry: registry), lease: oldLease)
        try registry.claimAudio(Recording(platform: fake, port: newPort, registry: registry), lease: newLease)   // 古い持ち分を片付けてから登録
        fake.log.clear()
        oldLease.release(endAudio: false)   // 古い持ち分を、今頃解除する
        XCTAssertEqual(fake.log.all, [], "古い持ち分の解除が、新しい録音の装置に触った")
        newLease.release(endAudio: false)
        fake.log.clear()
        newLease.release(endAudio: false)   // 2回目は何もしない
        XCTAssertEqual(fake.log.all, [], "同じ持ち分の2回目の解除が、片付けを繰り返した")
    }

    /// 前の録音が消えていても、次の録音が登録される時に、前の持ち分は片付く（録音の有無に関わらず）
    func testOldLeaseIsCleanedUpAtNextClaimEvenWhenOldRecordingIsGone() async throws {
        try checkOldLeaseIsCleanedUpAtNextClaimEvenWhenOldRecordingIsGone(FakeOwnerRegistry(), FakeAnalyzerPlatform())
    }

    /// 同じ試験を、実物の SpeechAnalyzerAdapter の登録で流す。録音が消えた後も、持ち分は登録に残っている（V4 指摘11）
    func testOldLeaseIsCleanedUpAtNextClaimEvenWhenOldRecordingIsGoneOnAdapter() async throws {
        let fake = FakeAnalyzerPlatform()
        try checkOldLeaseIsCleanedUpAtNextClaimEvenWhenOldRecordingIsGone(SpeechAnalyzerAdapter(platform: fake), fake)
    }

    private func checkOldLeaseIsCleanedUpAtNextClaimEvenWhenOldRecordingIsGone(_ registry: any AudioOwnerRegistry, _ fake: FakeAnalyzerPlatform) throws {
        let oldPort = FakeTranscriptionPort(log: fake.log)
        let oldLease = AudioLease(platform: fake, port: oldPort)
        weak var goneRecording: Recording?
        var gone: Recording? = Recording(platform: fake, port: oldPort, registry: registry)
        goneRecording = gone
        try registry.claimAudio(gone!, lease: oldLease)
        fake.log.clear()
        gone = nil   // 前の録音を手放す（持ち分は登録に残っている）
        XCTAssertNil(goneRecording, "前の録音が、まだ残っている（試験が意味を持たない）")
        let newLease = AudioLease(platform: fake, port: FakeTranscriptionPort(log: fake.log))
        try registry.claimAudio(Recording(platform: fake, port: FakeTranscriptionPort(log: fake.log), registry: registry), lease: newLease)
        XCTAssertEqual(fake.log.all, ["tap.remove", "engine.stop", "port.cancel", "session.restore"], "前の持ち分が、次の録音の登録で片付かなかった")
    }

    /// 偽の認識の段は、取り消した後に、作業を始めず・入力を数えず・結果を渡さない（V5a 指摘5）
    func testFakeStepsDoNothingAfterCancel() async throws {
        let steps = FakeAnalyzerSteps(pieces: [VoicePiece(text: "後", start: 0, end: 1, isFinal: true)])
        await steps.cancelNow()
        let delivered = OSAllocatedUnfairLock(initialState: 0)
        do {
            try await steps.readResults { _ in delivered.withLock { $0 += 1 } }
            XCTFail("取り消した後の読み取りが、投げずに終わった")
        } catch is CancellationError {
        }
        XCTAssertEqual(delivered.withLock { $0 }, 0, "取り消した後に、結果を渡した")
        XCTAssertEqual(steps.delivered, 0, "取り消した後の結果を、数えた")
        let inputs = TrackedInputs(base: AsyncStream<Int> { c in c.yield(1); c.finish() }, senderFinished: OSAllocatedUnfairLock(initialState: true), isClosed: { true })
        do {
            try await steps.analyze(inputs)
            XCTFail("取り消した後の解析が、投げずに終わった")
        } catch is CancellationError {
        }
        XCTAssertEqual(steps.analyzeStarted, 0, "取り消した後に、解析が作業を始めた")
        XCTAssertEqual(steps.received, 0, "取り消した後の入力を、数えた")
    }

    /// 取り消しは、偽の登録先から外す（直接見る）。取り消した録音は、登録に残らない（V5a 指摘11）
    func testCancelUnregistersTheRecordingDirectly() async throws {
        let fake = FakeAnalyzerPlatform()
        let registry = FakeOwnerRegistry()
        let recording = Recording(platform: fake, port: FakeTranscriptionPort(log: fake.log), registry: registry)
        let started = try start(recording)
        XCTAssertTrue(registry.current === recording, "始めた録音が、登録されていない")
        started.cancel()
        XCTAssertNil(registry.current, "取り消した録音が、登録に残っている")
        withExtendedLifetime(recording) {}
    }

    /// 開始に失敗した録音は、偽の登録先から外れる（直接見る）。残っていれば、次の録音が取り消してしまう（V5a 指摘11）
    func testStartFailureUnregistersTheRecordingDirectly() async throws {
        let fake = FakeAnalyzerPlatform()
        let registry = FakeOwnerRegistry()
        let recording = Recording(platform: fake, port: FakeTranscriptionPort(log: fake.log), registry: registry)
        fake.failSession = true
        XCTAssertThrowsError(try start(recording), "失敗するはずの開始が、成功した")
        XCTAssertNil(registry.current, "開始に失敗した録音が、登録に残っている")
        withExtendedLifetime(recording) {}
    }

    /// 始めている最中（activate の中）に別の券で始めようとしたら断られ、前の録音は続き、装置の記録は1組だけ（V5a 指摘2）
    func testStartingAnotherTicketWhileStartingIsRefusedAndPreviousContinues() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let first = try await readyRecording(adapter)
        let second = try await readyRecording(adapter)
        var refusal: (any Error)?
        fake.duringActivate = {
            fake.duringActivate = nil
            do { _ = try second.start(onEvent: { _ in }) } catch { refusal = error }
        }
        fake.log.clear()
        let firstStarted = try start(first)
        XCTAssertEqual(refusal.map { SpeechAnalyzerAdapter.text(of: $0) }, "音声認識の準備ができていません", "始めている最中の録音を、断らずに受けた")
        // 断られた録音の認識器だけが止まる（装置の記録は、前の録音の1組だけ）
        XCTAssertEqual(fake.log.all.filter { $0 != "port.cancel" }, startOrder, "断られた録音が装置に触った")
        XCTAssertEqual(fake.log.all.filter { $0 == "port.cancel" }.count, 1, "断られた録音の認識器が止まっていない")
        try feedOneFrame(fake.tapBlock)   // 前の録音はまだ録音中（取り消されていない）
        XCTAssertEqual(fake.port(0).cancelCount, 0, "前の録音が取り消された")
        firstStarted.stopAudio()
        fake.port(0).finish(.finished("本文"))
        let text = try await valueWithin(Task { try await firstStarted.result() })
        XCTAssertEqual(text, "本文")
    }

    /// 片付けの最中（前の持ち分が片付け中）に、ほかの録音が登録を頼んでも断られ、装置にも記録にも触れない（V4 指摘2）
    func testStartWhileOwnerIsCleaningUpIsRefusedAndTouchesNothing() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let first = try await readyRecording(adapter)
        let second = try await readyRecording(adapter)
        let third = try await readyRecording(adapter)
        _ = try start(first)
        var refusal: (any Error)?
        var duringCleanup: [String] = []
        fake.duringRemoveTap = {
            fake.duringRemoveTap = nil
            let before = fake.log.all.count
            do { _ = try third.start(onEvent: { _ in }) } catch { refusal = error }
            duringCleanup = Array(fake.log.all.dropFirst(before))
        }
        _ = try start(second)   // 前の録音（first）を片付けている最中に、third が登録を頼む
        XCTAssertEqual(refusal.map { SpeechAnalyzerAdapter.text(of: $0) }, "音声認識の準備ができていません", "片付け中の持ち分を、断らなかった")
        XCTAssertEqual(duringCleanup.filter { $0 != "port.cancel" }, [], "断られた録音が、装置に触った")
        XCTAssertEqual(fake.port(0).cancelCount, 1, "片付けた前の録音の認識器が、1回止まっていない")
        XCTAssertEqual(fake.port(1).cancelCount, 0, "登録された後の録音が、取り消された")
    }

    /// 断られた券は使い切り。認識器を1回だけ止め、知らせは出さず、後の破棄・2回目の開始は、認識器にも装置にも触らない（V4 指摘3）
    func testRefusedTicketIsSingleUseAndTouchesNothingAfter() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let first = try await readyRecording(adapter)
        let refused = try await readyRecording(adapter)
        var events = 0
        var refusal: (any Error)?
        fake.duringActivate = {
            fake.duringActivate = nil
            do { _ = try refused.start(onEvent: { _ in events += 1 }) } catch { refusal = error }
        }
        _ = try start(first)   // 始めている最中に、もう1つの券が登録を頼む（断られる）
        XCTAssertEqual(refusal.map { SpeechAnalyzerAdapter.text(of: $0) }, "音声認識の準備ができていません", "始めている最中の持ち主を、断らなかった")
        XCTAssertEqual(fake.port(1).cancelCount, 1, "断られた券の認識器が、1回止まっていない")
        XCTAssertEqual(events, 0, "断られた券が、知らせを出した")
        fake.log.clear()
        refused.discard()
        XCTAssertThrowsError(try start(refused), "使い切りの券が、もう一度始まった")
        XCTAssertEqual(fake.port(1).cancelCount, 1, "破棄や2回目の開始が、認識器をもう一度止めた")
        XCTAssertEqual(fake.log.all, [], "使い切りの券が、装置に触った")
        XCTAssertEqual(events, 0, "使い切りの券が、後から知らせを出した")
    }

    /// 登録の途中で取り消されたら、装置は始まらず、片付けは1回。取り消しの結果は取り消しのまま（V4 指摘4）
    func testCancelDuringRegisterStartsNoDeviceAndCleansOnce() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let first = try await readyRecording(adapter)
        let second = try await readyRecording(adapter)
        _ = try start(first)
        fake.log.clear()
        fake.duringRemoveTap = {   // 前の録音を片付けている最中（登録の途中）に、後の録音を取り消す
            fake.duringRemoveTap = nil
            second.cancel()
        }
        XCTAssertThrowsError(try start(second), "登録の途中で取り消された録音が、始まった")
        XCTAssertEqual(fake.log.all.filter { startOrder.contains($0) }, [], "取り消された録音が、装置を始めた")
        XCTAssertEqual(fake.port(1).cancelCount, 1, "取り消された録音の認識器が、1回止まっていない")
    }

    /// 片付けが済んだ録音の持ち分は、登録からも外れ、認識器を手放す（登録の外し方は持ち分の実体で照合する）（V4 指摘6）
    func testCleanedUpRecordingReleasesItsRecognizer() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        weak var weakPort: FakeTranscriptionPort?
        do {
            let rec = try await readyRecording(adapter)
            weakPort = fake.port(0)
            let started = try start(rec)
            started.cancel()
        }
        fake.dropPortReferences()   // 作った認識器を、fake の記録からも外す（残れば、登録された持ち分が持っている）
        // 結果を待つ Task は、認識器が結果を返すと終わり、認識器を手放す。その終わりを状態で待つ（残れば、待ちは時間切れになる）
        let released = await settle { weakPort == nil }
        XCTAssertTrue(released, "片付けの済んだ持ち分が、認識器を手放していない")
    }

    /// 録音の取っ手を全部手放すと、途中の文字を読む Task も止まる（流れを読み続けない）（V5a 指摘10）
    func testDroppingRecordingCancelsItsPartialTask() async throws {
        let fake = FakeAnalyzerPlatform()
        let registry = FakeOwnerRegistry()
        let port = FakeTranscriptionPort(log: fake.log)
        weak var weakRecording: Recording?
        var recording: Recording? = Recording(platform: fake, port: port, registry: registry)
        weakRecording = recording
        _ = try start(recording!)
        fake.log.clear()
        recording = nil   // ログを消した後に、最後の取っ手を手放す
        XCTAssertNil(weakRecording, "録音が、取っ手を手放した後も残っている（試験が意味を持たない）")
        let ended = await waitUntil { port.partialsEnded }
        XCTAssertTrue(ended, "取っ手を手放した録音の、途中の文字の Task が止まっていない")
    }

    /// 止める途中（観測を外した後・tap を外した後）に、外す前に送られた中断が届いても、結果は返り、知らせは0（V5a 指摘3）
    func testDeactivationDuringStopAudioKeepsResultAndReportsNothing() async throws {
        for step in ["観測を外した後", "tap を外した後"] {
            let fake = FakeAnalyzerPlatform()
            let adapter = SpeechAnalyzerAdapter(platform: fake)
            var events: [SpeechEvent] = []
            let started = try await readyRecording(adapter).start(onEvent: { events.append($0) })
            try feedOneFrame(fake.tapBlock)
            if step == "観測を外した後" {
                fake.duringStopObserving = { fake.fireRetiredDeactivation() }
            } else {
                fake.duringRemoveTap = { fake.fireRetiredDeactivation() }
            }
            started.stopAudio()
            fake.port(0).finish(.finished("本文"))
            let text = try await valueWithin(Task { try await started.result() })
            XCTAssertEqual(text, "本文", "\(step): 停止の途中の中断で、結果が取り消された")
            XCTAssertEqual(events, [], "\(step): 停止の途中の中断を知らせた")
        }
    }

    /// 録音中に認識が失敗した時: 片付けは1回・知らせも1回。結果は失敗の文を投げる（V5b）
    func testFailureWhileRecordingCleansUpOnceAndIsReportedOnce() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        var events: [SpeechEvent] = []
        var endWhenReported: RecordingEnd?   // 知らせの時点で、もう終わりが決まっているか（finish → onEvent の順）
        let recording = try await readyRecording(adapter)
        let started = try recording.start(onEvent: { events.append($0); endWhenReported = recording.end })
        fake.log.clear()
        fake.port(0).finish(.failed("認識の失敗"))
        let reported = await waitUntil { events.count == 1 }
        XCTAssertTrue(reported)
        XCTAssertEqual(events, [.failed("認識の失敗")])
        XCTAssertEqual(fake.log.all, cancelOrder, "片付けが1回分ではない")
        XCTAssertEqual(endWhenReported, .failed(.failed("認識の失敗")), "知らせの時点で、終わりが決まっていない（finish の前に知らせた）")
        do {
            _ = try await valueWithin(Task { try await started.result() })
            XCTFail("失敗した録音の結果が返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed("認識の失敗"))
        }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(events.count, 1, "知らせが2回出た")
    }

    /// 止める前に認識が「終わった」と返ったら、失敗として知らせる（文は空）
    func testFinishedBeforeStopIsReportedAsFailure() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        var events: [SpeechEvent] = []
        let started = try await readyRecording(adapter).start(onEvent: { events.append($0) })
        fake.port(0).finish(.finished("途中で終わった"))
        let reported = await waitUntil { events.count == 1 }
        XCTAssertTrue(reported)
        XCTAssertEqual(events, [.failed("")])
        do {
            _ = try await valueWithin(Task { try await started.result() })
            XCTFail("止める前に終わった結果が返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed(""))
        }
    }

    /// 止めた後の失敗は知らせない（結果の待ちが投げる）
    func testFailureAfterStopIsNotReportedButResultThrows() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        var events: [SpeechEvent] = []
        let recording = try await readyRecording(adapter)
        let started = try recording.start(onEvent: { events.append($0) })
        try feedOneFrame(fake.tapBlock)
        started.stopAudio()
        let waiting = Task { try await started.result() }
        fake.port(0).finish(.failed("後の失敗"))
        do {
            _ = try await valueWithin(waiting)
            XCTFail("止めた後の失敗が、結果として返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed("後の失敗"))
        }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(events, [], "止めた後の失敗を知らせた")
    }

    /// 開始の直後に認識が失敗しても、片付けは1回で、次の券で始められる（V5b）
    func testRecognitionFailureRightAfterStartCleansUpOnceAndRestarts() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        var events: [SpeechEvent] = []
        let first = try await readyRecording(adapter)
        let started = try first.start(onEvent: { events.append($0) })
        fake.log.clear()
        fake.port(0).finish(.failed("直後の失敗"))
        let reported = await waitUntil { events.count == 1 }
        XCTAssertTrue(reported)
        XCTAssertEqual(events, [.failed("直後の失敗")])
        XCTAssertEqual(fake.log.all, cancelOrder, "片付けが1回分ではない")
        withExtendedLifetime(started) {}   // 知らせと片付けを確かめた後まで、録音を生かす
        let next = try await readyRecording(adapter)
        fake.log.clear()
        _ = try next.start(onEvent: { _ in })
        XCTAssertEqual(fake.log.all, startOrder, "失敗の後に、新しい券で始められない")
        next.cancel()
    }

    /// 録音中に、認識の段が NSError を投げたら、その文を知らせる（本物の TranscriptionRun と偽の段）
    func testOSErrorTextReachesTheEvent() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        var events: [SpeechEvent] = []
        let error = NSError(domain: "AnalyzerTest", code: 9, userInfo: [NSLocalizedDescriptionKey: "認識エラー"])
        let steps = FakeAnalyzerSteps(slowFailure: error)
        let recording = Recording(platform: fake, port: TranscriptionRun(steps: steps), registry: adapter)
        let started = try recording.start(onEvent: { events.append($0) })
        try feedOneFrame(fake.tapBlock)   // 音が1つ届いてから、段が失敗する
        let reported = await waitUntil { events.count == 1 }
        XCTAssertTrue(reported)
        XCTAssertEqual(events, [.failed("認識エラー")])
        withExtendedLifetime(started) {}   // 知らせを確かめた後まで、録音を生かす
    }

    /// 始めている最中の段（観測の登録・音声セッション・tap・エンジン）で、システムが止めた時: その段で止まり、片付けは1回
    func testDeactivationAtEachStartingStageStopsThereAndCleansUpOnce() async throws {
        let stages: [(String, [String], (FakeAnalyzerPlatform, @escaping () -> Void) -> Void)] = [
            ("observe", ["deactivation.observe"], { f, act in f.duringObserve = act }),
            ("activate", ["deactivation.observe", "session.activate"], { f, act in f.duringActivate = act }),
            ("tap", ["deactivation.observe", "session.activate", "port.begin", "tap.install"], { f, act in f.duringTap = act }),
            ("engine", ["deactivation.observe", "session.activate", "port.begin", "tap.install", "engine.start"], { f, act in f.duringEngine = act }),
        ]
        for (name, reached, hook) in stages {
            let fake = FakeAnalyzerPlatform()
            let adapter = SpeechAnalyzerAdapter(platform: fake)
            let recording = try await readyRecording(adapter)
            hook(fake) { fake.fireDeactivation() }
            fake.log.clear()
            do {
                _ = try recording.start(onEvent: { _ in })
                XCTFail("\(name): 中断の後も始まった")
            } catch {
                XCTAssertEqual(error as? SpeechFailure, .failed("電話などで音声が止められました"), "\(name): 投げた文")
            }
            XCTAssertEqual(fake.log.all, reached + cancelOrder, "\(name): 段の後に、始める操作が残っている、または片付けが1回ではない")
            hook(fake) {}   // 次の券では、中断を起こさない
            let next = try await readyRecording(adapter)
            fake.log.clear()
            _ = try next.start(onEvent: { _ in })
            XCTAssertEqual(fake.log.all, startOrder, "\(name): 片付けの後に、新しい券で始められない")
            next.cancel()
        }
    }

    /// 始めている最中の段で取り消しが来たら、その段で止まり、片付けは1回（終わりは .cancelled、投げる文は空）
    func testCancelAtEachStartingStageStopsThereWithoutLaterStartWork() async throws {
        let stages: [(String, [String], (FakeAnalyzerPlatform, @escaping () -> Void) -> Void)] = [
            ("observe", ["deactivation.observe"], { f, act in f.duringObserve = act }),
            ("activate", ["deactivation.observe", "session.activate"], { f, act in f.duringActivate = act }),
            ("tap", ["deactivation.observe", "session.activate", "port.begin", "tap.install"], { f, act in f.duringTap = act }),
            ("engine", ["deactivation.observe", "session.activate", "port.begin", "tap.install", "engine.start"], { f, act in f.duringEngine = act }),
        ]
        for (name, reached, hook) in stages {
            let fake = FakeAnalyzerPlatform()
            let adapter = SpeechAnalyzerAdapter(platform: fake)
            let recording = try await readyRecording(adapter)
            var recordingRef: Recording? = recording
            hook(fake) { recordingRef?.cancel() }
            fake.log.clear()
            do {
                _ = try recording.start(onEvent: { _ in })
                XCTFail("\(name): 取り消しの後も始まった")
            } catch {
                XCTAssertEqual(error as? SpeechFailure, .failed(""), "\(name): 投げた文")
            }
            XCTAssertEqual(fake.log.all, reached + cancelOrder, "\(name): 取り消しの後に、始める操作が残っている、または片付けが1回ではない")
            hook(fake) {}
            let next = try await readyRecording(adapter)
            fake.log.clear()
            _ = try next.start(onEvent: { _ in })
            XCTAssertEqual(fake.log.all, startOrder, "\(name): 取り消しの後に、新しい券で始められない")
            next.cancel()
            recordingRef = nil
        }
    }

    /// 録音中にシステムが止めたら、片付けは1回・知らせは .interrupted の1回。後から来た止めは何もしない（V5b）
    func testSystemDeactivationWhileRecordingCleansUpOnceAndReportsInterruptedOnce() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        var events: [SpeechEvent] = []
        let recording = try await readyRecording(adapter)
        let started = try recording.start(onEvent: { events.append($0) })
        fake.log.clear()
        fake.fireDeactivation()
        fake.fireDeactivation()
        XCTAssertEqual(events, [.interrupted])
        XCTAssertEqual(fake.log.all, cancelOrder, "片付けが1回分ではない")
        do {
            _ = try await valueWithin(Task { try await started.result() })
            XCTFail("中断された録音の結果が返った")
        } catch {
            XCTAssertNotNil(error as? SpeechFailure)
        }
    }

    /// 音が1つ届いた後に、エンジンだけが止まる: 文字は出さず、中断の知らせが1回・片付けは1組。遅れて来た結果は採らない
    func testEngineStopAfterAFrameIsInterruptedAndNotASuccess() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        var events: [SpeechEvent] = []
        let recording = try await readyRecording(adapter)
        let started = try recording.start(onEvent: { events.append($0) })
        try feedOneFrame(fake.tapBlock)
        fake.log.clear()
        fake.engineStoppedBySystem()
        fake.port(0).finish(.finished("途中の文字"))   // 止まった後に結果が来ても、成功として採らない
        XCTAssertEqual(events, [.interrupted], "中断の知らせは1回")
        XCTAssertEqual(fake.log.all, cancelOrder, "片付けが1組ではない")
        do {
            _ = try await valueWithin(Task { try await started.result() })
            XCTFail("エンジンが止まった録音の結果が成功で返った")
        } catch {
            XCTAssertNotNil(error as? SpeechFailure)
        }
    }

    /// エンジンが止まった後に、止めるボタンが来ても、中断の知らせは1回・片付けは1組。その後の遅れた知らせは何もしない
    func testStopButtonAfterEngineStopEndsWithTheInterruptedTextAndNoNotice() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        var events: [SpeechEvent] = []
        let recording = try await readyRecording(adapter)
        let started = try recording.start(onEvent: { events.append($0) })
        try feedOneFrame(fake.tapBlock)
        fake.engineRunning = false   // 止まったが、観測の知らせは、まだ届いていない
        fake.log.clear()
        started.stopAudio()
        // 止めるボタンの知らせは出さない（VoiceModel は、止めた後の知らせを捨てる）。中断の文は、結果の文として1回だけ届く
        XCTAssertEqual(events, [], "止めるボタンが、知らせを出した（結果の文だけで届けるはず）")
        XCTAssertEqual(fake.log.all, cancelOrder, "片付けが1組ではない")
        fake.engineStoppedBySystem()   // 遅れた知らせ（観測は外れているので、何もしない）
        XCTAssertEqual(events, [], "遅れた知らせで、知らせが出た")
        XCTAssertEqual(fake.log.all, cancelOrder, "遅れた知らせで、片付けを繰り返した")
        do {
            _ = try await valueWithin(Task { try await started.result() })
            XCTFail("エンジンが止まった録音の結果が成功で返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed(Recording.interruptedText), "中断の文ではない")
        }
    }

    /// 止めた後にシステムが止めても、片付け直さず、知らせず、結果も取り消さない（V5b）
    func testDeactivationAfterStopAudioIsNotReported() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        var events: [SpeechEvent] = []
        let recording = try await readyRecording(adapter)
        let started = try recording.start(onEvent: { events.append($0) })
        try feedOneFrame(fake.tapBlock)
        started.stopAudio()
        fake.log.clear()
        fake.fireDeactivation()   // 止めた後は、観測が外れているので届かない
        XCTAssertEqual(fake.log.all, [], "止めた後の中断で、片付けを繰り返した")
        fake.port(0).finish(.finished("本文"))
        let text = try await valueWithin(Task { try await started.result() })
        XCTAssertEqual(text, "本文")
        XCTAssertEqual(events, [], "止めた後の中断を知らせた")
    }

    /// 止めた後に、システムが止めても、知らせない・片付け直さない。結果は届いたものを返す（V5b）
    func testSavedHandlerCalledAfterStopAudioKeepsTheResult() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        var events: [SpeechEvent] = []
        // 本物の認識の列（TranscriptionRun）に、偽の段を入れる
        let run = TranscriptionRun(steps: FakeAnalyzerSteps(pieces: [VoicePiece(text: "本文", start: 0, end: 1, isFinal: true)]))
        let recording = Recording(platform: fake, port: run, registry: adapter)
        let started = try recording.start(onEvent: { events.append($0) })
        try feedOneFrame(fake.tapBlock)
        started.stopAudio()
        fake.log.clear()
        fake.fireRetiredDeactivation()   // 外す前に送られた知らせが、止めた後に届く
        XCTAssertEqual(fake.log.all, [], "止めた後の中断で、片付けを繰り返した")
        let text = try await valueWithin(Task { try await started.result() })
        XCTAssertEqual(text, "本文", "止めた後の中断で、結果が取り消された")
        XCTAssertEqual(events, [], "止めた後の中断を知らせた")
    }

    /// 失敗の後に、保存していた中断の閉包が遅れて届いても、知らせは失敗の1回だけ。結果と片付けの記録は全体で1組（V5a 指摘7）
    func testFailureThenDeactivationReportsOnlyFailure() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        var events: [SpeechEvent] = []
        let started = try await readyRecording(adapter).start(onEvent: { events.append($0) })
        fake.log.clear()
        fake.port(0).finish(.failed("先の失敗"))
        do {
            _ = try await valueWithin(Task { try await started.result() })
            XCTFail("失敗した録音が、成功になった")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed("先の失敗"))
        }
        fake.fireRetiredDeactivation()   // 観測を外した後に、保存していた閉包が届く
        XCTAssertEqual(events, [.failed("先の失敗")], "失敗の後の中断を、知らせた")
        XCTAssertEqual(fake.log.all, cancelOrder, "片付けの記録が、1組になっていない")
        withExtendedLifetime(started) {}   // 確かめの後まで、取っ手を持ち続ける（手放すと、録音は片付く）
    }

    /// システムの中断が先に来ていれば、遅れて届いた認識の失敗は知らせない。結果も片付けの記録も1組（V5b・V5a 指摘7）
    func testDeactivationThenLateFailureReportsOnlyInterrupted() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let gate = TestGate()
        let port = GatedResultPort(log: fake.log, gate: gate, late: .failed("後の失敗"))
        var events: [SpeechEvent] = []
        let recording = Recording(platform: fake, port: port, registry: adapter)
        _ = try recording.start(onEvent: { events.append($0) })
        fake.log.clear()
        fake.fireDeactivation()
        XCTAssertEqual(events, [.interrupted])
        gate.open()   // 後の失敗を、門の向こうから遅れて返す
        do {
            _ = try await valueWithin(Task { try await recording.result() })
            XCTFail("中断された録音が、成功になった")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed(""), "中断の後の結果が、中断と違う文になった")
        }
        XCTAssertEqual(events, [.interrupted], "中断の後の失敗を、知らせた")
        XCTAssertEqual(fake.log.all, cancelOrder, "片付けの記録が、1組になっていない")
    }

    /// 失敗が届いて待っている間に、システムの中断が先に処理されたら、中断の1回だけ（同じ場の順番を試す）（V5b）
    func testFailureQueuedButDeactivationHandledFirstReportsOnlyInterrupted() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        var events: [SpeechEvent] = []
        let started = try await readyRecording(adapter).start(onEvent: { events.append($0) })
        fake.log.clear()
        fake.port(0).finish(.failed("待ちの失敗"))   // 失敗は届いたが、まだ処理していない
        fake.fireDeactivation()                        // 先に中断を処理する
        do {
            _ = try await valueWithin(Task { try await started.result() })
            XCTFail("中断された録音が、成功になった")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed(""), "中断の後の結果が、中断と違う文になった")
        }
        XCTAssertEqual(events, [.interrupted], "中断の1回だけを知らせていない")
        XCTAssertEqual(fake.log.all, cancelOrder, "片付けの記録が、1組になっていない")
        withExtendedLifetime(started) {}   // 確かめの後まで、取っ手を持ち続ける（手放すと、録音は片付く）
    }

    /// 片付けは、観測を外してから、音声セッションを戻す（この順）（V5b）
    func testObservationIsRemovedBeforeSessionIsRestored() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let recording = try await readyRecording(adapter)
        let started = try recording.start(onEvent: { _ in })
        try feedOneFrame(fake.tapBlock)
        fake.log.clear()
        started.stopAudio()
        let order = fake.log.all
        let observe = order.firstIndex(of: "deactivation.stop")
        let restore = order.firstIndex(of: "session.restore")
        XCTAssertNotNil(observe)
        XCTAssertNotNil(restore)
        if let observe, let restore { XCTAssertLessThan(observe, restore, "観測を外す前に、音声セッションを戻した") }
        fake.port(0).finish(.finished("完了"))
        _ = try await valueWithin(Task { try await started.result() })
    }

    /// 録音ごとに観測は1つ。前の録音の観測は、取り消した時に外れている（V5b）
    func testEachRecordingHasItsOwnObservation() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        var firstEvents: [SpeechEvent] = []
        var secondEvents: [SpeechEvent] = []
        XCTAssertEqual(fake.observationCount, 0)
        let first = try await readyRecording(adapter).start(onEvent: { firstEvents.append($0) })
        XCTAssertEqual(fake.observationCount, 1, "始めたら観測が1つ増えていない")
        first.cancel()
        XCTAssertEqual(fake.observationCount, 0, "取り消したのに観測が残っている")
        let second = try await readyRecording(adapter).start(onEvent: { secondEvents.append($0) })
        XCTAssertEqual(fake.observationCount, 1, "2つ目を始めたら観測が1つ")
        fake.fireDeactivation()
        let reported = await waitUntil { secondEvents.count == 1 }
        XCTAssertTrue(reported)
        XCTAssertEqual(secondEvents, [.interrupted], "今の録音が中断を受けていない")
        XCTAssertEqual(firstEvents, [], "取り消した前の録音が、知らせを受けた")
        second.cancel()
        XCTAssertEqual(fake.observationCount, 0, "終わったのに観測が残っている")
    }

    /// 外した前の録音の観測が、遅れて届いても、今の録音には何もしない（V5b）
    func testOldRecordingsHandlerDoesNothing() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        var secondEvents: [SpeechEvent] = []
        let first = try await readyRecording(adapter).start(onEvent: { _ in })
        first.cancel()
        let second = try await readyRecording(adapter).start(onEvent: { secondEvents.append($0) })
        fake.log.clear()
        fake.fireRetiredDeactivation()   // 前の録音の、外した後の知らせ
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(fake.log.all, [], "前の録音の知らせが、片付けを起こした")
        XCTAssertEqual(secondEvents, [], "前の録音の知らせが、今の録音に効いた")
        withExtendedLifetime(first) {}   // 前の録音を、知らせを受けるまで生かす（先に解放されると、試験が何も見ない）
        second.cancel()
    }

    /// 共通の入口に届いた遅い知らせは、今の録音を終わらせる（取り消し済みの前の録音ではない）（V5b）
    func testLateSystemNoticeOnTheSharedEntranceEndsTheCurrentRecording() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        var events: [SpeechEvent] = []
        let first = try await readyRecording(adapter).start(onEvent: { _ in })
        first.cancel()
        let second = try await readyRecording(adapter).start(onEvent: { events.append($0) })
        fake.fireDeactivation()   // 共通の入口に、遅れて届いた知らせ
        let reported = await waitUntil { events.count == 1 }
        XCTAssertTrue(reported)
        XCTAssertEqual(events, [.interrupted])
        withExtendedLifetime(second) {}   // 確かめの後まで、録音を生かす
    }

    func testCancelCleansUpInTheSameOrderAsStop() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let recording = try await readyRecording(adapter)
        _ = try start(recording)
        fake.log.clear()
        recording.cancel()
        XCTAssertEqual(fake.log.all, cancelOrder)
    }

    func testStartWhileRecordingCleansTheOldRecordingFirst() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let older = try start(try await readyRecording(adapter))
        let next = try await readyRecording(adapter)
        fake.log.clear()
        _ = try start(next)
        XCTAssertEqual(fake.log.all, cancelOrder + startOrder, "前の録音の片付けが、新しい録音の前に1回ずつ行われていない")
        next.cancel()
        _ = older   // 前の録音は、新しい録音の前に止めるまで、取っ手を持つ
    }

    func testStartingWhileAnotherIsRecordingCancelsItFirst() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let first = try await readyRecording(adapter)
        let firstStarted = try start(first)
        let second = try await readyRecording(adapter)
        fake.log.clear()
        _ = try start(second)
        XCTAssertEqual(fake.port(0).cancelCount, 1, "録音中の前の録音が、取り消されていない")
        XCTAssertEqual(fake.log.all, cancelOrder + startOrder)
        do {
            _ = try await firstStarted.result()
            XCTFail("取り消された前の録音が、結果を返した")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed(""))
        }
        second.cancel()
    }

    func testActiveIsRegisteredOnlyWhileHoldingAudio() async throws {
        let fake = FakeAnalyzerPlatform()
        let registry = FakeOwnerRegistry()
        let first = Recording(platform: fake, port: FakeTranscriptionPort(log: fake.log), registry: registry)
        let firstStarted = try start(first)
        XCTAssertTrue(registry.current === first, "始めた録音が、持ち主として登録されていない")
        try feedOneFrame(fake.tapBlock)   // 音を受けてから止める（音が無いと、録音は .noAudio で終わる）
        firstStarted.stopAudio()   // 録音装置を手放した後は、登録から外れている
        XCTAssertNil(registry.current, "録音装置を手放したのに、登録に残っている")
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let second = try await readyRecording(adapter)
        fake.log.clear()
        _ = try start(second)
        XCTAssertEqual(fake.log.all, startOrder, "手放した録音を、新しい録音が取り消した")
        second.cancel()
        firstStarted.cancel()
    }

    func testActiveIsRegisteredOnlyWhileHoldingAudioAdapterPath() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let first = try await readyRecording(adapter)
        let firstStarted = try start(first)
        try feedOneFrame(fake.tapBlock)
        firstStarted.stopAudio()   // 録音装置を手放した後は、登録から外れている
        let second = try await readyRecording(adapter)
        fake.log.clear()
        _ = try start(second)
        XCTAssertEqual(fake.log.all, startOrder, "手放した録音を、新しい録音が取り消した")
        second.cancel()

        fake.failSession = true
        let failing = try await readyRecording(adapter)
        expectStartFailure(failing, "失敗するはずの開始が、成功した")
        fake.failSession = false
        let third = try await readyRecording(adapter)
        fake.log.clear()
        _ = try start(third)
        XCTAssertEqual(fake.log.all, startOrder, "開始に失敗した録音が、登録に残っていた")
        third.cancel()
    }

    func testReleaseOfOldRecordingDoesNotUnregisterTheNewOne() async throws {
        let fake = FakeAnalyzerPlatform()
        let registry = FakeOwnerRegistry()
        let firstPort = FakeTranscriptionPort(log: fake.log)
        let first = Recording(platform: fake, port: firstPort, registry: registry)
        let firstStarted = try start(first)
        try feedOneFrame(fake.tapBlock)   // 最初の録音にも音が届く（届かないと .noAudio で終わり、試験の形が変わる）
        XCTAssertEqual(firstPort.acceptedFrames, 1)
        let second = Recording(platform: fake, port: FakeTranscriptionPort(log: fake.log), registry: registry)
        _ = try start(second)                    // 前の録音を取り消して、登録し直す
        XCTAssertTrue(registry.current === second, "新しい録音が持ち主になっていない")
        XCTAssertEqual(firstPort.cancelCount, 1, "前の録音が取り消されていない")
        firstStarted.cancel()                    // 終わった録音の取り消し。登録されている録音を外してはいけない
        registry.releaseAudio(AudioLease(platform: fake, port: FakeTranscriptionPort(log: fake.log)))   // 登録されていない持ち分の解除（登録されているのは別の持ち分）
        XCTAssertTrue(registry.current === second, "古い録音の解除が、新しい録音を外した")
        second.cancel()
    }

    func testCancelAfterStopFinishedDoesNothing() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let recording = try await readyRecording(adapter)
        let started = try start(recording)
        try feedOneFrame(fake.tapBlock)
        started.stopAudio()
        fake.port(0).finish(.finished("済み"))
        let text = try await valueWithin(Task { try await started.result() })
        XCTAssertEqual(text, "済み")
        fake.log.clear()
        started.cancel()
        XCTAssertEqual(fake.log.all, [], "結果を受け取り終えた録音に、取り消しが触った")
    }

    func testSecondCancelDoesNotCancelTheStoppedRecordingAgain() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let recording = try await readyRecording(adapter)
        let started = try start(recording)
        try feedOneFrame(fake.tapBlock)
        started.stopAudio()
        started.cancel()
        do {
            _ = try await valueWithin(Task { try await started.result() })
            XCTFail("取り消された待ちが返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed(""))
        }
        fake.log.clear()
        started.cancel()
        XCTAssertEqual(fake.log.all, [], "取り消し済みの録音を、もう一度取り消した")
    }

    func testStopAudioCleansUpSynchronously() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let recording = try await readyRecording(adapter)
        let started = try start(recording)
        try feedOneFrame(fake.tapBlock)
        fake.log.clear()
        started.stopAudio()
        XCTAssertEqual(fake.log.all, stopOrder, "stopAudio が返った時点で、片付けがそろっていない")
        fake.port(0).finish(.finished("後で"))
        _ = try await valueWithin(Task { try await started.result() })
        XCTAssertEqual(fake.log.all, stopOrder, "結果を待った後に、片付けを繰り返した")
    }

    func testResultReturnsTheConfirmedTextOfTheRun() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let started = try start(try await readyRecording(adapter))
        try feedOneFrame(fake.tapBlock)
        started.stopAudio()
        let waiting = Task { try await started.result() }
        fake.port(0).finish(.finished("確定した文"))
        let got = try await valueWithin(waiting)
        XCTAssertEqual(got, "確定した文")
    }

    func testStopWithNoBufferThrowsNoAudio() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let started = try start(try await readyRecording(adapter))
        started.stopAudio()   // 1つも音を受けていない
        do {
            _ = try await valueWithin(Task { try await started.result() })
            XCTFail("音が無いのに、結果が返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .noAudio)
        }
    }

    func testRecognitionErrorThrowsFailedWithItsText() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let started = try start(try await readyRecording(adapter))
        try feedOneFrame(fake.tapBlock)
        started.stopAudio()
        let waiting = Task { try await started.result() }
        fake.port(0).finish(.failed("認識エラー"))
        do {
            _ = try await valueWithin(waiting)
            XCTFail("認識の失敗が、結果として返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed("認識エラー"))
        }
    }

    func testEmptyFinalResultReturnsEmptyText() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let started = try start(try await readyRecording(adapter))
        try feedOneFrame(fake.tapBlock)
        started.stopAudio()
        let waiting = Task { try await started.result() }
        fake.port(0).finish(.finished(""))
        let got = try await valueWithin(waiting)
        XCTAssertEqual(got, "")
    }

    func testFailedRunAfterStopThrowsItsText() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let started = try start(try await readyRecording(adapter))
        try feedOneFrame(fake.tapBlock)
        started.stopAudio()
        let waiting = Task { try await started.result() }
        fake.port(0).finish(.failed("途中で失敗"))
        do {
            _ = try await valueWithin(waiting)
            XCTFail("失敗が結果として返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed("途中で失敗"))
        }
    }

    func testCancelWhileStopIsWaitingEndsTheWait() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let started = try start(try await readyRecording(adapter))
        try feedOneFrame(fake.tapBlock)
        fake.log.clear()
        started.stopAudio()
        let waiting = Task { try await started.result() }
        let waitingBegan = await waitUntil { fake.port(0).resultCalls == 1 }
        XCTAssertTrue(waitingBegan, "結果の待ちが始まっていない")
        started.cancel()
        // 止めた後の片付け（入力の終わり）と、待ちの取り消しの記録が、この順で1組だけ
        XCTAssertEqual(fake.log.all, stopOrder + ["port.cancel"], "止めた後の結果待ちの取り消しの記録が違う")
        do {
            _ = try await valueWithin(waiting)
            XCTFail("取り消された待ちが返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed(""))
        }
    }

    func testOldStopDoesNotTouchANewRecording() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let oldStarted = try start(try await readyRecording(adapter))
        try feedOneFrame(fake.tapBlock)
        oldStarted.stopAudio()
        let oldResult = Task { try await oldStarted.result() }
        let oldWaiting = await waitUntil { fake.port(0).resultCalls == 1 }
        XCTAssertTrue(oldWaiting, "古い録音の結果の待ちが始まっていない")
        let newRecording = try await readyRecording(adapter)
        fake.log.clear()
        let newStarted = try start(newRecording)
        XCTAssertEqual(fake.log.all, startOrder, "新しい録音の開始に、古い録音の片付けが混ざった")
        try feedOneFrame(fake.tapBlock)
        XCTAssertEqual(fake.port(1).acceptedFrames, 1, "新しい録音に、音が1つ届いていない")
        fake.port(0).finish(.finished("古い結果"))
        let got = try await valueWithin(oldResult)
        XCTAssertEqual(got, "古い結果", "古い録音が、ふつうの結果を返さなかった")
        XCTAssertEqual(fake.log.all, startOrder, "古い録音の結果が、新しい録音に触った")
        XCTAssertEqual(fake.port(1).acceptedFrames, 1)
        newStarted.cancel()
    }

    func testTapCalledFromAnotherThreadDoesNotCrashAndCountsTheBuffer() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let steps = FakeAnalyzerSteps(pieces: [VoicePiece(text: "音", start: 0, end: 1, isFinal: true)])
        let run = TranscriptionRun(steps: steps)
        let recording = Recording(platform: fake, port: run, registry: adapter)
        let started = try start(recording)
        try feedOneFrame(fake.tapBlock)   // 音声のスレッドから tap が呼ばれ、本物の認識の列に積まれる
        XCTAssertEqual(run.acceptedFrames, 1)
        started.stopAudio()
        let text = try await valueWithin(Task { try await started.result() })
        XCTAssertEqual(text, "音", "止めた後に、文字が返らなかった")
    }

    // MARK: 券（使わない・1回だけ）

    func testDiscardedUnusedTicketTouchesNoAudioDevice() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let recording = try await readyRecording(adapter)
        fake.log.clear()
        recording.discard()
        XCTAssertEqual(fake.log.all, ["port.cancel"], "使わない券が、録音装置・観測・音声セッションに触った")
    }

    func testTicketStartsOnce() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let recording = try await readyRecording(adapter)
        _ = try start(recording)
        XCTAssertThrowsError(try start(recording), "2回目の開始が通った") { error in
            XCTAssertEqual(error as? SpeechFailure, .failed("音声認識の準備ができていません"))
        }
        recording.cancel()
    }

    func testDiscardedTicketStopsItsRecognizerAndCannotStart() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let steps = FakeAnalyzerSteps()
        let recording = Recording(platform: fake, port: TranscriptionRun(steps: steps), registry: adapter)
        recording.discard()
        let stopped = await waitUntil { steps.cancelCount == 1 }
        XCTAssertTrue(stopped, "捨てた券の認識器が止まっていない")
        expectStartFailure(recording, "捨てた券が、始まった")
        XCTAssertEqual(steps.cancelCount, 1, "認識器が2回止められた")
    }

    func testTwoTicketsAreIndependent() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let first = try await readyRecording(adapter)
        let second = try await readyRecording(adapter)
        let started = try start(first)
        second.discard()   // 使わない方の券を捨てる。始めた方には触らない
        XCTAssertEqual(fake.port(1).cancelCount, 1)
        XCTAssertEqual(fake.port(0).cancelCount, 0, "捨てた券が、始めた録音を止めた")
        try feedOneFrame(fake.tapBlock)
        started.stopAudio()
        XCTAssertEqual(fake.port(0).endAudioCount, 1, "始めた録音が、止められていない")
    }

    // MARK: 認識の段（本物の TranscriptionRun に偽の段を入れた組み合わせ）

    /// 本物の認識の列を包み、result() が返った（認識が決まった）印を、MainActor の外で付ける。採る（Recording の待ち）は、その後に MainActor で行う
    final class MarkedPort: TranscriptionPort, Sendable {
        let run: TranscriptionRun<FakeAnalyzerSteps>
        /// 実際に決まった結果（試験が、採る前に成功を確かめるため）
        let recorded = OSAllocatedUnfairLock<RunEnd?>(initialState: nil)
        /// 結果を返す直前で止まる門（試験が、門を開けるまで採らせない）
        let gate: TestGate?
        let returned = OSAllocatedUnfairLock(initialState: false)
        init(run: TranscriptionRun<FakeAnalyzerSteps>, gate: TestGate? = nil) {
            self.run = run
            self.gate = gate
        }
        var partials: AsyncStream<String> { run.partials }
        func begin() { run.begin() }
        func append(_ frame: TapFrame) { run.append(frame) }
        func endAudio() { run.endAudio() }
        func cancel() { run.cancel() }
        func result() async -> RunEnd {
            let end = await run.result()
            recorded.withLock { $0 = end }
            returned.withLock { $0 = true }   // 認識は決まった。まだ MainActor は採っていない
            await gate?.wait()                // 門を開けるまで、結果を返さない（採るのは、門の後）
            return end
        }
        var acceptedFrames: Int { run.acceptedFrames }
    }

    /// 採る前の取り消し: 本物の run が成功を決めた後、MainActor が採る前に取り消すと、取り消しが勝つ（門で、採る前を固定する）
    func testRunFinishedThenCancelBeforeAdoptionIsCancelled() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let gate = TestGate()
        let port = MarkedPort(run: TranscriptionRun(steps: FakeAnalyzerSteps(pieces: [VoicePiece(text: "確定", start: 0, end: 1, isFinal: true)])), gate: gate)
        let started = try start(Recording(platform: fake, port: port, registry: adapter))
        try feedOneFrame(fake.tapBlock)
        started.stopAudio()
        let decided = await waitUntil { port.returned.withLock { $0 } }
        XCTAssertTrue(decided, "認識が決まらなかった")
        XCTAssertEqual(port.recorded.withLock { $0 }, .finished("確定"), "認識の本当の結果が、成功ではなかった（この試験の前提が崩れた）")
        started.cancel()   // 採る前に取り消す（門の向こうで、まだ採られていない）
        gate.open()
        do {
            _ = try await valueWithin(Task { try await started.result() })
            XCTFail("取り消した後に、成功が採られた")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed(""))
        }
    }

    /// 採った後の取り消しは、結果を変えない（本物の run・偽の段）
    func testRunFinishedAdoptedThenCancelStaysSucceeded() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let run = TranscriptionRun(steps: FakeAnalyzerSteps(pieces: [VoicePiece(text: "採った", start: 0, end: 1, isFinal: true)]))
        let started = try start(Recording(platform: fake, port: run, registry: adapter))
        try feedOneFrame(fake.tapBlock)
        started.stopAudio()
        let adopted = try await valueWithin(Task { try await started.result() })
        XCTAssertEqual(adopted, "採った")
        started.cancel()
        let afterCancel = try await valueWithin(Task { try await started.result() })
        XCTAssertEqual(afterCancel, "採った", "採った後の取り消しで、結果が変わった")
    }

    /// 取り消しが先（cancel() の後に、認識の段が失敗を投げる）でも、片付けの記録は1回分、cancelNow は1回、result() は投げる
    func testCancelBeforeFailureCleansUpOnce() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let steps = FakeAnalyzerSteps(slowFailure: SpeechFailure.failed("認識の失敗"))
        let recording = Recording(platform: fake, port: TranscriptionRun(steps: steps), registry: adapter)
        let started = try start(recording)
        let readerEntered = await waitUntil { steps.readEntered == 1 }
        XCTAssertTrue(readerEntered, "読み役が、まだ入っていない")
        fake.log.clear()
        started.cancel()   // 失敗より先に取り消す。段は、取り消された後に失敗を投げる
        let stopped = await waitUntil { steps.cancelCount == 1 }
        XCTAssertTrue(stopped, "取り消しが、認識器を止めていない")
        do {
            _ = try await valueWithin(Task { try await started.result() })
            XCTFail("取り消された結果が返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed(""), "取り消した録音の結果が、失敗の文を返した")
        }
        XCTAssertEqual(fake.log.all, ["deactivation.stop", "tap.remove", "engine.stop", "session.restore"], "片付けの記録が1回分ではない")
        XCTAssertEqual(steps.cancelCount, 1, "認識器が2回止められた")
    }

    /// 始めていない券: 結果は投げ、stopAudio は記録に何も足さない（取っ手が無ければ、録音装置にも触らない）
    func testUnstartedTicketResultThrowsAndStopAudioDoesNothing() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let recording = try await readyRecording(adapter)
        fake.log.clear()
        recording.stopAudio()
        XCTAssertEqual(fake.log.all, [], "始めていない券の stopAudio が、記録に何か足した")
        do {
            _ = try await valueWithin(Task { try await recording.result() })
            XCTFail("始めていない券の結果が、返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed(""), "始めていない券の結果が、投げた物が違う")
        }
        XCTAssertEqual(fake.log.all, [], "結果を読んだだけで、記録に何か足した")
    }

    func testFailureRacingCancelCleansUpOnce() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let steps = FakeAnalyzerSteps(slowFailure: SpeechFailure.failed("認識の失敗"))
        let recording = Recording(platform: fake, port: TranscriptionRun(steps: steps), registry: adapter)
        let started = try start(recording)
        try feedOneFrame(fake.tapBlock)
        // 本物の run は port.begin・port.cancel を記録しないので、記録は録音装置の片付けだけ（1回分）
        let record = ["deactivation.observe", "session.activate", "tap.install", "engine.start",
                      "deactivation.stop", "tap.remove", "engine.stop", "session.restore"]
        // 片付けの記録が揃うまで待つ（認識器を止める依頼は、片付けより先に出ることがある）
        let cleaned = await waitUntil { fake.log.all == record }
        XCTAssertTrue(cleaned, "失敗の時の片付けの記録が、揃わなかった: \(fake.log.all)")
        let stopped = await waitUntil { steps.cancelCount == 1 }   // 認識器を止める依頼は、片付けより後に届くことがある
        XCTAssertTrue(stopped, "認識の失敗が、認識器を止めていない")
        started.cancel()   // 失敗と取り消しが続けて起きても、片付けは1回（記録の全体が変わらない）
        started.cancel()
        XCTAssertEqual(fake.log.all, record, "取り消しの後に、片付けの記録が増えた")
        XCTAssertEqual(steps.cancelCount, 1, "認識器が2回止められた")
    }

    func testOSErrorTextReachesResult() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let error = NSError(domain: "AnalyzerTest", code: 7, userInfo: [NSLocalizedDescriptionKey: "認識エラー"])
        let steps = FakeAnalyzerSteps(slowFailure: error)
        let recording = Recording(platform: fake, port: TranscriptionRun(steps: steps), registry: adapter)
        let started = try start(recording)
        try feedOneFrame(fake.tapBlock)
        started.stopAudio()
        do {
            _ = try await valueWithin(Task { try await started.result() })
            XCTFail("認識のエラーが、結果として返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed("認識エラー"))
        }
    }

    // MARK: 終わりは1回だけ決まる

    func testFirstEndWins() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let started = try start(try await readyRecording(adapter))
        try feedOneFrame(fake.tapBlock)
        started.stopAudio()
        fake.port(0).finish(.finished("一つ目"))
        let got = try await valueWithin(Task { try await started.result() })
        XCTAssertEqual(got, "一つ目")
        started.cancel()
        XCTAssertEqual(fake.port(0).cancelCount, 0, "成功が決まった後の取り消しが、認識器を止めた")

        let second = try start(try await readyRecording(adapter))
        try feedOneFrame(fake.tapBlock)
        second.cancel()
        fake.port(1).finish(.finished("遅い"))   // 取り消しの後に来た結果は、採らない
        do {
            _ = try await valueWithin(Task { try await second.result() })
            XCTFail("取り消した後の結果が返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed(""))
        }
    }

    func testFinishedRunEndsTheWait() async throws {
        let fake = FakeAnalyzerPlatform()
        let adapter = SpeechAnalyzerAdapter(platform: fake)
        let started = try start(try await readyRecording(adapter))
        try feedOneFrame(fake.tapBlock)
        started.stopAudio()
        let waiting = Task { try await started.result() }
        let waitingBegan = await waitUntil { fake.port(0).resultCalls == 1 }
        XCTAssertTrue(waitingBegan)
        fake.port(0).finish(.finished("終わり"))
        let got = try await valueWithin(waiting)
        XCTAssertEqual(got, "終わり", "結果が決まったのに、待ちが終わらない")
    }
}

/// VoiceModel と本物の SpeechAnalyzerAdapter（偽の platform）をつないだ試験。エンジンがシステムに止められる順を2通り見る。
/// A: 知らせが先、止めるボタンが後。B: 止めるボタンが先、遅れた知らせが後。どちらも、文は1回だけ、PC へ文字は送らない、もう一度録音できる
@MainActor final class VoiceInterruptionFlowTests: XCTestCase {
    private struct Rig {
        let w: World
        let app: AppModel
        let link: FakeLink
        let voice: VoiceModel
        let terminal: FakeTerminal
        let fake: FakeAnalyzerPlatform
    }

    private func makeRig() async throws -> Rig {
        let fake = FakeAnalyzerPlatform()
        let w = World()
        var d = w.deps()
        d.speech = SpeechAnalyzerAdapter(platform: fake)
        let app = AppModel(d)
        try? w.key.reset()
        w.key.signing.setOutcome(.signed(Data([1])))
        app.start()
        // 端末は弱く持たれるので、試験の中で生かしておく（Rig が持つ）
        let terminal = FakeTerminal(w.rec)
        let link = try await addOperableWithScreen(app, w, "a", terminal: terminal)
        return Rig(w: w, app: app, link: link, voice: VoiceModel(app: app), terminal: terminal, fake: fake)
    }

    private func screenInputCount(_ rig: Rig) -> Int {
        rig.link.sent.filter { $0["type"]?.stringValue == "screen_input" }.count
    }

    /// 録音を始め、録音中になるまで待つ
    private func startRecording(_ rig: Rig, restored: @escaping (String) -> Void) async throws {
        rig.voice.startForScreen(restoreToInputLine: restored)
        try await waitFor { rig.voice.state == .recording }
    }

    /// 割り込みの後に、もう一度録音を始められる（エンジンが動く状態に戻して、録音中になる）
    private func recordsAgain(_ rig: Rig, restored: @escaping (String) -> Void) async throws {
        rig.fake.engineRunning = true
        try await startRecording(rig, restored: restored)
    }

    func testNoticeFirstThenStopButtonAddsNothing() async throws {
        let rig = try await makeRig()
        var restored: [String] = []
        try await startRecording(rig) { restored.append($0) }
        let inputs = screenInputCount(rig)
        let notice = "電話などで音声が止められたので、録音を止めました"
        // A: 知らせが先（システムがエンジンを止めた）
        rig.fake.engineRunning = false
        rig.fake.engineStoppedBySystem()
        try await waitFor { rig.app.ui.toast == notice }
        // その後の止めるボタンは、録音中ではないので何もしない（知らせを上書きしない）
        XCTAssertNil(rig.voice.stopTapped(), "録音中でないのに、止めるボタンが仕事を始めた")
        await settle()
        XCTAssertEqual(rig.app.ui.toast, notice, "止めるボタンの後に、知らせが変わった")
        XCTAssertEqual(rig.voice.state, .idle)
        XCTAssertEqual(screenInputCount(rig), inputs, "PC へ文字が送られた")
        XCTAssertEqual(restored, [], "入力欄へ戻された")
        try await recordsAgain(rig) { restored.append($0) }
    }

    func testStopButtonFirstThenLateNoticeShowsOnlyTheResultText() async throws {
        let rig = try await makeRig()
        var restored: [String] = []
        try await startRecording(rig) { restored.append($0) }
        let inputs = screenInputCount(rig)
        // B: 止めるボタンが先（止める処理の途中で、システムがエンジンを止める）
        rig.fake.engineRunning = false
        let stop = rig.voice.stopTapped()
        rig.fake.engineStoppedBySystem()   // 遅れた知らせ
        await stop?.value
        await settle()
        XCTAssertEqual(rig.app.ui.toast, "電話などで音声が止められました", "結果の文ではない、または遅れた知らせが出た")
        XCTAssertEqual(rig.voice.state, .idle)
        XCTAssertEqual(screenInputCount(rig), inputs, "PC へ文字が送られた")
        XCTAssertEqual(restored, [], "入力欄へ戻された")
        try await recordsAgain(rig) { restored.append($0) }
    }
}
