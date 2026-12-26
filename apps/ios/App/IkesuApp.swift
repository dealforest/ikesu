import SwiftUI
import IkesuFeatures

/// アプリの入口（段9の形）。保存先を用意できれば AppModel を1回だけ作って RootView を出す。できなければ、接続もモデルも作らずにエラーの画面を出す。
@main struct IkesuApp: App {
    @State private var model: AppModel?
    @State private var startupError: String?
    private let cover: PrivacyCoverWindow

    init() {
        PlainTyping.shared.start()
        let cover = PrivacyCoverWindow()
        self.cover = cover
        do {
            let deps = try Live.dependencies(cover: cover)
            _model = State(initialValue: AppModel(deps))
        } catch {
            // 設計 6.7 の文を先頭に置き、その後に短いエラーの文を続ける（設計は「エラーの短い文を出す」と書く）
            _startupError = State(initialValue: "\(Self.startupFailureSentence)\n\(String(describing: error))")
        }
    }

    private static let startupFailureSentence = "保存先を用意できませんでした。端末の空き容量を確かめて、アプリを起動し直してください"

    var body: some Scene {
        WindowGroup {
            if let model {
                RootView(app: model, cover: cover)
            } else {
                StartupErrorView(message: startupError ?? Self.startupFailureSentence)
            }
        }
    }
}
