import SwiftUI
import IkesuFeatures

/// 判断待ちのパネルの、エラーの帯（広い幅も狭い幅も同じ物）。「送信中だった回答が PC に届いたか分かりません」などを出す。
/// 狭い幅では safeAreaInset で下の一覧・本文の上に付くので、帯の地は不透明にし（後ろの文字を透かさない）、下に境目の線を引く。
/// 文の高さは測って決める。文が `limit`（パネルの高さの3分の1）より長い時だけ、文を ScrollView に入れて中を動かす。
/// 「閉じる」は文の外に固定する。`place` は試験の目印を分ける（"list" / "detail"）。
struct PanelBanner: View {
    let app: AppModel
    let place: String
    /// パネルの高さの3分の1。0 なら、まだ測っていない（制限なし）
    var limit: CGFloat = 0
    @State private var textHeight: CGFloat = 0

    var body: some View {
        if let banner = app.ui.banner {
            VStack(spacing: 0) {
                // 長い文（送る）は最初の行を上にそろえる。短い文は、文の1行目と「閉じる」の文字の下の線をそろえる
                HStack(alignment: limit > 0 && textHeight > limit ? .top : .firstTextBaseline) {
                    message(banner.text)
                    Button { app.dismissBanner() } label: {
                        Text("閉じる").borderedTouchLabel()   // 当たりを 44 以上に（枠を含めて。標準の当たりは文字の周りだけ）
                    }
                    .buttonStyle(.bordered)
                    .contentShape(.rect)
                    .accessibilityIdentifier("decisions.banner.close")
                        .background(TestMark(id: "mark.decisions.banner.close"))
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                Divider()
            }
            .background(Color(uiColor: .secondarySystemBackground), ignoresSafeAreaEdges: .top)
            .background(TestMark(id: "mark.decisions.banner.\(place)"))
        }
    }

    /// 文。測るまでの1コマと、短い文は、そのまま出す（空けない・跳ねない）。長い文だけ、上限の高さの中で動かす
    @ViewBuilder private func message(_ text: String) -> some View {
        let line = Text(text)
            .font(.footnote)
            .foregroundStyle(Color.danger)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("decisions.banner")
            .background(TestMark(id: "mark.decisions.banner.text"))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { textHeight = $0 }
        if limit > 0, textHeight > limit {
            ScrollView { line }
                .id(text)   // 文が替わったら、先頭から（前の文の送った位置を残さない）
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: limit)
        } else {
            line
        }
    }
}
