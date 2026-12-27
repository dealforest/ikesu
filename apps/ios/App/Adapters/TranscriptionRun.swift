import AVFoundation
import IkesuCore
import IkesuFeatures
import os

// 認識の1回分。音の受け付け・欠けの判定・認識の進行を行い、結果を1回だけ返す。
// OS を呼ぶ所は RecognitionSteps の向こうに出してあり、ここは全部、偽物の段で試験する。

/// 認識の1回分の結果
enum RunEnd: Sendable, Equatable {
    case finished(String)      // 変換・入力の終わり・認識・結果の読み取りが、全部ふつうに終わった。中身は確定した文字
    case failed(String)
    case cancelled             // cancel() を呼んだ
}

/// tap から来た1つ分の音
struct TapFrame: Sendable {
    let buffer: AVReadOnlyAudioPCMBuffer
    let time: AVAudioTime
}

/// tap に頼む1つ分の大きさ。SDK が受け付けるのは 100〜400ms（AVAudioNode.h）なので、0.2秒ぶん
enum TapSizing {
    static let seconds = 0.2
    static func frames(sampleRate: Double) -> AVAudioFrameCount {
        AVAudioFrameCount(sampleRate * seconds)
    }
}

/// 上限のある受け渡しの列。受け付けた数・あふれ・閉じた、を同じロックの中で決める
final class FrameGate<Element: Sendable>: Sendable {
    enum Offer: Equatable { case accepted, dropped, closed }
    private struct State { var closed = false; var accepted = 0; var lost = false }
    private let state = OSAllocatedUnfairLock(initialState: State())
    let stream: AsyncStream<Element>
    private let continuation: AsyncStream<Element>.Continuation

    init(limit: Int) {
        let made = AsyncStream.makeStream(of: Element.self, bufferingPolicy: .bufferingOldest(limit))
        stream = made.stream
        continuation = made.continuation
    }

    /// 閉じていれば .closed（数えない）。上限まで積んであれば .dropped（欠けた、を覚える）。積めたら .accepted。thenClose なら、同じロックの中で閉じる
    @discardableResult
    func offer(_ element: Element, thenClose: Bool = false) -> Offer {
        state.withLock { s in
            if s.closed { return .closed }
            if thenClose { s.closed = true }
            defer { if thenClose { continuation.finish() } }
            switch continuation.yield(element) {
            case .enqueued:
                s.accepted += 1
                return .accepted
            case .dropped:
                s.lost = true
                return .dropped
            case .terminated:
                return .closed
            @unknown default:
                s.lost = true
                return .dropped
            }
        }
    }

    func close() {
        state.withLock { $0.closed = true }
        continuation.finish()
    }

    var accepted: Int { state.withLock { $0.accepted } }
    var lost: Bool { state.withLock { $0.lost } }
    /// 入力を閉じたか（試験が、閉じた後に読み手を取り消すことを確かめるための読み取り専用の口）
    var isClosed: Bool { state.withLock { $0.closed } }
}

/// 読み手が、終わりまで読んだかが分かる入力の列（SpeechAnalyzer.start(inputSequence:) にそのまま渡せる）
struct TrackedInputs<Element: Sendable>: AsyncSequence, Sendable {
    let base: AsyncStream<Element>
    /// 送り役が、ふつうに終わって入力を閉じる時だけ true にする（失敗・取り消しで閉じた時は false のまま）。閉じる前に true にする
    let senderFinished: OSAllocatedUnfairLock<Bool>
    /// 入力を閉じたかを見る口（試験用。読むだけで、入力には触らない）
    let isClosed: @Sendable () -> Bool
    /// 終わりまで読んだ: 送り役がふつうに終わって閉じた後に、読み手が nil を受け取り、読み手の Task が取り消されていない時だけ true
    let readToEnd = OSAllocatedUnfairLock(initialState: false)

    struct AsyncIterator: AsyncIteratorProtocol {
        var base: AsyncStream<Element>.Iterator
        let senderFinished: OSAllocatedUnfairLock<Bool>
        let readToEnd: OSAllocatedUnfairLock<Bool>

