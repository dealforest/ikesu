import SwiftUI
import IkesuFeatures

/// 判断待ちの一覧。並びは DecisionsPanelModel.rows のとおり。押すと詳細を開く。
struct DecisionListView: View {
    let panel: DecisionsPanelModel
    /// 広い幅は、パネルの地（列の地）の上に一覧を置く。地を外し、行は1段明るい地にする（上の帯と同じ段）
    var wide: Bool = false
    /// 今の時刻（ms）。空けておくと、パネルの時計を使う（試験だけ、進められる時計を入れる）
    var nowMs: (() -> Int64)? = nil

    private var clock: () -> Int64 {
        if let nowMs { return nowMs }
        return { panel.nowMs() }
    }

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
                // 全部つながっている時は確認の印、つながっていない PC がある時は、つながらない印（同じ判定を、注記とも共有する）
                ContentUnavailableView(panel.emptyNote, systemImage: panel.disconnectedNote == nil ? "checkmark.circle" : "wifi.slash")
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
                                placeAndMeta(keyed.row)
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

    /// 場所の行と、右端の「経った時間」「書きかけ」。入らない時（大きな文字）は下の行へ折れる（切らない）。場所の文は全文のまま
    @ViewBuilder private func placeAndMeta(_ row: DecisionsPanelModel.Row) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                placeText(row)
                Spacer(minLength: 8)
                meta(row)
            }
            VStack(alignment: .leading, spacing: 4) {
                placeText(row)
                meta(row)
            }
        }
    }

    @ViewBuilder private func placeText(_ row: DecisionsPanelModel.Row) -> some View {
        if !row.place.isEmpty {
            Text(row.place)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    /// 経った時間（作成時刻が無い行には出さない）と、書きかけの印（色だけに頼らず、鉛筆の印と文字で出す）
    @ViewBuilder private func meta(_ row: DecisionsPanelModel.Row) -> some View {
        if let createdMs = row.createdMs {
            DecisionAgeText(createdMs: createdMs, nowMs: clock)
        }
        if let note = row.note {
            Label(note, systemImage: "pencil")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("decisions.row.note")
                .background(TestMark(id: "mark.decisions.row.note"))
        }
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
