import SwiftUI

/// 保存先を用意できなかったときに、AppModel を作らずに出す画面（設計 6.7 の表の下）。ボタンは無い
struct StartupErrorView: View {
    let message: String
    var body: some View {
        Text(message)
            .multilineTextAlignment(.center)
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
