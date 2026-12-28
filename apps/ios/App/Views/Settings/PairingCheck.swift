import SwiftUI

/// 照合の面（QR と貼り付けで共通）。題・PC の名前・鍵の指紋（等幅・全文・選べる・.primary）・文・肯定の1つ。取り消しは、呼ぶ側が帯の左に置く
struct PairingCheck: View {
    let title: String
    let name: String
    let fingerprint: String
    let note: String
    let confirmTitle: String
    let confirmID: String
    let onConfirm: () -> Void
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(title)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($titleFocused)
                VStack(alignment: .leading, spacing: 4) {
                    Text("PC の名前").font(.footnote).foregroundStyle(.secondary)
                    Text(name).font(.body)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("鍵の指紋").font(.footnote).foregroundStyle(.secondary)
                    Text(fingerprint)
                        .font(.body.monospaced())
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(note).font(.footnote).foregroundStyle(.secondary)
                Button(action: onConfirm) {
                    Text(confirmTitle)
                        .frame(maxWidth: .infinity)
                        .foregroundStyle(Color.onAccent)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)   // 画面の主役の大きさ（枠を含めて約 50）
                .accessibilityIdentifier(confirmID)
                .background(TestMark(id: "mark.pairing.check.confirm"))
            }
            .padding()
        }
        .onAppear { titleFocused = true }
    }
}
