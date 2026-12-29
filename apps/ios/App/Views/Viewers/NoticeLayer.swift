import SwiftUI
import IkesuFeatures

/// 取得中の表示と、一時の知らせを、置き場所（app.overlayHost == host）の時だけ出す。置き場所ごとに持ち主は1つ。
/// `.root` は端末の下の端（ScreenView+Status の重ね）に置き、`.panel`・`.settings` は OverlayPresenter が重ねる。
/// `.root` の知らせは端末の上に重なるので、下の部品へ触れを通さない（ToastView・MediaProgressView の注釈）
/// `lowArea`: 低い場所（横の iPhone など）。文字の上限を、下の段と同じ accessibility1 にする。`wide` は端末の幅が 600 以上で、その時だけ取得中を1行にして知らせと横に並べる
struct NoticeLayer: View {
    let app: AppModel
    let host: OverlayHost
    var lowArea = false
    var wide = false
    /// 端末がとても低い（100pt 未満）。取得中を1行にして上下の余白を 0 にし、幅が 600 未満で取得中が出ている時は、知らせを描かない（取得中を優先する）
    var tight = false
    /// 知らせの面が、下の部品へ触れを通すか。端末の上（.root）だけは通さない（触れを PC へ届けない）
    static func passesTouches(host: OverlayHost) -> Bool { host != .root }
    var body: some View {
        if app.overlayHost == host {
            let row = lowArea && (wide || tight)
            let fetching: Bool = { if case .fetching = app.media.state { return true } else { return false } }()
            let showToast = !(tight && !wide && fetching)
            AnyLayout(row ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 8))) {
                MediaProgressView(app: app, row: row, tight: tight)
                if showToast { ToastView(app: app, passesTouches: Self.passesTouches(host: host)) }
            }
            .dynamicTypeSize(lowArea ? ...DynamicTypeSize.accessibility1 : ...DynamicTypeSize.accessibility5)
        }
    }
}
