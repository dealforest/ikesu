import AVFoundation
import IkesuFeatures
import os
import Speech
import XCTest
@testable import Ikesu

/// 偽の部品の呼び出しの記録（音声のスレッドからも書けるように、ロックで守る）
final class SpeechCallLog: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [String]())
    func add(_ entry: String) { lock.withLock { $0.append(entry) } }
    func clear() { lock.withLock { $0 = [] } }
    var all: [String] { lock.withLock { $0 } }
}

struct FakeSpeechError: Error {}

/// 準備の結果が、券（録音できる）か
private func isReady(_ readiness: SpeechReadiness) -> Bool {
    if case .ready = readiness { return true }
    return false
}

/// 偽の認識の要求。append は音声のスレッドから呼ばれるので、数はロックで数える
final class FakeRecognitionPort: RecognitionPort {
    private let log: SpeechCallLog
    private let appended = OSAllocatedUnfairLock(initialState: 0)
    init(log: SpeechCallLog) { self.log = log }
    var appendCount: Int { appended.withLock { $0 } }
    nonisolated func append(_ buffer: AVAudioPCMBuffer) { appended.withLock { $0 += 1 } }
    nonisolated func endAudio() { log.add("request.end") }
    nonisolated func cancel() { log.add("request.cancel") }
}

/// 偽の OS の部品。呼ばれた順を log に残し、失敗は指定どおりに投げる。tap と認識の知らせは試験が取り出して進める
@MainActor final class FakeSpeechPlatform: SpeechPlatform {
    let log = SpeechCallLog()
    var onDeviceAvailable = true
    var micGranted = true
    var recognitionGranted = true
    var failSession = false
    var failRecognition = false
    var failTap = false
    var failEngine = false
    var tapError: Error = FakeSpeechError()
    private(set) var tapBlock: AVAudioNodeTapBlock?
    private(set) var ports: [FakeRecognitionPort] = []
    /// n 番目の録音の口（無ければ失敗として記録し、落ちない。SpeechAnalyzerAdapterTests の port(_:) と同じ作り）
    func port(_ n: Int, file: StaticString = #filePath, line: UInt = #line) -> FakeRecognitionPort {
        if n < ports.count { return ports[n] }
        XCTFail("ports[\(n)] が無い（作られていない録音の口を、番号で使った）", file: file, line: line)
        return FakeRecognitionPort(log: log)
    }
    private(set) var listeners: [@Sendable (RecognitionEvent) -> Void] = []

    /// マイクの許可を待っている間に1回行う（待っている間の取り消しの試験）
    var duringMicrophone: (() async -> Void)?

    func requestMicrophone() async -> Bool {
        log.add("mic")
        await duringMicrophone?()
        return micGranted
    }

    func requestRecognition() async -> Bool {
        log.add("recognition.auth")
        return recognitionGranted
    }

    func activateSession() throws {
        log.add("session.activate")
        if failSession { throw FakeSpeechError() }
    }

    func restoreSession() { log.add("session.restore") }

    func beginRecognition(onEvent: @escaping @Sendable (RecognitionEvent) -> Void) throws -> any RecognitionPort {
        log.add("recognition.begin")
        if failRecognition { throw FakeSpeechError() }
        let port = FakeRecognitionPort(log: log)
        ports.append(port)
        listeners.append(onEvent)
        return port
    }

    func installTap(_ tap: @escaping AVAudioNodeTapBlock) throws {
        log.add("tap.install")
        if failTap { throw tapError }
        tapBlock = tap
    }

    func removeTap() {
        log.add("tap.remove")
        tapBlock = nil
    }

    func startEngine() throws {
        log.add("engine.start")
        if failEngine { throw FakeSpeechError() }
    }

    func stopEngine() { log.add("engine.stop") }
}

/// 音声のスレッドの代わり: 別のスレッドで tap を1回呼び、終わったら知らせる（MainActor の閉包を別のスレッドから呼ぶと落ちる）
final class TapRunner: NSObject {
    private let tap: AVAudioNodeTapBlock
    private let buffer: AVAudioPCMBuffer
    let done = DispatchSemaphore(value: 0)
    init(tap: @escaping AVAudioNodeTapBlock, buffer: AVAudioPCMBuffer) {
        self.tap = tap
        self.buffer = buffer
    }
    @objc func run() {
        tap(buffer, AVAudioTime(hostTime: 0))
        done.signal()
    }
}

