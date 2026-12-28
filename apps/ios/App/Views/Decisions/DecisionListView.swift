import SwiftUI
import IkesuFeatures

/// 判断待ちの一覧。並びは DecisionsPanelModel.rows のとおり。押すと詳細を開く。
struct DecisionListView: View {
    let panel: DecisionsPanelModel
    /// 広い幅は、パネルの地（列の地）の上に一覧を置く。地を外し、行は1段明るい地にする（上の帯と同じ段）
    var wide: Bool = false

    var body: some View {
        let rows = panel.rows
        List {
            if let note = panel.disconnectedNote {
                Section {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .listRowBackground(Color.clear.background(TestMark(id: "mark.decisions.noteclear")))   // 押せる物に見えない（注記は、判断待ちの行の箱の中に入れない）
                }
            }
            if rows.isEmpty {
                ContentUnavailableView("判断待ちはありません", systemImage: "checkmark.circle")
                    .listRowBackground(Color.clear.background(TestMark(id: "mark.decisions.emptyclear")))   // 押せる物に見える箱にしない（0件の文だけを置く）
            } else {
                ForEach(indexedRows(rows)) { keyed in
                    Button {
                        panel.open(id: keyed.row.id)
                    } label: {
                        HStack {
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
                            Image(systemName: "chevron.right")
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)   // 読み上げに「進む」を混ぜない（行の題・場所・質問だけを読む）
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("decisions.row.\(keyed.row.id)")
                    .modifier(WideRowBackground(wide: wide))
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(wide ? .hidden : .automatic)
    }

    private func indexedRows(_ rows: [DecisionsPanelModel.Row]) -> [IndexedRow] {
        rows.enumerated().map { IndexedRow(index: $0.offset, row: $0.element) }
    }
}

/// 広い幅の行の地（1段明るい地）。狭い幅は今の地のまま
private struct WideRowBackground: ViewModifier {
    let wide: Bool

    func body(content: Content) -> some View {
        if wide {
            content.listRowBackground(Color(uiColor: .tertiarySystemBackground).background(TestMark(id: "mark.decisions.rowbox")))
        } else {
            content
        }
    }
}

/// ForEach 用。並びの番号と id を組にして見分ける（PC の値で id が重なっても、行が入れ替わらない）
struct IndexedRow: Identifiable {
    let index: Int
    let row: DecisionsPanelModel.Row
    var id: String { "\(index)\u{0}\(row.id)" }
}
