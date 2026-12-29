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
    var body: some View {
        if app.overlayHost == host {
            let row = lowArea && wide
            AnyLayout(row ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 8))) {
                MediaProgressView(app: app, row: row)
                ToastView(app: app, passesTouches: host != .root)
            }
            .dynamicTypeSize(lowArea ? ...DynamicTypeSize.accessibility1 : ...DynamicTypeSize.accessibility5)
        }
    }
}
