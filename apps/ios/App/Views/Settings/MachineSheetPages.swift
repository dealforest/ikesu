import SwiftUI
import IkesuFeatures

/// PC の一覧のシートの段: 一覧（root）→「PC を追加」→「接続情報で追加」。
/// **段の並びは、1つの値（path）で渡す**。段の中でさらに navigationDestination(isPresented:) を入れ子にすると、SwiftUI が段の組み立てと描き直しを終わりなくくり返し、固まる（iOS 27.0 で測った）。
/// 「PC を追加」を出しているかは app.ui.addingMachine（入口は AppModel の1つ）。その次の段を出しているかは、ここだけが持つ（登録が始まった時・「PC を追加」が閉じた時に消える）
struct MachineSheetPages<Root: View>: View {
    let app: AppModel
    let settings: SettingsModel
    let pairing: PairingModel
    let qrPreview: (any QRPreviewProviding)?   // カメラの画面を持つ読み取り（本物だけ）
    let clock: any Clock<Duration>
    @ViewBuilder let root: Root
    @State private var manualShown = false

    enum Page: Hashable { case add, manual }

    /// 今の段の並び。戻った知らせは、モデルの今の値と比べて、今出している段だけを閉じる
    private var path: Binding<[Page]> {
        Binding(
            get: { app.ui.addingMachine ? (manualShown ? [.add, .manual] : [.add]) : [] },
            set: { pages in
                if manualShown, !pages.contains(.manual) { manualShown = false }
                if app.ui.addingMachine, !pages.contains(.add) { app.closeAddMachine() }
            })
    }

    var body: some View {
        NavigationStack(path: path) {
            root
                .navigationDestination(for: Page.self) { page in
                    switch page {
                    case .add:
                        AddMachineView(settings: settings, pairing: pairing, qrPreview: qrPreview, clock: clock) { manualShown = true }
                    case .manual:
                        ManualAddView(settings: settings, pairing: pairing, clock: clock)
                    }
                }
        }
        .onChange(of: pairing.inProgress) { _, on in if on { manualShown = false } }   // QR の登録の画面を隠さない
        .onChange(of: app.ui.addingMachine) { _, on in if !on { manualShown = false } }
    }
}
