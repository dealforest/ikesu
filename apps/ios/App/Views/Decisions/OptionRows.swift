import SwiftUI
import IkesuCore
import IkesuFeatures

/// 選択肢の一覧。行の並びは DecisionPresentation.optionRows のとおり（画面で並べ替えない）。
/// group の行は、行のタップで今出ている選択肢を選び、横の「選択肢を開く」で、行の下に組の選択肢を開く。
struct OptionRows: View {
    let detail: DecisionDetailModel
    let rows: [OptionRow]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(indexedRows) { keyed in
                optionRow(keyed.row)
            }
        }
    }

    private var indexedRows: [IndexedOptionRow] {
        rows.enumerated().map { IndexedOptionRow(index: $0.offset, row: $0.element) }
    }

    @ViewBuilder
    private func optionRow(_ row: OptionRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Button {
                    detail.toggle(option: row.id)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.heading)
                            .font(.body)
                            .fontWeight(row.checked ? .semibold : .regular)
                        if !row.supplement.isEmpty {
                            Text(row.supplement)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!detail.canEdit)
                .accessibilityIdentifier("decisions.option.\(row.id)")
                .accessibilityAddTraits(row.checked ? .isSelected : [])
                if let group = row.group {
                    Button("選択肢を開く") {
                        detail.toggleGroup(group)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!detail.canEdit)
                    .accessibilityIdentifier("decisions.group.\(group)")
                }
            }
            if let group = row.group, detail.openGroup == group {
                ForEach(row.choices) { choice in
                    Button(choice.text) {
                        detail.choose(group: group, option: choice.id)
                    }
                    .buttonStyle(.bordered)
                    .disabled(!detail.canEdit)
                    .padding(.leading, 16)
                    .accessibilityIdentifier("decisions.groupChoice.\(choice.id)")
                }
            }
        }
    }
}

/// ForEach 用。並びの番号と id を組にして見分ける（PC の値で id が重なっても、行が入れ替わらない）
struct IndexedOptionRow: Identifiable {
    let index: Int
    let row: OptionRow
    var id: String { "\(index)\u{0}\(row.id)" }
}
