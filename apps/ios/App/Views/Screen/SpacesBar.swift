import SwiftUI
import IkesuFeatures

/// スペースの一覧が開いている間、下の入力欄とキーの場所に重ねる2つのボタン（PC・設定）。
/// 一覧の間は文字を打たないので、入力欄の代わりに出す。盆の高さは入力欄とキーが決めたまま（高さが変わると、PC の画面の行数まで変わるため）。
/// 識別子: screen.spaces.machines（PC の一覧）・screen.spaces.settings（設定）
struct SpacesBar: View {
    let machineName: String
    let onMachines: () -> Void
    let onSettings: () -> Void

    /// ボタンの高さの上限。キーの段を開いていて盆が高い時に、間延びさせない
    static let maxHeight: CGFloat = 60

    var body: some View {
        HStack(spacing: 8) {
            button("PC", detail: "\(machineName) につないでいます", image: "desktopcomputer", id: "screen.spaces.machines", action: onMachines)
            button("設定", detail: "文字・声・鍵", image: "gearshape", id: "screen.spaces.settings", action: onSettings)
        }
        .padding(.vertical, 6)
        .frame(maxHeight: Self.maxHeight)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TestMark(id: "mark.screen.spaces.bar"))
    }

    private func button(_ title: String, detail: String, image: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: image).imageScale(.large).accessibilityHidden(true)
                // 説明の行は、2行が入る時だけ出す（低い場所・大きい文字では、題だけ）
                ViewThatFits(in: .vertical) {
                    VStack(alignment: .leading, spacing: 1) {
                        titleText(title)
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    titleText(title)
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 40, maxHeight: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.2), in: .rect(cornerRadius: GlassShape.note))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...ExtraKeyButton.largestType)   // 下の段のキーと同じ上限
        .accessibilityLabel(title)
        .accessibilityIdentifier(id)
        .background(TestMark(id: "mark.\(id)"))
    }

    private func titleText(_ title: String) -> some View {
        Text(title).font(.callout.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7)
    }
}
