import SwiftUI
import IkesuFeatures
/// ペインの文字のシートの中身（model.paneText の joined を選べる文字で出し、ボタン「すべてコピー」「元のままコピー」= model.copyPaneText(raw:)）。出すのは ScreenView の、ただ1つの短いシート。ここは部品だけ。
struct PaneTextSheet: View {
    let model: TerminalInteractionModel
    var body: some View {
        content.background(TestMark(id: "mark.screen.paneText"))
    }

    /// 中身（目印は、この外側に付ける）
    private var content: some View {
        VStack(spacing: 12) {
            ScrollView {
                Text(model.paneText?.joined ?? "")
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            Button("すべてコピー") { model.copyPaneText(raw: false) }
            Button("元のままコピー") { model.copyPaneText(raw: true) }
            Button("閉じる", role: .cancel) { model.closePaneText() }
        }
        .padding()
    }
}