        mutating func next() async -> Element? {
            let element = await base.next()
            // 取り消された読み手には、nil が返る（終わりではない）。送り役の終わりを見てから、取り消しでないかも確かめる
            if element == nil, senderFinished.withLock({ $0 }), !Task.isCancelled {
                readToEnd.withLock { $0 = true }
            }
            return element
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(base: base.makeAsyncIterator(), senderFinished: senderFinished, readToEnd: readToEnd)
    }
}

/// 音を、認識器の入力に変える関数の組。作った Task の外へ出さない（中の変換器が Sendable でない）
struct FrameConverter<Input> {
    let convert: (TapFrame) throws -> [Input]
    let flush: () throws -> [Input]
}

/// OS を呼ぶ4つの段（本物は OSRecognitionSteps。試験と差し込み口は偽物）
protocol RecognitionSteps: Sendable {
    associatedtype Input: Sendable
    func makeConverter() -> FrameConverter<Input>
    /// 入力の列を、終わりまで読んで認識する。終わりまで読まずに返ったら、TranscriptionRun が失敗にする
    func analyze(_ inputs: TrackedInputs<Input>) async throws
    /// 結果を読み、1区間ごとに onPiece を呼ぶ（onPiece が投げたら、そのまま投げる）
    func readResults(_ onPiece: @escaping @Sendable (VoicePiece) throws -> Void) async throws
    /// 今すぐ止める（analyze・readResults が待っていれば、戻す）。
    /// **契約: cancelNow() が呼ばれた後に始まる analyze・readResults は、認識の作業を始めずに投げる。待っている途中で取り消された時も、作業を再開せずに戻る**（取り消しの後に、認識器を動かさない。TranscriptionRun は、取り消しの後に新しい子を作らないが、入口と作業の間の競合は、段の側で守る）
    func cancelNow() async
}

/// 録音の場から見た、認識の1回分の口
protocol TranscriptionPort: AnyObject, Sendable {
    /// 途中の文字（全文）。最新の1つだけを持つ
    var partials: AsyncStream<String> { get }
    func begin()
    func append(_ frame: TapFrame)      // 録音の場から呼ばれる。待たない・変換しない。列に積むだけ
    func endAudio()                     // 入力を閉じる（残りは最後まで文字にする）
    func cancel()                       // 今すぐ止める。begin の前でも、認識器を止める
    func result() async -> RunEnd       // 1回だけ決まった結果。読むのは、Recording の中の1か所だけ
    var acceptedFrames: Int { get }
}

final class TranscriptionRun<Steps: RecognitionSteps>: TranscriptionPort {
    static var lostText: String { "録音の音が欠けたので、文字にできませんでした" }

    private let steps: Steps
    /// run() の最初で待つ。試験が、始まる前の取り消しの順を決めるため（本番では空）
    private let beforeSteps: @Sendable () async -> Void
    /// 入力を閉じた直後、送り役が戻る前で1回待つ（試験が、閉じた後の順を決めるため。本番では空）
    private let afterInputsClosed: @Sendable () async -> Void
    private let frames = FrameGate<TapFrame>(limit: 25)
    /// 結果の列。1つだけ入る（settle の通った1回）
    private let outcome = FrameGate<RunEnd>(limit: 1)
    /// 始めた・終わった・進めている Task は、1つのロックの中の1つの値
    private struct Work {
        var begun = false
        var ended = false
        var stopped = false   // 子を取り消し、認識器を止める依頼は、1回だけ出す
        var task: Task<Void, Never>?
    }
    private let work = OSAllocatedUnfairLock(initialState: Work())
    let partials: AsyncStream<String>
    private let partialsIn: AsyncStream<String>.Continuation

    init(steps: Steps, beforeSteps: @escaping @Sendable () async -> Void = {}, afterInputsClosed: @escaping @Sendable () async -> Void = {}) {
        self.steps = steps
        self.beforeSteps = beforeSteps
        self.afterInputsClosed = afterInputsClosed
        let made = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(1))
        partials = made.stream
        partialsIn = made.continuation
    }

    var acceptedFrames: Int { frames.accepted }
    func append(_ frame: TapFrame) { frames.offer(frame) }
    func endAudio() { frames.close() }
    func cancel() { settle(.cancelled) }

    func result() async -> RunEnd {
        for await end in outcome.stream { return end }
        return .cancelled
    }

    /// 終わりを決める、ただ1つの入口。最初の1つだけが通る
    private func settle(_ end: RunEnd) {
        let first: (Bool, Task<Void, Never>?) = work.withLock { w in
            if w.ended { return (false, nil) }
            w.ended = true
            return (true, w.task)
        }
        guard first.0 else { return }
        outcome.offer(end, thenClose: true)
        partialsIn.finish()
        frames.close()
        if case .finished = end { return }
        stopWorkOnce()
    }

