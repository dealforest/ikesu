import SwiftUI
import IkesuFeatures

/// PC の一覧の節。名前・指紋・状態の文と、「外す」。外すかの確認は SettingsView の alert（モデルの removal）
struct MachineListView: View {
    let settings: SettingsModel

    var body: some View {
        if settings.rows.isEmpty {
            Text("まだ登録した PC はありません。")
                .foregroundStyle(.secondary)
        }
        ForEach(settings.rows) { row in
            VStack(alignment: .leading, spacing: 4) {
                Text(row.name)
                    .font(.body)
                    .accessibilityIdentifier("settings.machine.\(row.name)")
                Text(row.fingerprint)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.primary)   // 指紋は、PC の端末と見比べる物なので濃く
                Text(row.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("外す", role: .destructive) { settings.askRemove(id: row.id) }
                    .accessibilityIdentifier("settings.delete.\(row.name)")
            }
            // 横はじき: 全幅では消さない（確認の alert を通るまで消えない）
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("外す", role: .destructive) { settings.askRemove(id: row.id) }
            }
        }
    }
}
