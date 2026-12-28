import SwiftUI
import IkesuFeatures

/// 判断待ちのパネルの、エラーの帯（広い幅も狭い幅も同じ物）。「送信中だった回答が PC に届いたか分かりません」などを出す。
struct PanelBanner: View {
    let app: AppModel

    var body: some View {
        Group {
            if let banner = app.ui.banner {
                HStack(alignment: .top) {
                    Text(banner.text)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("decisions.banner")
                    Spacer()
                    Button("閉じる") { app.dismissBanner() }
                        .buttonStyle(.bordered)
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                .background(TestMark(id: "mark.decisions.banner"))
            }
        }
    }
}
