#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import Foundation
import IkesuFeatures

/// 試験用の文字起こし。stop() は <IKESU_HOOK_DIR>/speech の中身を返す（設計 9.4）。ファイルが無ければ、失敗として投げる（空の文字で聞き取れなかったことにしない）
@MainActor final class HookSpeech: SpeechRecognizing {
    private let directory: URL?
    init(directory: URL?) { self.directory = directory }
    var isAvailable: Bool { true }
    func requestAccess() async -> Bool { true }
    func start() throws {}   // 何もしない
    func stop() async throws -> String {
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
