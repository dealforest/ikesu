#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import Foundation
import IkesuFeatures

/// 試験用の文字起こし。準備は、いつも券を出す（許可は聞かない）。結果は <IKESU_HOOK_DIR>/speech の中身（設計 9.4）。ファイルが無ければ、失敗として投げる（空の文字で聞き取れなかったことにしない）
@MainActor final class HookSpeech: SpeechRecognizing {
    private let directory: URL?
    init(directory: URL?) { self.directory = directory }
    func prepare() async -> SpeechReadiness { .ready(HookTicket(directory: directory)) }
    func installModel() async throws {}
}

/// 試験用の券。start は何もしない。結果は、今の stop() と同じ中身
@MainActor final class HookTicket: PreparedSpeech, SpeechRecording {
    private let directory: URL?
    init(directory: URL?) { self.directory = directory }
    func start(onEvent: @escaping @MainActor (SpeechEvent) -> Void) throws -> any SpeechRecording { self }   // 何もしない
    func discard() {}
    func stopAudio() {}
    func result() async throws -> String {
        guard let dir = directory else { throw SpeechFailure.failed("試験用の文字起こしの場所が無い") }
        let file = dir.appendingPathComponent("speech")
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw SpeechFailure.failed("試験用の文字起こしの値が無い")
        }
        do {
            return try String(contentsOf: file, encoding: .utf8)
        } catch {
            throw SpeechFailure.failed("試験用の文字起こしの値を読めない")
        }
    }
    func cancel() {}
}
#endif
