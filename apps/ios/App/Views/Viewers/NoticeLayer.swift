import SwiftUI
import IkesuFeatures

/// 取得中の表示と、一時の知らせを、置き場所（app.overlayHost == host）の時だけ出す。置き場所ごとに持ち主は1つ。
/// `.root` は端末の下の端（ScreenView+Status の重ね）に置き、`.panel`・`.settings` は OverlayPresenter が重ねる。
/// `.root` の知らせは端末の上に重なるので、下の部品へ触れを通さない（ToastView・MediaProgressView の注釈）
struct NoticeLayer: View {
    let app: AppModel
    let host: OverlayHost
    var body: some View {
        if app.overlayHost == host {
            VStack(spacing: 8) {
                MediaProgressView(app: app)
                ToastView(app: app, passesTouches: host != .root)
            }
        }
    }
}
