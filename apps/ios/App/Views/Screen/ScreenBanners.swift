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
            }
            .accessibilityLabel("閉じる")
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .background(TestMark(id: "mark." + identifier))
    }
}
