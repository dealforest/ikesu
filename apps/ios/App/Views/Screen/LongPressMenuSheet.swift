import SwiftUI
import IkesuCore
import IkesuFeatures
/// 長押しのメニューの中身（出すのは ScreenView の、ただ1つの短いシート。ここは部品だけ）。
/// model.menu の items を、上から順にボタンで並べる。押すと model.choose(item)。やめるは題の帯の閉じるボタン（model.dismissMenu()）。
struct LongPressMenuSheet: View {
    let model: TerminalInteractionModel
    var body: some View {
        NavigationStack {
            List {
                ForEach(Array((model.menu?.items ?? []).enumerated()), id: \.offset) { i, item in
                    row(item).background(TestMark(id: "mark.lp.row.\(i)"))
                }
            }
            .contentMargins(.top, 8, for: .scrollContent)
            .navigationTitle("ペインの操作")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { model.dismissMenu() }
                        .accessibilityLabel("やめる")
                        .accessibilityIdentifier("termMenu.cancel")
                }
            }
        }
    }

    /// 項目のボタン。識別子は、アプリ内で開く・右クリックの2つだけに付ける（UI テストが押す）
    @ViewBuilder private func row(_ item: LongPressItem) -> some View {
        switch item {
        case .openMedia:
            button(item).accessibilityIdentifier("termMenu.openInApp")
        case .rightClick:
            button(item).accessibilityIdentifier("termMenu.rightClick")
        default:
            button(item)
        }
    }

    private func button(_ item: LongPressItem) -> some View {
        Button(LongPressMenu.title(item)) { model.choose(item) }
    }
}
