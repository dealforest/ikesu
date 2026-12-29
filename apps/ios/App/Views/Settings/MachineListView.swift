import SwiftUI
import IkesuFeatures

/// PC の一覧の節。名前・指紋・状態の文を、幅いっぱいに出す。外すのは、行を左へはじいて出る「外す」だけ（確認は removalAlert が出す）
struct MachineListView: View {
    let settings: SettingsModel

    var body: some View {
        if settings.rows.isEmpty {
            Text("まだ登録した PC はありません。")
                .foregroundStyle(.secondary)
        }
        ForEach(settings.rows) { row in
            info(row)
                .frame(maxWidth: .infinity, alignment: .leading)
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
}
