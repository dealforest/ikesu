import SwiftUI
import IkesuCore
import IkesuFeatures

/// 鍵がかかっている時の案内（「顔・指紋で開く」）
struct LockedNoteView: View {
    let app: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("中身と選択肢は、顔・指紋で開くと見えます。")
                .font(.body)
                .textSelection(.enabled)
            Button("顔・指紋で開く") { app.unlockTapped() }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("decisions.unlock")
        }
    }
}

/// 閲覧のみの帯。connected なら再開の案内を出す
struct ReadOnlyBannerView: View {
    let app: AppModel
    let connected: Bool
    let showsResumeButton: Bool
    /// 送らずに残した下書きの1行（閲覧のみの文の下）。無ければ出さない
    var draftKeptNote: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(connected ? "再接続しました（閲覧のみ）" : "回線が切れています · 再接続中（閲覧のみ）")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("decisions.readonly")
            if let draftKeptNote {
                Text(draftKeptNote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("decisions.draftKept")
            }
            if showsResumeButton {
                Button("顔・指紋で操作再開") { app.unlockTapped() }
                    .buttonStyle(.bordered)
            }
        }
    }
}