    /// 子の処理を取り消し、認識器を止める依頼を、1回だけ出す（子の終わりを待たない）。失敗が分かった時と、結果が決まった時の両方から呼ばれる
    private func stopWorkOnce() {
        let (go, task) = work.withLock { w -> (Bool, Task<Void, Never>?) in
            if w.stopped { return (false, nil) }
            w.stopped = true
            return (true, w.task)
        }
        guard go else { return }
        task?.cancel()
        let steps = self.steps
        Task.detached { await steps.cancelNow() }
    }

    func begin() {
        work.withLock { w in
            guard !w.begun, !w.ended else { return }
            w.begun = true
            w.task = Task.detached { [self] in await self.run() }
        }
    }

    private func run() async {
        await beforeSteps()
        let work = self.work
        guard !work.withLock({ $0.ended }) else { return }
        let inputs = FrameGate<Steps.Input>(limit: 200)
        let senderFinished = OSAllocatedUnfairLock(initialState: false)
        let steps = self.steps, frames = self.frames, partialsIn = self.partialsIn, afterClosed = self.afterInputsClosed
        await withTaskGroup(of: Result<String?, any Error>.self) { group in
            // 送り役: 音を変換して入力の列へ積む。閉じるのは、ここで明示する（閉じた後に、試験の待ちを挟むため）
            group.addTask {
                var sent: Result<String?, any Error> = .success(nil)
                if !work.withLock({ $0.ended }) {
                    do {
                        let converter = steps.makeConverter()
                        for await frame in frames.stream {
                            if frames.lost { throw SpeechFailure.failed(Self.lostText) }
                            for input in try converter.convert(frame) {
                                guard inputs.offer(input) == .accepted else { throw SpeechFailure.failed(Self.lostText) }
                            }
                        }
                        if frames.lost { throw SpeechFailure.failed(Self.lostText) }
                        for input in try converter.flush() {
                            guard inputs.offer(input) == .accepted else { throw SpeechFailure.failed(Self.lostText) }
                        }
                        senderFinished.withLock { $0 = true }   // ふつうに終わった。閉じる前に知らせる
                    } catch {
                        self.settle(.failed(Self.message(of: error)))   // 送り役の理由は、入力を閉じる前に結果として決める（段が何を投げても、この理由が勝つ）
                        sent = .failure(error)
                    }
                }
                inputs.close()
                await afterClosed()
                return sent
            }
            // 進め役: 認識を進める。終わりまで読まずに返ったら失敗
            group.addTask {
                guard !work.withLock({ $0.ended }) else { return .success(nil) }
                let tracked = TrackedInputs(base: inputs.stream, senderFinished: senderFinished, isClosed: { inputs.isClosed })
                do {
                    try await steps.analyze(tracked)
                    guard tracked.readToEnd.withLock({ $0 }) else { throw SpeechFailure.failed("") }
                    return .success(nil)
                } catch {
                    return .failure(error)
                }
            }
            // 読み役: 結果を区間ごとに組み立て、途中の文字を出す
            group.addTask {
                guard !work.withLock({ $0.ended }) else { return .success(nil) }
                let transcript = OSAllocatedUnfairLock(initialState: VoiceTranscript())
                do {
                    try await steps.readResults { piece in
                        let shown: String? = transcript.withLock { t in t.apply(piece) ? t.shown : nil }
                        guard let shown else { throw SpeechFailure.failed("") }
                        partialsIn.yield(shown)
                    }
                    return .success(transcript.withLock { $0.confirmed })
                } catch {
                    return .failure(error)
                }
            }
            var text = ""
            var childFailure: String?
            for await child in group {
                switch child {
                case .success(let confirmed):
                    if let confirmed { text = confirmed }
                case .failure(let error):
                    // 段の失敗は、その場では決めない。入力を止めて送り役を終わらせ、送り役の理由（変換の失敗など）が先にあれば、それを採る
                    childFailure = childFailure ?? Self.message(of: error)
                    frames.close()
                    stopWorkOnce()   // 子を止める（結果は、送り役の理由を見てから決める）
                }
            }
            if let childFailure { settle(.failed(childFailure)) }   // 送り役が理由を決めていれば、ここは通らない（先に決まっている）
            settle(.finished(text))   // 3つとも、ふつうに終わった時だけ
        }
    }

    /// 失敗の文: 認識の文はそのまま、自分で取り消した時の CancellationError は空、OS のエラーは理由の文（今と同じ）
    private static func message(of error: any Error) -> String {
        if let failure = error as? SpeechFailure {
            switch failure {
            case .noAudio: return ""
            case .failed(let text): return text
            }
        }
        if error is CancellationError { return "" }
        return error.localizedDescription
    }
}
