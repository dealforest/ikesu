import SwiftUI
import IkesuFeatures

/// 判断待ちの一覧。並びは DecisionsPanelModel.rows のとおり。押すと詳細を開く。
struct DecisionListView: View {
    let panel: DecisionsPanelModel

    var body: some View {
        let rows = panel.rows
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let note = panel.disconnectedNote {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if rows.isEmpty {
                    Text("判断待ちはありません")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                ForEach(indexedRows(rows)) { keyed in
                    Button {
                        panel.open(id: keyed.row.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(keyed.row.heading)
                                .font(.headline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if !keyed.row.place.isEmpty {
                                Text(keyed.row.place)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            if let question = keyed.row.questionLabel {
                                Text(question)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("decisions.row.\(keyed.row.id)")
                }
            }
            .padding()
        }
    }

    private func indexedRows(_ rows: [DecisionsPanelModel.Row]) -> [IndexedRow] {
        rows.enumerated().map { IndexedRow(index: $0.offset, row: $0.element) }
    }
}

/// ForEach 用。並びの番号と id を組にして見分ける（PC の値で id が重なっても、行が入れ替わらない）
struct IndexedRow: Identifiable {
    let index: Int
    let row: DecisionsPanelModel.Row
    var id: String { "\(index)\u{0}\(row.id)" }
}
