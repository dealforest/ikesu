import SwiftUI
import IkesuFeatures

/// 重ねて出すもの（ビューア = fullScreenCover、取得中の表示、一時の知らせ）を出す修飾。**同じものを、RootView（.root）・パネルの中身（.panel）・設定の中身（.settings）の3か所に付ける**。
/// 出すのは app.overlayHost == host のときだけ（3つのうち、いつも多くて1つ。.waiting の間はどれも出さない）。開くかどうかの判断（取得の状態を見てビューアを開く所）は、ここには置かない（ViewerModel が、取得の状態を直接受ける）。
/// **ビューアの中身の .onDisappear に、閉じる・止める・消す処理を書かない**（閉じる処理は、Binding.presented の closed の1か所。iPad では、全画面の選ぶ画面を閉じた直後に、ビューアが「出た → 消えた → 出た」になることがある）
struct OverlayPresenter: ViewModifier {
    let app: AppModel
    let viewer: ViewerModel
    let host: OverlayHost
    /// 今この場所で重ねている物（取得の表示・知らせ）の高さ。余白を付ける前の VStack の高さ（0 = 重ねていない）
    @State private var stackedHeight = 0.0
    /// .fullScreenCover(isPresented: .presented({ OverlayPresenter.presentsViewer(host: host, current: app.overlayHost, hasContent: viewer.hasContent) }, closed: { viewer.close() })) 。**出す・出さないは、この presentsViewer だけで決める**（置き場所が替わると、前の場所が false を書く。その時は presentsViewer が false なので、閉じない）
    func body(content: Content) -> some View {
        let showing = app.overlayHost == host
        content
            .fullScreenCover(isPresented: .presented(
                { Self.presentsViewer(host: host, current: app.overlayHost, hasContent: viewer.hasContent) },
                closed: { viewer.close() })) {
                ViewerHost(viewer: viewer).followsSystemAppearance(app)
            }
            // 固定した回答のバーの高さの分だけ、上へ上げる（バーに隠れないように）。バーが無ければ 0
            .overlayPreferenceValue(AnswerBarHeight.self, alignment: .bottom) { bar in
                // .root の知らせは、端末の下の端（ScreenView+Status）に出す。ここで重ねるのは .panel と .settings だけ
                if showing && host != .root {
                    NoticeLayer(app: app, host: host)
                        .onGeometryChange(for: Double.self) { $0.size.height } action: { stackedHeight = $0 }
                        .padding()
                        .padding(.bottom, bar)
                }
            }
            .onChange(of: showing) { _, now in if !now { stackedHeight = 0 } }
            // 重ねている物の高さを、中身（本文）へ渡す。今この場所が出している時だけ書き、ほかは外側の値をそのまま通す（内側の .panel が、.root の値を 0 で消さないため）
            .transformEnvironment(\.noticeHeight) { value in
                if showing { value = stackedHeight }
            }
    }
    /// このホストが、今ビューアを出すか（純粋な関数。試験が直接呼ぶ）。hasContent には viewer.hasContent を渡す（出すものか、開けなかった理由のどちらかがある）
    static func presentsViewer(host: OverlayHost, current: OverlayHost, hasContent: Bool) -> Bool {
        host == current && hasContent
    }
}
