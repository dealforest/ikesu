import SwiftUI
import IkesuFeatures

/// QR で登録している間の表示。接続している間は、待ちの印。PC に打つ6桁は、見せるだけ（押すボタンは無い。取り消しは帯の左の1つ）
struct PairingView: View {
    let pairing: PairingModel
    @AccessibilityFocusState private var sasFocused: Bool

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                switch pairing.step {
                case .confirmSAS(let digits):
                    Text("PC の端末に、次の6桁を打ってください。")
                        .multilineTextAlignment(.center)
                        .font(.body)
                        .accessibilityFocused($sasFocused)
                        .onAppear { sasFocused = true }   // 読み上げの焦点は、題（この文）へ移る
                    // 3桁ずつ。横に入らなければ、2行に分ける（大きな文字でも崩れない）
                    ViewThatFits(in: .horizontal) {
                        Text(grouped(digits))
                        VStack(spacing: 8) {
                            Text(String(digits.prefix(3)))
                            Text(String(digits.dropFirst(3)))
                        }
                    }
                    .font(.largeTitle.monospacedDigit().weight(.semibold))
                    // 6桁は1つの要素として読ませる（2行に割れても、読み上げは1回。1桁ずつ読む）
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(digits).speechSpellsOutCharacters())
                    .accessibilityIdentifier("pairing.sas")
                    Text("打つと登録が終わります。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                default:
                    ProgressView()
                }
            }
            .padding()
        }
    }

    /// 6桁を、3桁ずつに分ける
    private func grouped(_ digits: String) -> String {
        "\(digits.prefix(3)) \(digits.dropFirst(3))"
    }
}
