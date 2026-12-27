import AVFoundation
import IkesuFeatures
import os
import Speech

/// 認識の知らせ（途中の結果・最後の結果・失敗・取り消し）。stop() は最後の結果・失敗・取り消しだけで返る
enum RecognitionEvent: Sendable, Equatable {
    case partial(String)
    case final(String)
    case failed(String)
    case cancelled

    /// 流れを閉じる知らせ（途中の結果以外）
    var isTerminal: Bool {
        if case .partial = self { return false }
        return true
    }
}

/// 録音の認識の要求。append は音声のスレッドから呼ばれるので、どれも MainActor に属さない
protocol RecognitionPort: AnyObject {
    nonisolated func append(_ buffer: AVAudioPCMBuffer)
    nonisolated func endAudio()
    nonisolated func cancel()
}

/// OS の録音・認識の部品の口（本物は OSSpeechPlatform。試験は偽物に替える）
@MainActor protocol SpeechPlatform: AnyObject {
    /// 端末の中だけで文字にできる（認識器が作れて supportsOnDeviceRecognition が true）
    var onDeviceAvailable: Bool { get }
    /// マイクの許可を求めて待つ（録音装置には触らない）
    func requestMicrophone() async -> Bool
    /// 音声認識の許可を求めて待つ（録音装置には触らない）
    func requestRecognition() async -> Bool
    /// 音声セッションを録音用にし、前の値を覚える
    func activateSession() throws
    /// 覚えた音声セッションの値に戻す（何も覚えていなければ何もしない）
    func restoreSession()
    /// 端末内だけの認識の要求を作り、認識を始める。知らせは onEvent へ
    func beginRecognition(onEvent: @escaping @Sendable (RecognitionEvent) -> Void) throws -> any RecognitionPort
    /// 入力のバスに tap を付ける
    func installTap(_ tap: @escaping AVAudioNodeTapBlock) throws
    /// 入力のバスの tap を外す（付いていなくても呼べる）
    func removeTap()
    /// エンジンを動かす
    func startEngine() throws
    /// エンジンを止める（動いていなくても呼べる）
    func stopEngine()
}

/// 本物の部品（AVAudioSession・AVAudioEngine・SFSpeechRecognizer）。MainActor から使う
@MainActor final class OSSpeechPlatform: SpeechPlatform {
    private let engine = AVAudioEngine()
    private let recognizer: SFSpeechRecognizer?
    /// 録音の前の音声セッションの値（戻すため）。覚えていなければ nil
    private var priorSession: (category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions)?
    private var sessionActivated = false

    /// 認識器は、この言語で作る（既定は日本語。作れない言語では nil のまま）
    init(locale: Locale = Locale(identifier: "ja-JP")) {
        recognizer = SFSpeechRecognizer(locale: locale)
    }

    var onDeviceAvailable: Bool { recognizer?.supportsOnDeviceRecognition ?? false }

    func requestMicrophone() async -> Bool { await askRecordPermission() }

    func requestRecognition() async -> Bool { await askRecognitionAuthorization() }

    func activateSession() throws {
        let session = AVAudioSession.sharedInstance()
        priorSession = (session.category, session.mode, session.categoryOptions)
        try session.setCategory(.record, mode: .measurement, options: [])
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        sessionActivated = true
    }

    func restoreSession() {
        guard let prior = priorSession else { return }
        let session = AVAudioSession.sharedInstance()
        // 片付けは投げない（片付けの途中で止まると、次の録音が始められないため）。失敗は、次の録音の開始で見える
        if sessionActivated { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
        try? session.setCategory(prior.category, mode: prior.mode, options: prior.options)
        priorSession = nil
        sessionActivated = false
    }

    func beginRecognition(onEvent: @escaping @Sendable (RecognitionEvent) -> Void) throws -> any RecognitionPort {
        guard let recognizer, recognizer.supportsOnDeviceRecognition else {
            throw SpeechFailure.failed("この端末では端末内の文字起こしが使えません")
        }
        let request = Self.makeRequest()
        let task = recognizer.recognitionTask(with: request, resultHandler: makeResultHandler(onEvent))
        return SpeechRecognitionPort(request: request, task: task)
    }

    func installTap(_ tap: @escaping AVAudioNodeTapBlock) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // 入力が無い（0 Hz・0 チャンネル）まま tap を付けると、throws ではなく例外で落ちるので、先に確かめる
        guard Self.micFormatUsable(sampleRate: format.sampleRate, channelCount: format.channelCount) else {
            throw SpeechFailure.failed("マイクを使えません")
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: format, block: tap)
    }

    func removeTap() {
        engine.inputNode.removeTap(onBus: 0)
    }

    func startEngine() throws {
        engine.prepare()
        try engine.start()
    }

    func stopEngine() {
        engine.stop()
    }

