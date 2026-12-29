import SwiftUI
import IkesuFeatures
/// 一時の知らせ（ui.toast）。出すだけで、消すのは AppModel（時計も AppModel）。識別子: screen.toast
/// `passesTouches`: true は、知らせの下の部品へ触れを通す（.panel・.settings の重ね。下の1行の 🎤・⏎ を押せるように）。
/// false は、知らせの面がタッチを受けて捨てる（.root。端末の上に重なるので、触れを PC へ届けない）
struct ToastView: View {
    let app: AppModel
    var passesTouches = true
    var body: some View {
        if let text = app.ui.toast {
            Text(text)
                .font(.callout)
                .lineLimit(3)                 // 長くても3行まで（超えたら「…」。読み上げは全文のまま）
                .minimumScaleFactor(0.7)      // 入らない時は、先に文字を縮める
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .noteSurface()
                .contentShape(.rect)
                .onTapGesture { }             // 触れを受けて捨てる（.root）。passesTouches のときは下で止める
                .allowsHitTesting(!passesTouches)   // 触れを通す時は、当たりを外す（下の部品が受ける）
                .accessibilityIdentifier("screen.toast")
                .background(TestMark(id: "mark.screen.toast"))
        }
    }
}
