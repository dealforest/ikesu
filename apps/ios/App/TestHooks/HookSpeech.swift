#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import AVFoundation
import Foundation
import IkesuCore
import IkesuFeatures
import os

// 試験用の OS の部品（設計 4章）。差し替えるのは OS の口（AnalyzerPlatform と RecognitionSteps）だけで、
// SpeechAnalyzerAdapter と TranscriptionRun は本物を通る。中身は <IKESU_HOOK_DIR> のファイル（設計 9.4）。
// ファイルが無い時の決まりは、4章の表のとおり（無い・空の時に、聞き取れなかったことにはしない）

/// 試験用の OS の部品。ファイルで、許可・モデル・中断を決める
@MainActor final class HookAnalyzerPlatform: AnalyzerPlatform {
    private let directory: URL?
    private var observers: [Int: Task<Void, Never>] = [:]
    private var lastObserver = 0

    init(directory: URL?) { self.directory = directory }

    /// ファイルの中身（前後の空白を除く）。ファイルが無い・読めない時は nil
    private func contents(_ name: String) -> String? {
        guard let directory else { return nil }
        guard let text = try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8) else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// speech.model の中身。ファイルが無ければ nil（取得してある扱い）
    private func modelState() -> String? { contents("speech.model") }

    // 通信しない・許可も聞かない。無い時は取得してある。installed 以外（missing・fail・それ以外）は取得が要る
    func modelStatus() async -> SpeechModelStatus {
        switch modelState() {
        case nil, "installed": return .installed
        default: return .missing
        }
    }

    func requestMicrophone() async -> Bool { contents("speech.mic") != "denied" }

    /// 中身が installed になるまで、状態を見て待つ（上限は無い。本物の取得にも上限は無い）。fail は直ちに投げる。取り消されたら CancellationError で抜ける
    func installModel() async throws {
        while true {
            try Task.checkCancellation()
            switch modelState() {
            case nil, "installed": return
            case "fail": throw SpeechFailure.failed("試験用のモデルの取得が失敗した")
            default: try await Task.sleep(for: .milliseconds(100))   // QR の準備と同じ間隔
            }
        }
    }

    func makePort() async throws -> any TranscriptionPort {
        TranscriptionRun(steps: HookRecognitionSteps(directory: directory))
    }

    func activateSession() throws {}
    func restoreSession() {}

    /// tap を覚える。音は、エンジンを始めた後に渡す（本物と同じ順）
    private var pendingTap: AudioTap?
    func installTap(_ tap: @escaping AudioTap) throws { pendingTap = tap }

    func removeTap() { pendingTap = nil }
    private var running = false
    var engineIsRunning: Bool { running }

    /// エンジンを始めた後に、無音の1つ分を1回渡す。speech.silent があれば、1つも渡さない（結果は、音が無かった扱い）
    func startEngine() throws {
        running = true
        guard contents("speech.silent") == nil, let tap = pendingTap else { return }
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600)!
        pcm.frameLength = 1_600
        tap(AVReadOnlyAudioPCMBuffer(copying: pcm), AVAudioTime(hostTime: 0))
    }
    func stopEngine() { running = false }

    /// speech.interrupt のファイルができたら、消してから、観測の閉包を呼ぶ（観測が付いている間だけ見る）
    func observeDeactivation(_ handler: @escaping @MainActor () -> Void) -> Int {
        lastObserver += 1
        let id = lastObserver
        observers[id] = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }   // 持ち主が消えたら、見張りも終わる
                if self.consumeInterruptFile() { handler() }
                try? await Task.sleep(for: .milliseconds(100))   // QR と同じ間隔で、状態を見る
            }
        }
        return id
    }

    func stopObserving(_ id: Int) {
        observers[id]?.cancel()
        observers[id] = nil
    }

    /// speech.interrupt を消す（消せたら true）
    private func consumeInterruptFile() -> Bool {
        guard let directory else { return false }
        let file = directory.appendingPathComponent("speech.interrupt")
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        do { try FileManager.default.removeItem(at: file) } catch { return false }
        return true
    }
}

/// 試験用の認識の4つの段。入力は数えるだけ。読み役は、始めに途中の文字を、入力の終わりの後に確定の区間を知らせる
struct HookRecognitionSteps: RecognitionSteps {
    typealias Input = Int
    private let directory: URL?
    /// 「入力が終わった」印。analyze が入力を読み終えたら閉じる。cancelNow でも閉じる（待っている読み役が戻る）
    private let inputsEnded: FrameGate<Int>
    /// 「最初の音が来た、または入力が終わった・取り消された」印。途中の文字は、この後に出す
    private let heard: FrameGate<Int>
    /// 音が1つでも来たか（来ないまま閉じたら、途中の文字は出さない）
    private let sawSound: OSAllocatedUnfairLock<Bool>
    private let cancelled: OSAllocatedUnfairLock<Bool>