/// 試験の失敗（上限までに戻らなかった）
struct DeadlineExceeded: Error {}

/// 本体の結果を上限つきで待つ。上限を過ぎたら DeadlineExceeded を投げる（壊れた作りで、試験が永久に止まらないように）
@MainActor func valueWithin<T: Sendable>(_ task: Task<T, Error>, seconds: Double = 5) async throws -> T {
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
        let once = OSAllocatedUnfairLock(initialState: false)
        let finish: @Sendable (Result<T, Error>) -> Void = { result in
            let first = once.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            if first { c.resume(with: result) }
        }
        Task { finish(await task.result) }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            finish(.failure(DeadlineExceeded()))
        }
    }
}

/// 試験の中で、状態が変わるまで待つ（決まった時間は待たない。上限の回数まで譲る）
@MainActor func waitUntil(maxTurns: Int = 10_000, _ condition: () -> Bool) async -> Bool {
    for _ in 0..<maxTurns {
        if condition() { return true }
        await Task.yield()
    }
    return condition()
}

@MainActor final class SFSpeechAdapterTests: XCTestCase {
    private let startOrder = ["session.activate", "recognition.begin", "tap.install", "engine.start"]
    private let cleanupOrder = ["tap.remove", "engine.stop", "request.end", "session.restore"]
    private let cancelOrder = ["tap.remove", "engine.stop", "request.cancel", "session.restore"]

    /// 偽の録音を始めて、音を1つ取り込ませる（別のスレッドから tap を呼ぶ）
    private func startAndFeed(_ adapter: SFSpeechAdapter, _ fake: FakeSpeechPlatform,
                              file: StaticString = #filePath, line: UInt = #line) throws {
        try adapter.start()
        try feedOneBuffer(fake, file: file, line: line)
    }

