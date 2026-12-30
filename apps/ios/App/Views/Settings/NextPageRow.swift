import SwiftUI

/// 次の段へ進む行（押すと、値を立てて段を出す。NavigationLink と同じ見た目）。行の全面が押せる
struct NextPageRow: View {
    let title: String
    var image: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if let image { Image(systemName: image).foregroundStyle(Color.accentColor).accessibilityHidden(true) }
                Text(title)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(.rect)
        }
        .foregroundStyle(.primary)
    }
}
