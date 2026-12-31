import SwiftUI
import IkesuFeatures

/// 「登録した PC の指紋」の段（設定の「鍵の管理」から）。PC の名前と鍵の指紋を並べる。切り替え・外す・並べ替えは、PC の一覧（MachineListSheet）だけが持つ
struct MachineFingerprintsView: View {
    let settings: SettingsModel

    var body: some View {
        List {
            if settings.rows.isEmpty {
                Text("まだ登録した PC はありません。")
                    .foregroundStyle(.secondary)
                    .background(TestMark(id: "mark.settings.machines.empty"))
            }
            ForEach(settings.rows) { row in
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.name)
                        .accessibilityIdentifier("settings.machine.\(row.name)")
                    Text(row.fingerprint)
                        .font(.footnote.monospaced())   // 指紋は、PC の端末と見比べる物なので濃く
                        .accessibilityIdentifier("settings.machine.fingerprint.\(row.name)")
                        .background(TestMark(id: "mark.settings.machine.fingerprint", text: row.fingerprint))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .navigationTitle("登録した PC の指紋")
        .navigationBarTitleDisplayMode(.inline)
    }
}