    init(directory: URL?) {
        self.directory = directory
        inputsEnded = FrameGate<Int>(limit: 1)
        heard = FrameGate<Int>(limit: 1)
        sawSound = OSAllocatedUnfairLock(initialState: false)
        cancelled = OSAllocatedUnfairLock(initialState: false)
    }

    func makeConverter() -> FrameConverter<Int> {
        FrameConverter(convert: { _ in [1] }, flush: { [] })
    }

    /// 入力を最後まで読み、終わったら印を閉じる。取り消された後は、始めずに投げる（契約）
    func analyze(_ inputs: TrackedInputs<Int>) async throws {
        guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
        for await _ in inputs {
            if cancelled.withLock({ $0 }) { break }
            sawSound.withLock { $0 = true }
            heard.offer(1, thenClose: true)
        }
        heard.offer(0, thenClose: true)   // 音が来ないまま閉じた時も、読み役を戻す（途中の文字は出さない）
        inputsEnded.close()
    }

    /// 途中の文字（speech.partials の行の順）を知らせ、入力の終わりを待ってから、確定の区間を知らせる。取り消されたら投げる（作業を再開しない）
    func readResults(_ onPiece: @escaping @Sendable (VoicePiece) throws -> Void) async throws {
        guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
        // 途中の文字は、最初の音を受けてから（音が1つも来なければ、出さない）
        for await _ in heard.stream { break }
        guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
        if sawSound.withLock({ $0 }) {
            // 途中の文字は、入力が終わるまで見回る（行が増えた分だけ送る）。試験は、1つ目を画面で見てから2つ目を書き足せる
            let watch = Task { try await self.sendNewPartials(onPiece) }
            for await _ in inputsEnded.stream {}
            // 録音が止まった・取り消された後は、見回りを必ず止めてから進む（次の録音に前の行を混ぜない）。止め忘れても画面の試験では分からない。ここで必ず止める
            watch.cancel()
            do { try await watch.value } catch is CancellationError {}
        }
        guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
        // 確定: speech.segments（1行が i〜i+1 秒の1区間）が優先。無ければ speech（1区間）。どちらも無ければ、聞き取れなかったことにせず投げる
        if let segments = try contents("speech.segments") {
            for (i, line) in segments.split(separator: "\n", omittingEmptySubsequences: true).enumerated() {
                try onPiece(VoicePiece(text: String(line), start: Double(i), end: Double(i + 1), isFinal: true))
            }
            return
        }
        guard let whole = try contents("speech") else { throw SpeechFailure.failed("試験用の文字起こしの値が無い") }
        try onPiece(VoicePiece(text: whole, start: 0, end: nil, isFinal: true))
    }

    /// 取り消す。入力の印を閉じ、待っている読み役を戻す。以後に始まる段は、作業を始めずに投げる
    func cancelNow() async {
        cancelled.withLock { $0 = true }
        heard.offer(0, thenClose: true)
        inputsEnded.close()
    }

    /// 場所が無い・読めないと、投げる（今と同じ文）。ファイルが無ければ nil
    private func contents(_ name: String) throws -> String? {
        guard let directory else { throw SpeechFailure.failed("試験用の文字起こしの場所が無い") }
        let file = directory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            return try String(contentsOf: file, encoding: .utf8)
        } catch {
            throw SpeechFailure.failed("試験用の文字起こしの値を読めない")
        }
    }

    /// 途中の文字の見回り: 0.1 秒ごとに speech.partials を見て、前に送った行の数より増えた分だけ送る。取り消し・入力の終わりで抜ける
    private func sendNewPartials(_ onPiece: @escaping @Sendable (VoicePiece) throws -> Void) async throws {
        var sent = 0
        while !Task.isCancelled, !cancelled.withLock({ $0 }) {
            let all = try lines("speech.partials")
            while sent < all.count {
                guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
                try onPiece(VoicePiece(text: all[sent], start: 0, end: nil, isFinal: false))
                sent += 1
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// 行に分けたもの（空の行は除く）。ファイルが無ければ空
    private func lines(_ name: String) throws -> [String] {
        guard let text = try contents(name) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }
}
#endif
