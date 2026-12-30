import SwiftUI
import IkesuFeatures

/// PC の一覧のシートの段: 一覧（root）→「PC を追加」→「接続情報で追加」。
/// **段の並びは、1つの値（path）で渡す**。段の中でさらに navigationDestination(isPresented:) を入れ子にすると、SwiftUI が段の組み立てと描き直しを終わりなくくり返し、固まる（iOS 27.0 で測った）。
/// どの段まで出しているかは、app.ui の addingMachine・addingManually（入れる口は AppModel）。**この部品には持たせない**: 幅が変わって判断待ちのシートが先に出ると、このシートは一度作り直されるので、照合の途中の段が失われる
struct MachineSheetPages<Root: View>: View {
    let app: AppModel
    let settings: SettingsModel
    let pairing: PairingModel
    let qrPreview: (any QRPreviewProviding)?   // カメラの画面を持つ読み取り（本物だけ）
    let clock: any Clock<Duration>
    @ViewBuilder let root: Root

    enum Page: Hashable { case add, manual }

    /// 今の段の並び。戻った知らせは、モデルの今の値と比べて、今出している段だけを閉じる
    private var path: Binding<[Page]> {
        Binding(
            get: { app.ui.addingMachine ? (app.ui.addingManually ? [.add, .manual] : [.add]) : [] },
            set: { pages in
                if app.ui.addingManually, !pages.contains(.manual) { app.setManualAddShown(false) }
                if app.ui.addingMachine, !pages.contains(.add) { app.closeAddMachine() }
            })
    }

    var body: some View {
        NavigationStack(path: path) {
            root
                .navigationDestination(for: Page.self) { page in
                    switch page {
                    case .add:
                        AddMachineView(settings: settings, pairing: pairing, qrPreview: qrPreview, clock: clock) { app.setManualAddShown(true) }
                    case .manual:
                        ManualAddView(settings: settings, pairing: pairing, clock: clock)
                    }
                }
        }
        .onChange(of: pairing.inProgress) { _, on in if on { app.setManualAddShown(false) } }   // QR の登録の画面を隠さない
    }
}
