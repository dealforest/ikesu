import SwiftUI
@testable import Ikesu
import IkesuFeatures

/// PC の一覧のシートと、その次の段（「PC を追加」「接続情報で追加」）を、試験の窓に載せる形。QR のカメラの画面は無く、時計は本物

extension MachineListSheet {
    /// 登録を使わない試験の用（登録のモデルは、ここで作る）
    @MainActor init(app: AppModel, screen: ScreenModel, settings: SettingsModel, input: InputLineModel, voice: VoiceModel) {
        self.init(app: app, screen: screen, settings: settings, input: input, voice: voice, pairing: PairingModel(app: app),
                  qrPreview: nil, clock: ContinuousClock())
    }
}

/// 「PC を追加」のページから始まる段（一覧の代わりは空の面）。app.openAddMachine() で開いてある時に、ページが出る
struct AddMachinePage: View {
    let app: AppModel
    let settings: SettingsModel
    let pairing: PairingModel
    var qrPreview: (any QRPreviewProviding)?
    var body: some View {
        MachineSheetPages(app: app, settings: settings, pairing: pairing, qrPreview: qrPreview, clock: ContinuousClock()) { Color.clear }
    }
}

/// 「接続情報で追加」のページ（帯のある形）
struct ManualAddPage: View {
    let settings: SettingsModel
    let pairing: PairingModel
    var body: some View {
        NavigationStack { ManualAddView(settings: settings, pairing: pairing, clock: ContinuousClock()) }
    }
}
