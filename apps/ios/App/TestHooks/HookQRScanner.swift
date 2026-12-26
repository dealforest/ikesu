#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import Foundation
import IkesuFeatures

/// 試験用の QR の読み取り。準備の結果は <IKESU_HOOK_DIR>/qr-readiness、読み取りの結果は <IKESU_HOOK_DIR>/qr（設計 9.4）
@MainActor final class HookQRScanner: QRScanning {
    private let directory: URL?
    private var generation = 0
    private var task: Task<Void, Never>?

    init(directory: URL?) { self.directory = directory }

    /// ファイルが無ければ ready。wait の間は返らず、0.1 秒ごとに読み直して、別の値に替わったらその値を返す
    func prepare() async -> QRReadiness {
        guard let dir = directory else { return .ready }
        let file = dir.appendingPathComponent("qr-readiness")
        while true {
            let text = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "ready"
            switch text {
            case "ready": return .ready
            case "unsupported": return .unsupported
            case "denied": return .denied
            default:
                do {
                    try await Task.sleep(for: .milliseconds(100))
                } catch {
                    // 試験の差し込みが取り消された（この型の利用は終わっている）。値を作らず、使えないとして返す
                    return .unsupported
                }
            }
        }
    }

    /// ファイルができたら、その中身を1回渡す。stop の後・次の start の後には届けない（世代で捨てる）
    func start(onText: @escaping @MainActor (String) -> Void, onFailure: @escaping @MainActor () -> Void) {
        stop()
        generation += 1
        let mine = generation
        guard let dir = directory else { return }
        let file = dir.appendingPathComponent("qr")
        task = Task { @MainActor [weak self] in
            while !Task.isCancelled, self?.generation == mine {
                if let text = try? String(contentsOf: file, encoding: .utf8) {
                    guard !Task.isCancelled, self?.generation == mine else { return }
                    onText(text)
                    return
                }
                do {
                    try await Task.sleep(for: .milliseconds(100))
                } catch {
                    return
                }
            }
        }
    }

    func stop() {
        generation += 1
        task?.cancel()
        task = nil
    }
}
#endif
