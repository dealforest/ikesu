import SwiftUI
import IkesuFeatures

/// 重ねて出すもの（ビューア = fullScreenCover、取得中の表示、一時の知らせ）を出す修飾。**同じものを、RootView（.root）・パネルの中身（.panel）・設定の中身（.settings）の3か所に付ける**。
/// 出すのは app.overlayHost == host のときだけ（3つのうち、いつも多くて1つ。.waiting の間はどれも出さない）。開くかどうかの判断（取得の状態を見てビューアを開く所）は、ここには置かない（RootView の1か所）。
/// **ビューアの中身の .onDisappear に、閉じる・止める・消す処理を書かない**（閉じる処理は、Binding.presented の closed の1か所。iPad では、全画面の選ぶ画面を閉じた直後に、ビューアが「出た → 消えた → 出た」になることがある）
struct OverlayPresenter: ViewModifier {
    let app: AppModel
    let viewer: ViewerModel
    let host: OverlayHost
    /// .fullScreenCover(isPresented: .presented({ OverlayPresenter.presentsViewer(host: host, current: app.overlayHost, hasContent: viewer.hasContent) }, closed: { viewer.close() })) 。**出す・出さないは、この presentsViewer だけで決める**（置き場所が替わると、前の場所が false を書く。その時は presentsViewer が false なので、閉じない）
    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: .presented(
                { Self.presentsViewer(host: host, current: app.overlayHost, hasContent: viewer.hasContent) },
                closed: { viewer.close() })) {
                ViewerHost(viewer: viewer)
            }
            .overlay(alignment: .bottom) {
                if app.overlayHost == host {
                    VStack(spacing: 8) {
                        MediaProgressView(app: app)
                        if let text = app.ui.toast {
                            Text(text)
                                .padding(8)
                                .background(.thinMaterial, in: Capsule())
                        }
                    }
                    .padding()
                }
            }
    }
    /// このホストが、今ビューアを出すか（純粋な関数。試験が直接呼ぶ）。hasContent には viewer.hasContent を渡す（出すものか、開けなかった理由のどちらかがある）
    static func presentsViewer(host: OverlayHost, current: OverlayHost, hasContent: Bool) -> Bool {
        host == current && hasContent
    }
}
