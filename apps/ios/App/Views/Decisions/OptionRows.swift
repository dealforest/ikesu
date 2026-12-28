import SwiftUI
import IkesuCore
import IkesuFeatures

/// 選択肢の一覧。行の並びは DecisionPresentation.optionRows のとおり（画面で並べ替えない）。
/// group の行は、行のタップで今出ている選択肢を選び、横の「選択肢を開く」で、行の下に組の選択肢を開く。
struct OptionRows: View {
    let detail: DecisionDetailModel
    let rows: [OptionRow]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(indexedRows) { keyed in
                optionRow(keyed.row, index: keyed.index)
            }
        }
    }

    private var indexedRows: [IndexedOptionRow] {
        rows.enumerated().map { IndexedOptionRow(index: $0.offset, row: $0.element) }
    }

    @ViewBuilder
    private func optionRow(_ row: OptionRow, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // 並びは文字の大きさだけで決める（題や補足の長さでは決めない。ViewThatFits は1行の長さで測るため、長い題で縦になる）。
            // アクセシビリティの大きさの時だけ縦に並べ（5段とも）、それ以外は横（題は行の中で折り返す）
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
            layout { rowParts(row, index: index) }
            if let group = row.group {
                ForEach(Self.openChoices(row, openGroup: detail.openGroup)) { keyed in
                    Button {
                        detail.choose(group: group, option: keyed.choice.id)
                    } label: {
                        Text(keyed.choice.text).borderedTouchLabel()
                    }
                    .buttonStyle(.bordered)
                    .disabled(!detail.canEdit)
                    .accessibilityIdentifier("decisions.groupChoice.\(keyed.choice.id)")
                    .background(TestMark(id: "mark.groupchoice.\(index).\(keyed.index)"))
                    .padding(.leading, 16)
                }
            }
        }
    }

    /// 行の本体と、組の開閉（横並びと縦並びで、同じ中身を使う）
    @ViewBuilder
    private func rowParts(_ row: OptionRow, index: Int) -> some View {
        Button {
            detail.toggle(option: row.id)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.shownHeading(row))
                    .font(.body)
                    .fontWeight(row.checked ? .semibold : .regular)
                if !row.supplement.isEmpty {
                    Text(row.supplement)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!detail.canEdit)
        .accessibilityIdentifier("decisions.option.\(row.id)")
        .accessibilityAddTraits(row.checked ? .isSelected : [])
        .background(TestMark(id: "mark.option.\(index)", text: Self.shownHeading(row)))
        if let group = row.group {
            let title = Self.groupIsOpen(detail.openGroup, group) ? "選択肢を閉じる" : "選択肢を開く"
            Button {
                detail.toggleGroup(group)
            } label: {
                Text(title).borderedTouchLabel()
            }
            .buttonStyle(.bordered)
            .disabled(!detail.canEdit)
            .accessibilityIdentifier("decisions.group.\(group)")
            .background(TestMark(id: "mark.group.\(index)", text: title))
        }
    }
}

/// ForEach 用。並びの番号と id を組にして見分ける（PC の値で id が重なっても、行が入れ替わらない）
struct IndexedOptionRow: Identifiable {
    let index: Int
    let row: OptionRow
    var id: String { "\(index)\u{0}\(row.id)" }
}

/// ForEach 用。組の中の選択肢。並びの番号と id を組にして見分ける（見え方が同じ id が2つあっても、別の行）
struct IndexedOptionChoice: Identifiable {
    let index: Int
    let choice: OptionRow.Choice
    var id: String { "\(index)\u{0}\(choice.id)" }
}

extension OptionRows {
    /// 選択肢の行に出す見出し。印は見出しが持つ（ここで記号を足さない）。表示と目印（試験）が、同じ物を使う
    static func shownHeading(_ row: OptionRow) -> String { row.heading }

    /// 開いている組が、この組か（UTF-16 の並びで比べる。見え方が同じ別の組を、開いたことにしない）
    static func groupIsOpen(_ openGroup: String?, _ group: String) -> Bool {
        openGroup.map { ExactText($0) } == ExactText(group)
    }

    /// 組の中の選択肢を、並びの番号つきで並べる
    static func indexedChoices(_ row: OptionRow) -> [IndexedOptionChoice] {
        row.choices.enumerated().map { IndexedOptionChoice(index: $0.offset, choice: $0.element) }
    }

    /// 行の下に出す選択肢。この行の組が開いている時だけ、その組の選択肢を出す（組の行でなければ、何も出さない）
    static func openChoices(_ row: OptionRow, openGroup: String?) -> [IndexedOptionChoice] {
        guard let group = row.group, groupIsOpen(openGroup, group) else { return [] }
        return indexedChoices(row)
    }
}
