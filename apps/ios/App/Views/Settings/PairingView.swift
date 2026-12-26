import SwiftUI
import IkesuFeatures

/// QR で登録している間の表示。接続している間は、待ちの印。PC に打つ6桁は、見せるだけ（ボタンは「やめる」だけ）
struct PairingView: View {
    let pairing: PairingModel

    var body: some View {
        VStack(spacing: 20) {
            switch pairing.step {
            case .confirmSAS(let digits):
                Text("PC の端末に、次の6桁を打ってください。")
                    .multilineTextAlignment(.center)
                Text(grouped(digits))
                    .font(.system(size: 44, weight: .semibold, design: .monospaced))
                    .accessibilityIdentifier("pairing.sas")
                Text("打つと登録が終わります。")
                    .foregroundStyle(.secondary)
            default:
                ProgressView()
            }
            Button("やめる") { pairing.cancel() }
        }
        .padding()
    }

    /// 6桁を、3桁ずつに分ける
    private func grouped(_ digits: String) -> String {
        "\(digits.prefix(3)) \(digits.dropFirst(3))"
    }
}
