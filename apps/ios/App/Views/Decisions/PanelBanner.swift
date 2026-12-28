import SwiftUI
import IkesuFeatures

/// 判断待ちのパネルの、エラーの帯（広い幅も狭い幅も同じ物）。「送信中だった回答が PC に届いたか分かりません」などを出す。
/// 狭い幅では safeAreaInset で下の一覧・本文の上に付くので、帯の地は不透明にし（後ろの文字を透かさない）、下に境目の線を引く。
/// 文が長い時は、高さを 260pt までにして、中を動かせるようにする（「閉じる」は、いつも押せる）。
struct PanelBanner: View {
    let app: AppModel

    var body: some View {
        Group {
            if let banner = app.ui.banner {
                VStack(spacing: 0) {
                    HStack(alignment: .top) {
                        ScrollView {
                            Text(banner.text)
                                .font(.footnote)
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityElement(children: .combine)
                                .accessibilityIdentifier("decisions.banner")
                        }
                        .fixedSize(horizontal: false, vertical: true)   // 短い文は文の高さだけ（空けない）
                        .frame(maxHeight: 260)                           // 長い文は、窓の3分の1（約 800pt の窓で 260）まで。中は動かす
                        Button("閉じる") { app.dismissBanner() }
                            .buttonStyle(.bordered)
                            .background(TestMark(id: "mark.decisions.banner.close"))
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 6)
                    Divider()
                }
                .background(Color(uiColor: .secondarySystemBackground), ignoresSafeAreaEdges: .top)
                .background(TestMark(id: "mark.decisions.banner"))
            }
        }
    }
}
