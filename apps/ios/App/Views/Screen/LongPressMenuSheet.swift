import SwiftUI
import IkesuCore
import IkesuFeatures
/// 長押しのメニューの中身（出すのは ScreenView の、ただ1つの短いシート。ここは部品だけ）。
/// model.menu の items を、上から順にボタンで並べる。押すと model.choose(item)。いちばん下に「やめる」= model.dismissMenu()。
struct LongPressMenuSheet: View {
    let model: TerminalInteractionModel
    var body: some View {
        List {
            ForEach(Array((model.menu?.items ?? []).enumerated()), id: \.offset) { _, item in
                row(item)
            }
            Button("やめる", role: .cancel) { model.dismissMenu() }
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
