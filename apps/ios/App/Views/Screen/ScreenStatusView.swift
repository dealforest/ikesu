import SwiftUI
import IkesuCore
/// 見せられないときの文言と、そのボタン（設計 6.7 の表）。出す所（中央か帯か）は、置く側が決める。文とボタンは、渡された Result のとおり
/// 識別子: screen.status（文）・screen.statusAction（ボタン）。中央でも帯でも、同じ名前
struct ScreenStatusView: View {
    let result: ScreenStatus.Result
    let onAction: (ScreenStatus.Button) -> Void
    var body: some View {
        VStack(spacing: 8) {
            Text(result.text)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("screen.status")
            if let title = Self.title(for: result.button) {
                Button(title) {
                    onAction(result.button)
                }
                .accessibilityIdentifier("screen.statusAction")
            }
        }
        .frame(maxWidth: .infinity)
        .padding()
    }

    /// ボタンの文（設計 6.7 の表の「ボタン」の列）。.none は出さない
    static func title(for button: ScreenStatus.Button) -> String? {
        switch button {
        case .none: return nil
        case .openSettings: return "設定を開く"
        case .addMachine: return "PC を追加"
        case .unlock: return "顔・指紋で開く"
        case .resume: return "顔・指紋で操作再開"
        case .reopen: return "開き直す"
        }
    }
}
