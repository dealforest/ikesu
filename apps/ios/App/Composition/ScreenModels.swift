import SwiftUI
import IkesuCore
import IkesuLink
import IkesuFeatures
/// 画面のモデル（ScreenView に渡す11個）の入れ物。**作るのは IkesuApp.init だけで、1回だけ**（AppModel を作ったすぐ後）。RootView・ScreenView は受け取るだけ。
/// 場面（UIScene）が作り直されて RootView が新しくなっても、モデルも、モデルが init の中でする app.register も増えない
@MainActor final class ScreenModels {
    let screen: ScreenModel
    let keys: ExtraKeysModel
    let input: InputLineModel
    let native: NativeUiModel
    let files: FileSendModel
    let panel: DecisionsPanelModel
    let viewer: ViewerModel
    let voice: VoiceModel
    let touch: TerminalInteractionModel
    let settings: SettingsModel
    let pairing: PairingModel
    /// 📎 の選択（追加のキーの .pickFile）を出す入口。選ぶ画面の状態は ScreenView の @State にあるので、画面が入れる
    var onAttachment: (() -> Void)?
    /// 📎・選ぶ画面の状態は ScreenView の @State にあるので、画面が入れる（onAttachment と同じ入れ方。新しい画面が入れ直す。外さない）
    var pickBusy: (() -> Bool)?
    /// モデルが「出す」と決めたが、iOS がまだ出していない物（画面の出し方の隙間を埋める）
    var frontBusy: Bool {
        viewer.hasContent || native.shownID != nil || touch.menu != nil || touch.paneText != nil || (pickBusy?() ?? false)
    }

    /// probe: 動画の確かめ（試験では作り物を入れる。既定は本物）
    init(app: AppModel, probe: any VideoProbing = AVVideoProbe()) {
        screen = ScreenModel(app: app)
        keys = ExtraKeysModel(app: app)
        input = InputLineModel(app: app, keys: keys)
        native = NativeUiModel(app: app)
        files = FileSendModel(app: app)
        panel = DecisionsPanelModel(app: app)
        viewer = ViewerModel(app: app, probe: probe)
        voice = VoiceModel(app: app)
        touch = TerminalInteractionModel(app: app)
        settings = SettingsModel(app: app)
        pairing = PairingModel(app: app)
        // 追加のキーの送る・🎤・📎 は、ここでつなぐ（1回だけ）。.paste はモデルが自分で行うので、ここには来ない
        keys.onAction = { [weak self] action in self?.keyAction(action) }
        // 巡回が、文字にしている最中の質問を自動で開かないように、声の持ち主を読む入口を入れる（panel は voice より先に作るので、ここで入れる）
        panel.voiceOwner = { [weak self] in self?.voice.owner }
    }

    /// 追加のキーの1回の動作を、送る先へ渡す（⏎ は入力欄の送信、🎤 は声の入力、📎 は画面の選ぶ入口）
    private func keyAction(_ action: ExtraKeyAction) {
        switch action {
        case .submit: input.submit()
        case .voice: startVoice()
        case .pickFile: onAttachment?()
        case .paste: break
        }
    }

    /// 🎤 を押した時の入口（入力欄の横のボタンと、追加のキーの 🎤 が使う）。戻る文字は入力欄へ入れる
    func startVoice() {
        voice.startForScreen(restoreToInputLine: { [input] text in
            input.restore(text)
            AccessibilityNotification.Announcement("音声を入力欄の末尾に追加しました").post()   // 話した中身は読まない（追記された事だけ知らせる）
        })
    }
}
