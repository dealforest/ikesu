import SwiftUI
import IkesuFeatures
/// ペインの文字のシートの中身（model.paneText の joined を選べる文字で出し、ボタン「折り返しをつないでコピー」「画面の改行を残してコピー」= model.copyPaneText(raw:)）。出すのは ScreenView の、ただ1つの短いシート。ここは部品だけ。
struct PaneTextSheet: View {
    let model: TerminalInteractionModel
    var body: some View {
        NavigationStack {
            content
                .navigationTitle("ペインの文字")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(role: .close) { model.closePaneText() }
                            .accessibilityIdentifier("paneText.close")
                    }
                }
        }
        .background(TestMark(id: "mark.screen.paneText"))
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
            Button("折り返しをつないでコピー") { model.copyPaneText(raw: false) }
            Button("画面の改行を残してコピー") { model.copyPaneText(raw: true) }
        }
        .padding()
    }
}
