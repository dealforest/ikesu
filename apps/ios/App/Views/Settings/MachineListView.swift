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
                    .foregroundStyle(.secondary)
                Text(row.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("外す", role: .destructive) { settings.askRemove(id: row.id) }
                    .accessibilityIdentifier("settings.delete.\(row.name)")
            }
        }
    }
}
