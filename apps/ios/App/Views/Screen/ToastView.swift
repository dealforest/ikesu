import SwiftUI
import IkesuFeatures
/// 一時の知らせ（ui.toast）。出すだけで、消すのは AppModel（時計も AppModel）。識別子: screen.toast
struct ToastView: View {
    let app: AppModel
    var body: some View {
        if let text = app.ui.toast {
            Text(text)
                .font(.callout)
                .lineLimit(3)                 // 長くても3行まで（超えたら「…」。読み上げは全文のまま）
                .minimumScaleFactor(0.7)      // 入らない時は、先に文字を縮める
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .noteSurface()
                .allowsHitTesting(false)      // 下の1行（🎤・⏎）を、知らせの下でも押せるように
                .accessibilityIdentifier("screen.toast")
                .background(TestMark(id: "mark.screen.toast"))
        }
    }
}