    /// 入力の形式が使えるか（サンプルの速さと、チャンネル数が、どちらも 0 より大きい）
    static func micFormatUsable(sampleRate: Double, channelCount: UInt32) -> Bool {
        sampleRate > 0 && channelCount > 0
    }

    /// 端末の中だけで文字にする要求（音声を外へ送らない）
    static func makeRequest() -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        return request
    }
}

/// 本物の認識の要求と、その認識の仕事。音声のスレッドから append を呼ぶので、MainActor に属さない
final class SpeechRecognitionPort: RecognitionPort {
    private let request: SFSpeechAudioBufferRecognitionRequest
    private let task: SFSpeechRecognitionTask

    init(request: SFSpeechAudioBufferRecognitionRequest, task: SFSpeechRecognitionTask) {
        self.request = request
        self.task = task
    }

    nonisolated func append(_ buffer: AVAudioPCMBuffer) { request.append(buffer) }
    nonisolated func endAudio() { request.endAudio() }
    nonisolated func cancel() { task.cancel() }
}

/// 取り込んだ音の数（音声のスレッドから数えるので、ロックで守る）
final class BufferCounter: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: 0)
    func add() { lock.withLock { $0 += 1 } }
    var count: Int { lock.withLock { $0 } }
}

/// マイクの許可の返事を待つ。OS の関数に閉包を渡し、返事はどの列から来てもよい（閉包は MainActor に属さない）
nonisolated func awaitRecordPermission(_ ask: @escaping @Sendable (@escaping @Sendable (Bool) -> Void) -> Void) async -> Bool {
    await withCheckedContinuation { continuation in
        ask { granted in continuation.resume(returning: granted) }
    }
}

/// 音声認識の許可の返事を待つ。認められたのは .authorized だけ。返事はどの列から来てもよい（閉包は MainActor に属さない）
nonisolated func awaitRecognitionAuthorization(_ ask: @escaping @Sendable (@escaping @Sendable (SFSpeechRecognizerAuthorizationStatus) -> Void) -> Void) async -> Bool {
    await withCheckedContinuation { continuation in
        ask { status in continuation.resume(returning: status == .authorized) }
    }
}

/// マイクの許可を OS に求めて返事を待つ。閉包はこの関数の中で作り、MainActor に属さない（OS の返事は別の列から来る）
nonisolated func askRecordPermission() async -> Bool {
    await awaitRecordPermission { handler in
        AVAudioApplication.requestRecordPermission { granted in handler(granted) }
    }
}

/// 音声認識の許可を OS に求めて返事を待つ。閉包はこの関数の中で作り、MainActor に属さない（OS の返事は別の列から来る）
nonisolated func askRecognitionAuthorization() async -> Bool {
    await awaitRecognitionAuthorization { handler in
        SFSpeechRecognizer.requestAuthorization { status in handler(status) }
    }
}

/// 認識の結果の閉包（認識の列から呼ばれる。MainActor に属さない）
nonisolated func makeResultHandler(_ onEvent: @escaping @Sendable (RecognitionEvent) -> Void) -> @Sendable (SFSpeechRecognitionResult?, Error?) -> Void {
    return { result, error in
        if let error {
            onEvent(.failed(error.localizedDescription))
            return
        }
        guard let result else { return }
        let text = result.bestTranscription.formattedString
        onEvent(result.isFinal ? .final(text) : .partial(text))
    }
}

/// 音声のスレッドで呼ばれる tap。MainActor に属さない閉包（属すると、音声のスレッドから呼んだ時に実行時に落ちる）
private func makeTap(_ port: any RecognitionPort, _ counter: BufferCounter) -> AVAudioNodeTapBlock {
    return { buffer, _ in
        counter.add()
        port.append(buffer)
    }
}

/// 認識の知らせを流れに入れる。最後の結果・失敗・取り消しで流れを閉じる。持つのは Sendable な部品だけ
private func makeListener(_ continuation: AsyncStream<RecognitionEvent>.Continuation,
                          _ settled: OSAllocatedUnfairLock<Bool>) -> @Sendable (RecognitionEvent) -> Void {
    return { event in
        continuation.yield(event)
        if event.isTerminal {
            settled.withLock { $0 = true }
            continuation.finish()
        }
    }
}

@MainActor final class SFSpeechAdapter: SpeechRecognizing {
    /// 録音の1回分。持ち物は、この録音を始めた時にできた物
    @MainActor private final class Recording {
        let counter = BufferCounter()
        /// 最後の知らせが来た（止めて待つ一覧から外してよい）
        let settled = OSAllocatedUnfairLock(initialState: false)
        let events: AsyncStream<RecognitionEvent>
        let continuation: AsyncStream<RecognitionEvent>.Continuation
        var port: (any RecognitionPort)?

        init() {
            let stream = AsyncStream.makeStream(of: RecognitionEvent.self)
            events = stream.stream
            continuation = stream.continuation
        }
    }