    private func feedOneBuffer(_ fake: FakeSpeechPlatform,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        let tap = try XCTUnwrap(fake.tapBlock, file: file, line: line)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1), file: file, line: line)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160), file: file, line: line)
        let runner = TapRunner(tap: tap, buffer: buffer)
        // 待つ側（試験の本体）と同じ優先度で動かす（低い優先度のスレッドを待つと、優先度の逆転の警告が出る）
        let thread = Thread(target: runner, selector: #selector(TapRunner.run), object: nil)
        thread.qualityOfService = .userInteractive
        thread.start()
        XCTAssertEqual(runner.done.wait(timeout: .now() + 5), .success, "音声のスレッドから tap が5秒以内に返らない", file: file, line: line)
    }

    /// 認識の知らせを1つ送る（stop の待ちを返す知らせ）
    private func deliver(_ fake: FakeSpeechPlatform, index: Int, _ event: RecognitionEvent) {
        XCTAssertLessThan(index, fake.listeners.count)
        fake.listeners[index](event)
    }

    /// 始めた時に1つだけ失敗させ、投げた物・失敗した時の記録・もう一度始めた時の記録を返す
    private func startFailing(_ fake: FakeSpeechPlatform, setFailure: (FakeSpeechPlatform) -> Void,
                              clear: (FakeSpeechPlatform) -> Void) -> (thrown: Error?, failed: [String], restarted: [String], restartThrew: Bool) {
        let adapter = SFSpeechAdapter(platform: fake)
        setFailure(fake)
        var thrown: Error?
        do { try adapter.start() } catch { thrown = error }
        let failed = fake.log.all
        clear(fake)
        fake.log.clear()
        var restartThrew = false
        do { try adapter.start() } catch { restartThrew = true }
        let restarted = fake.log.all
        adapter.cancel()
        return (thrown, failed, restarted, restartThrew)
    }

    func testStartFailureAtSessionCleansUpOnceAndRestarts() {
        let fake = FakeSpeechPlatform()
        let r = startFailing(fake, setFailure: { $0.failSession = true }, clear: { $0.failSession = false })
        XCTAssertTrue(r.thrown is FakeSpeechError, "投げた物が違う")
        XCTAssertEqual(r.failed, ["session.activate", "tap.remove", "engine.stop", "session.restore"])
        XCTAssertFalse(r.restartThrew, "片付けの後に、もう一度 start() できない")
        XCTAssertEqual(r.restarted, startOrder)
    }

    func testStartFailureAtRecognitionCleansUpOnceAndRestarts() {
        let fake = FakeSpeechPlatform()
        let r = startFailing(fake, setFailure: { $0.failRecognition = true }, clear: { $0.failRecognition = false })
        XCTAssertTrue(r.thrown is FakeSpeechError, "投げた物が違う")
        XCTAssertEqual(r.failed, ["session.activate", "recognition.begin", "tap.remove", "engine.stop", "session.restore"])
        XCTAssertFalse(r.restartThrew, "片付けの後に、もう一度 start() できない")
        XCTAssertEqual(r.restarted, startOrder)
    }

    func testStartFailureAtTapCleansUpOnceAndRestarts() {
        let fake = FakeSpeechPlatform()
        let r = startFailing(fake, setFailure: { $0.failTap = true }, clear: { $0.failTap = false })
        XCTAssertTrue(r.thrown is FakeSpeechError, "投げた物が違う")
        XCTAssertEqual(r.failed, ["session.activate", "recognition.begin", "tap.install", "tap.remove", "engine.stop", "request.cancel", "session.restore"])
        XCTAssertFalse(r.restartThrew, "片付けの後に、もう一度 start() できない")
        XCTAssertEqual(r.restarted, startOrder)
    }

    func testStartFailureAtEngineCleansUpOnceAndRestarts() {
        let fake = FakeSpeechPlatform()
        let r = startFailing(fake, setFailure: { $0.failEngine = true }, clear: { $0.failEngine = false })
        XCTAssertTrue(r.thrown is FakeSpeechError, "投げた物が違う")
        XCTAssertEqual(r.failed, ["session.activate", "recognition.begin", "tap.install", "engine.start", "tap.remove", "engine.stop", "request.cancel", "session.restore"])
        XCTAssertFalse(r.restartThrew, "片付けの後に、もう一度 start() できない")
        XCTAssertEqual(r.restarted, startOrder)
    }

    func testCancelCleansUpInTheSameOrderAsStop() throws {
        let fake = FakeSpeechPlatform()
        let adapter = SFSpeechAdapter(platform: fake)
        try adapter.start()
        fake.log.clear()
        adapter.cancel()
        XCTAssertEqual(fake.log.all, cancelOrder)
    }

    func testStartWhileRecordingCleansTheOldRecordingFirst() throws {
        let fake = FakeSpeechPlatform()
        let adapter = SFSpeechAdapter(platform: fake)
        try adapter.start()
        fake.log.clear()
        try adapter.start()
        XCTAssertEqual(fake.log.all, cancelOrder + startOrder, "前の録音の片付けが、新しい録音の前に1回ずつ行われていない")
        adapter.cancel()
    }

    func testCancelAfterStopFinishedDoesNothing() async throws {
        let fake = FakeSpeechPlatform()
        let adapter = SFSpeechAdapter(platform: fake)
        try startAndFeed(adapter, fake)
        let stopping = Task { try await adapter.stop() }
        deliver(fake, index: 0, .final("済み"))
        let text = try await valueWithin(stopping)
        XCTAssertEqual(text, "済み")
        fake.log.clear()
        adapter.cancel()
        XCTAssertEqual(fake.log.all, [], "結果を受け取り終えた録音に、取り消しが触った")
    }

    func testSecondCancelDoesNotCancelTheStoppedRecordingAgain() async throws {
        let fake = FakeSpeechPlatform()
        let adapter = SFSpeechAdapter(platform: fake)
        try startAndFeed(adapter, fake)
        let stopping = Task { try await adapter.stop() }
        _ = await waitUntil { fake.log.all.contains("session.restore") }
        adapter.cancel()
        do {
            _ = try await valueWithin(stopping)
            XCTFail("取り消された待ちが返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed(""))
        }
        fake.log.clear()
        adapter.cancel()
        XCTAssertEqual(fake.log.all, [], "取り消し済みの録音を、もう一度取り消した")
    }

    func testCancelWhenNothingIsRunningDoesNothing() {
        let fake = FakeSpeechPlatform()
        let adapter = SFSpeechAdapter(platform: fake)
        adapter.cancel()
        XCTAssertEqual(fake.log.all, [])
    }

    func testStopCleansUpBeforeWaitingForTheResult() async throws {
        let fake = FakeSpeechPlatform()
        let adapter = SFSpeechAdapter(platform: fake)
        try startAndFeed(adapter, fake)
        fake.log.clear()
        let stopping = Task { try await adapter.stop() }
        let cleaned = await waitUntil { fake.log.all.count == self.cleanupOrder.count }
        XCTAssertTrue(cleaned, "片付けが結果を待つ前に終わっていない")
        XCTAssertEqual(fake.log.all, cleanupOrder, "stop の片付けが決めた順ではない")
        deliver(fake, index: 0, .final("結果"))
        let text = try await valueWithin(stopping)
        XCTAssertEqual(text, "結果")
        XCTAssertEqual(fake.log.all, cleanupOrder, "結果を待った後に片付けを繰り返している")
    }

    func testStopReturnsOnlyTheFinalResult() async throws {
        let fake = FakeSpeechPlatform()
        let adapter = SFSpeechAdapter(platform: fake)
        try startAndFeed(adapter, fake)
        let stopping = Task { try await adapter.stop() }
        deliver(fake, index: 0, .partial("途中"))
        deliver(fake, index: 0, .final("最後"))
        let text = try await valueWithin(stopping)
        XCTAssertEqual(text, "最後", "途中の結果で返ってしまった")
    }

    func testStopWithNoBufferThrowsNoAudio() async throws {
        let fake = FakeSpeechPlatform()
        let adapter = SFSpeechAdapter(platform: fake)
        try adapter.start()
        do {
            _ = try await valueWithin(Task { try await adapter.stop() })
            XCTFail("音が1つも無いのに返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .noAudio)
        }
    }

    func testStopWithNothingRunningThrowsNoAudio() async {
        let fake = FakeSpeechPlatform()
        let adapter = SFSpeechAdapter(platform: fake)
        do {
            _ = try await adapter.stop()
            XCTFail("録音していないのに返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .noAudio)
        }
    }

    func testRecognitionErrorThrowsFailedWithItsText() async throws {
        let fake = FakeSpeechPlatform()
        let adapter = SFSpeechAdapter(platform: fake)
        try startAndFeed(adapter, fake)
        let stopping = Task { try await adapter.stop() }
        deliver(fake, index: 0, .failed("認識エラー"))
        do {
            _ = try await valueWithin(stopping)
            XCTFail("認識のエラーで返った")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed("認識エラー"))
        }
    }

    func testEmptyFinalResultReturnsEmptyText() async throws {
        let fake = FakeSpeechPlatform()
        let adapter = SFSpeechAdapter(platform: fake)
        try startAndFeed(adapter, fake)
        let stopping = Task { try await adapter.stop() }
        deliver(fake, index: 0, .final(""))
        let text = try await valueWithin(stopping)
        XCTAssertEqual(text, "")
    }

    func testCancelWhileStopIsWaitingEndsTheWait() async throws {
        let fake = FakeSpeechPlatform()
        let adapter = SFSpeechAdapter(platform: fake)
        try startAndFeed(adapter, fake)
        fake.log.clear()
        let stopping = Task { try await adapter.stop() }
        _ = await waitUntil { fake.log.all.contains("session.restore") }
        adapter.cancel()
        do {
            _ = try await valueWithin(stopping)
            XCTFail("取り消した後の待ちが返らない形になった")
        } catch {
            XCTAssertEqual(error as? SpeechFailure, .failed(""))
        }
        XCTAssertEqual(fake.log.all, cleanupOrder + ["request.cancel"], "取り消しは、待っている認識だけを止め、片付けを2度しない")
    }

    func testOldStopDoesNotTouchANewRecording() async throws {
        let fake = FakeSpeechPlatform()
        let adapter = SFSpeechAdapter(platform: fake)
        try startAndFeed(adapter, fake)
        let oldStop = Task { try await adapter.stop() }
        _ = await waitUntil { fake.log.all.contains("session.restore") }
        fake.log.clear()
        try adapter.start()
        try feedOneBuffer(fake)
        XCTAssertEqual(fake.ports.count, 2)
        deliver(fake, index: 0, .final("古い結果"))
        let oldText = try await oldStop.value
        XCTAssertEqual(oldText, "古い結果")
        XCTAssertEqual(fake.log.all, startOrder, "古い停止の結果が、新しい録音の tap・エンジン・認識に触った")
        XCTAssertEqual(fake.port(1).appendCount, 1, "新しい録音の音が古い結果で止まった")
        adapter.cancel()
    }

    func testRequestAccessIsTrueOnlyWhenBothAreGranted() async {
        let cases: [(mic: Bool, recognition: Bool, expected: Bool)] = [
            (true, true, true), (true, false, false), (false, true, false), (false, false, false),
        ]
        for c in cases {
            let fake = FakeSpeechPlatform()
            fake.micGranted = c.mic
            fake.recognitionGranted = c.recognition
            let adapter = SFSpeechAdapter(platform: fake)
            let granted = isReady(await adapter.prepare())
            XCTAssertEqual(granted, c.expected, "マイク \(c.mic)・音声認識 \(c.recognition)")
            let asked = c.mic ? ["mic", "recognition.auth"] : ["mic"]
            XCTAssertEqual(fake.log.all, asked, "許可を求めるだけのはずが、ほかに触った")
        }
    }

    /// マイクの許可を待っている間にやめたら、許可されても、続きの音声認識の許可は聞かない
    func testCancelledWhileAskingForMicrophoneDoesNotAskForRecognition() async {
        let fake = FakeSpeechPlatform()
        let adapter = SFSpeechAdapter(platform: fake)
        fake.duringMicrophone = { withUnsafeCurrentTask { $0?.cancel() } }
        let granted = await Task { isReady(await adapter.prepare()) }.value
        XCTAssertFalse(granted)
        XCTAssertEqual(fake.log.all, ["mic"], "やめた後に、次の許可を聞いた")
    }

    func testMicUnavailableAtTapCleansUpOnceAndRestarts() {
        let fake = FakeSpeechPlatform()
        let r = startFailing(fake, setFailure: { $0.failTap = true; $0.tapError = SpeechFailure.failed("マイクを使えません") },
                             clear: { $0.failTap = false; $0.tapError = FakeSpeechError() })
        XCTAssertEqual(r.thrown as? SpeechFailure, .failed("マイクを使えません"), "マイクが無い時の文が出ない")
        XCTAssertEqual(r.failed, ["session.activate", "recognition.begin", "tap.install", "tap.remove", "engine.stop", "request.cancel", "session.restore"])
        XCTAssertFalse(r.restartThrew, "片付けの後に、もう一度 start() できない")
        XCTAssertEqual(r.restarted, startOrder)
    }

    func testMicFormatIsUsableOnlyWhenRateAndChannelsAreAboveZero() {
        let cases: [(rate: Double, channels: UInt32, expected: Bool)] = [
            (16000, 1, true), (0, 1, false), (16000, 0, false), (0, 0, false),
        ]
        for c in cases {
            XCTAssertEqual(OSSpeechPlatform.micFormatUsable(sampleRate: c.rate, channelCount: c.channels), c.expected,
                           "速さ \(c.rate)・チャンネル \(c.channels)")
        }
    }

    func testRecordPermissionAnswerFromAnotherQueueIsReturned() async {
        for granted in [true, false] {
            let answer = await awaitRecordPermission { handler in
                DispatchQueue.global().async { handler(granted) }
            }
            XCTAssertEqual(answer, granted)
        }
    }

    func testOnlyAuthorizedRecognitionAnswerIsTrue() async {
        let statuses: [(SFSpeechRecognizerAuthorizationStatus, Bool)] = [
            (.authorized, true), (.denied, false), (.restricted, false), (.notDetermined, false),
        ]
        for (status, expected) in statuses {
            let answer = await awaitRecognitionAuthorization { handler in
                DispatchQueue.global().async { handler(status) }
            }
            XCTAssertEqual(answer, expected, "返事 \(status.rawValue)")
        }
    }

    func testResultHandlerFromAnotherQueueReportsFailure() {
        let sink = OSAllocatedUnfairLock(initialState: [RecognitionEvent]())
        let handler = makeResultHandler { event in sink.withLock { $0.append(event) } }
        let done = DispatchSemaphore(value: 0)
        let error = NSError(domain: "SFSpeechAdapterTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "認識の失敗"])
        DispatchQueue.global().async {
            handler(nil, error)
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(sink.withLock { $0 }, [.failed("認識の失敗")])
    }

    /// 端末の中で文字にできない端末は、.unsupported を返し、マイクも音声認識の許可も聞かない
    func testIsAvailableFollowsThePlatform() async {
        let fake = FakeSpeechPlatform()
        let adapter = SFSpeechAdapter(platform: fake)
        fake.onDeviceAvailable = false
        XCTAssertFalse(adapter.isAvailable)
        guard case .unsupported = await adapter.prepare() else { return XCTFail("使えない端末は .unsupported") }
        XCTAssertEqual(fake.log.all, [], "許可を1回も聞かない")
        fake.onDeviceAvailable = true
        XCTAssertTrue(adapter.isAvailable)
    }

    func testRecognitionRequiresOnDeviceRecognition() {
        let request = OSSpeechPlatform.makeRequest()
        XCTAssertTrue(request.requiresOnDeviceRecognition, "音声が端末から出てしまう")
    }

    func testTapCalledFromAnotherThreadDoesNotCrashAndCountsTheBuffer() async throws {
        let fake = FakeSpeechPlatform()
        let adapter = SFSpeechAdapter(platform: fake)
        try adapter.start()
        try feedOneBuffer(fake)
        XCTAssertEqual(fake.ports.first?.appendCount, 1)
        let stopping = Task { try await adapter.stop() }
        deliver(fake, index: 0, .final("音"))
        let text = try await valueWithin(stopping)
        XCTAssertEqual(text, "音", "音のスレッドから来た音が、止めた時に数えられていない")
    }

    func testRealBeginRecognitionThrowsWhenOnDeviceIsUnavailable() {
        #if targetEnvironment(simulator)
        // シミュレータは端末内の認識を持たない。録音を始めず、認識も始めずに投げる（許可の問い合わせはしない）
        let platform = OSSpeechPlatform()
        XCTAssertFalse(platform.onDeviceAvailable)
        XCTAssertThrowsError(try platform.beginRecognition(onEvent: { _ in })) { error in
            XCTAssertEqual(error as? SpeechFailure, .failed("この端末では端末内の文字起こしが使えません"))
        }
        #endif
    }

    func testRealPlatformWithoutRecognizerIsUnavailable() {
        // 認識器を作れない言語では、端末内の判定は false で、録音を始める前に投げる（許可・録音装置には触らない）
        let platform = OSSpeechPlatform(locale: Locale(identifier: "xx-XX"))
        XCTAssertFalse(platform.onDeviceAvailable)
        XCTAssertThrowsError(try platform.beginRecognition(onEvent: { _ in })) { error in
            XCTAssertEqual(error as? SpeechFailure, .failed("この端末では端末内の文字起こしが使えません"))
        }
    }

    func testRealSessionBecomesRecordAndIsRestored() {
        // 音声セッションは、シミュレータでも録音用に切り替わり、片付けで元の値に戻る（エンジンは動かさない）
        let platform = OSSpeechPlatform()
        let session = AVAudioSession.sharedInstance()
        let before = session.category
        XCTAssertNoThrow(try platform.activateSession())
        XCTAssertEqual(session.category, .record)
        platform.restoreSession()
        XCTAssertEqual(session.category, before)
    }

    func testRealPlatformIsAvailableDoesNotCrash() {
        let adapter = SFSpeechAdapter()
        #if targetEnvironment(simulator)
        // シミュレータは端末内の認識を持たない（確かめた）
        XCTAssertFalse(adapter.isAvailable)
        #else
        _ = adapter.isAvailable
        #endif
    }
}
