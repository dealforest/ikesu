import IkesuFeatures

/// 「使えない」を返す実装。音声の実装が入ったら、Live.speech() はそれを返す
@MainActor final class NoSpeech: SpeechRecognizing {
    /// 使えない（画面は、この値が false の間、音声の入力を出さない）
    var isAvailable: Bool { false }
    func requestAccess() async -> Bool { false }
    /// 録音を始めない（何もしない。投げない）
    func start() throws {}
    /// 録音していないので、空の文字（聞き取れなかった）を返す
    func stop() async throws -> String { "" }
    func cancel() {}
}

extension Live { @MainActor static func speech() -> any SpeechRecognizing { NoSpeech() } }
