import SwiftUI
import IkesuCore
import IkesuLink
import IkesuFeatures

/// エラーの帯の1行（文と ×）。識別子は、呼ぶ側が決める（PC の画面と設定で違う）
struct ErrorBanner: View {
    let text: String
    let identifier: String
    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(text)
                .font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier(identifier)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .frame(width: 44, height: 44)   // 当たりを 44×44 にする（見た目の大きさと、帯の高さは、下の負の余白で変えない）
                    .contentShape(.rect)
                    .background(TestMark(id: "mark.close." + identifier))
            }
            .padding(-12)                   // 44 の当たりを、帯の中では 20 の幅として置く
            .accessibilityLabel("閉じる")
        }
        .padding(10)
        .noteSurface()
        .background(TestMark(id: "mark." + identifier))
    }
}
