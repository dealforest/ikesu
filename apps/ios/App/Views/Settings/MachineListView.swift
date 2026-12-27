import SwiftUI
import IkesuFeatures

/// PC の一覧の節。名前・指紋・状態の文と、「外す」。外すかの確認は SettingsView の alert（モデルの removal）
struct MachineListView: View {
    let settings: SettingsModel
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        if settings.rows.isEmpty {
            Text("まだ登録した PC はありません。")
                .foregroundStyle(.secondary)
        }
        ForEach(settings.rows) { row in
            Group {
                if size.isAccessibilitySize {
                    // 文字が大きい時は、指紋を全部読めるように、「外す」は文の下に置く
                    VStack(alignment: .leading, spacing: 8) {
                        info(row)
                        removeButton(row)
                    }
                } else {
                    HStack(alignment: .center, spacing: 12) {
                        info(row)
                        Spacer(minLength: 8)
                        removeButton(row)   // 右端に置く
                    }
                }
            }
            // 横はじき: 全幅では消さない（確認の alert を通るまで消えない）
            // role は付けない（destructive だと、確認の前に行が畳まれて消えて見える）。色だけ赤
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("外す") { settings.askRemove(id: row.id) }
                    .tint(.red)
                    .accessibilityIdentifier("settings.swipeDelete.\(row.name)")
            }
        }
    }

    private func info(_ row: SettingsModel.Row) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(row.name)
                .font(.body)
                .accessibilityIdentifier("settings.machine.\(row.name)")
            Text(row.fingerprint)
                .font(.footnote.monospaced())
                .foregroundStyle(.primary)   // 指紋は、PC の端末と見比べる物なので濃く
                .accessibilityIdentifier("settings.machine.fingerprint.\(row.name)")
            Text(row.status)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    // 押せるのは「外す」の上だけ（行の文を触っても確認は出ない）。押せる大きさは 44pt 以上
    private func removeButton(_ row: SettingsModel.Row) -> some View {
        Button("外す", role: .destructive) { settings.askRemove(id: row.id) }
            .buttonStyle(.borderless)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
            .accessibilityIdentifier("settings.delete.\(row.name)")
    }
}
