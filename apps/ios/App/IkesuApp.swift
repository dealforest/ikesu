import SwiftUI
import IkesuFeatures

/// アプリの入口（段9の形）。保存先を用意できれば AppModel と画面のモデルを1回だけ作って RootView を出す。できなければ、接続もモデルも作らずにエラーの画面を出す。
@main struct IkesuApp: App {
    @State private var model: AppModel?
    @State private var models: ScreenModels?   // 画面のモデル。init で、AppModel を作ったすぐ後に1回だけ作る（model が nil なら nil）
    @State private var startupError: String?
    private let cover: PrivacyCoverWindow

    init() {
        PlainTyping.shared.start()
        LocalNotifications.shared.install()   // 通知の委譲先は、保存先の準備より前に入れる（通知の操作を、ここで受けられるように）
        let cover = PrivacyCoverWindow()
        self.cover = cover
        do {
            let deps = try Live.dependencies(cover: cover)
            let app = AppModel(deps)
            let models = ScreenModels(app: app)
            // 外から開く入口が、端末の前に何か出ているかを見る（起動の配線で1回だけ入れる。外さない）
            app.frontBusy = { [cover, models] in FrontSurface.presenting(besides: cover.window) || models.frontBusy }
            OutsideEntry.openDecisions = { [weak app] in app?.requestDecisionsFromOutside() }
            OutsideEntry.snooze = { [weak app] in await app?.reminders.snoozed() }
            OutsideEntry.fired = { [weak app] in app?.reminders.fired() }
            _model = State(initialValue: app)
            _models = State(initialValue: models)
        } catch {
            // 設計 6.7 の文を先頭に置き、その後に短いエラーの文を続ける（設計は「エラーの短い文を出す」と書く）
            _startupError = State(initialValue: "\(Self.startupFailureSentence)\n\(String(describing: error))")
        }
    }

    private static let startupFailureSentence = "保存先を用意できませんでした。端末の空き容量を確かめて、アプリを起動し直してください"

    var body: some Scene {
        WindowGroup {
            if let model, let models {
                RootView(app: model, cover: cover, models: models)
            } else {
                StartupErrorView(message: startupError ?? Self.startupFailureSentence)
            }
        }
    }
}