    /// 片付けの決まり: 止める（認識の要求を終える）か、取り消す（認識を止める）か
    private enum Ending { case stop, cancel }

    private let platform: any SpeechPlatform
    /// 今の録音（まだ止めていない・取り消していない）
    private var recording: Recording?
    /// 止めて、結果を待っている録音（取り消しが待ちを返せるように持つ）
    private var stopping: [Recording] = []

    init(platform: any SpeechPlatform = OSSpeechPlatform()) {
        self.platform = platform
    }

    var isAvailable: Bool { platform.onDeviceAvailable }

    /// 準備: 使えるか（許可より先）→ マイクと音声認識の許可 → 券。許可を聞くのは、ここだけ（使えない端末では聞かない）
    func prepare() async -> SpeechReadiness {
        guard isAvailable else { return .unsupported }
        return await requestAccess() ? .ready(LegacySpeechTicket(adapter: self)) : .denied
    }
    /// 古い認識器は、モデルを取り込まない（V8 で、端末内のモデルの取得に替える）
    func installModel() async throws {}

    func requestAccess() async -> Bool {
        guard await platform.requestMicrophone() else { return false }
        guard !Task.isCancelled else { return false }   // 待っている間にやめた: 続きの許可は聞かない
        return await platform.requestRecognition()
    }

    func start() throws {
        dropSettled()
        if let old = recording {
            recording = nil
            cleanup(old, .cancel)
            old.continuation.yield(.cancelled)
            old.continuation.finish()
        }
        let rec = Recording()
        do {
            try platform.activateSession()
            let port = try platform.beginRecognition(onEvent: makeListener(rec.continuation, rec.settled))
            rec.port = port
            try platform.installTap(makeTap(port, rec.counter))
            try platform.startEngine()
        } catch {
            cleanup(rec, .cancel)
            throw error
        }
        recording = rec
    }

    func stop() async throws -> String {
        dropSettled()
        guard let rec = recording else { throw SpeechFailure.noAudio }
        recording = nil
        cleanup(rec, .stop)
        let heard = rec.counter.count
        guard heard > 0 else {
            rec.continuation.finish()
            throw SpeechFailure.noAudio
        }
        stopping.append(rec)
        let events = rec.events
        for await event in events {
            switch event {
            case .partial:
                continue
            case .final(let text):
                return text
            case .failed(let message):
                throw SpeechFailure.failed(message)
            case .cancelled:
                throw SpeechFailure.failed("")
            }
        }
        throw SpeechFailure.failed("")
    }

    func cancel() {
        dropSettled()
        if let rec = recording {
            recording = nil
            cleanup(rec, .cancel)
            rec.continuation.yield(.cancelled)
            rec.continuation.finish()
        }
        for rec in stopping {
            rec.port?.cancel()
            rec.continuation.yield(.cancelled)
            rec.continuation.finish()
        }
        stopping.removeAll()
    }

    /// 片付けの1つの関数（取り消し・止めた時の始め・start() の失敗が呼ぶ）。決めた順: tap を外す → エンジンを止める → 認識の要求を終える（止める）か取り消す → 音声セッションを戻す
    private func cleanup(_ rec: Recording, _ ending: Ending) {
        platform.removeTap()
        platform.stopEngine()
        if let port = rec.port {
            switch ending {
            case .stop: port.endAudio()
            case .cancel: port.cancel()
            }
        }
        platform.restoreSession()
    }

    /// 結果を受け取り終えた録音を、待つ一覧から外す
    private func dropSettled() {
        stopping.removeAll { rec in rec.settled.withLock { $0 } }
    }
}

/// 古いアダプタを、新しい口に合わせる券（V8 で消える）。1枚で1回
@MainActor final class LegacySpeechTicket: PreparedSpeech, SpeechRecording {
    private let adapter: SFSpeechAdapter
    private var started = false
    private var cancelled = false

    init(adapter: SFSpeechAdapter) { self.adapter = adapter }

    func start(onEvent: @escaping @MainActor (SpeechEvent) -> Void) throws -> any SpeechRecording {
        guard !started else { throw SpeechFailure.failed("") }   // 2回目は投げる
        started = true
        try adapter.start()   // 失敗した時は、アダプタが先に片付けてある
        return self
    }
    func discard() {}       // 何もしない（まだ何も始めていない）
    func stopAudio() {}     // 何もしない（古いアダプタは、result() の中で止める。今と同じ）
    func result() async throws -> String {
        guard !cancelled else { throw SpeechFailure.failed("") }   // 取り消し済み: 古い停止が後の録音を止めない
        return try await adapter.stop()
    }
    func cancel() {
        guard !cancelled else { return }   // 2回目からは何もしない
        cancelled = true
        adapter.cancel()
    }
}
