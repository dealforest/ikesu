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
            // 高さが足りない時だけ、候補を下へ行く: 文字を小さく → 5行 → 4行 → 3行 → 2行 → 1行（「…」で切る）。読み上げは全文のまま
            ViewThatFits(in: .vertical) {
                face(text, font: .callout, lines: nil)
                face(text, font: .footnote, lines: nil)
                face(text, font: .footnote, lines: 5)
                face(text, font: .footnote, lines: 4)
                face(text, font: .footnote, lines: 3)
                face(text, font: .footnote, lines: 2)
                face(text, font: .footnote, lines: 1)
            }
            .accessibilityIdentifier("screen.toast")
            .background(TestMark(id: "mark.screen.toast"))
        }
    }

    private func face(_ text: String, font: Font, lines: Int?) -> some View {
        Text(text)
            .font(font)
            .lineLimit(lines)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .noticeSurface()
            .contentShape(.rect)
            .onTapGesture { }             // 触れを受けて捨てる（.root）。passesTouches のときは下で止める
            .allowsHitTesting(!passesTouches)   // 触れを通す時は、当たりを外す（下の部品が受ける）
    }
}
