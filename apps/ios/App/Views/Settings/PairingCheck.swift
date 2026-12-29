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
    /// 今の時刻。既定は実際の時計（試験だけ、箱に入れた時計を渡して、窓の中・外を決まった時刻で確かめる）
    var now: @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }
    @AccessibilityFocusState private var titleFocused: Bool
    /// この照合の面が出た時刻（別の照合に替わった時も計り直す）
    @State private var shownAt: ContinuousClock.Instant?

    /// 面が出てから、この時間の間は肯定を受けない。「追加」の連打の2打目が、出たばかりの面の肯定に当たり、指紋を見ないまま登録されるのを防ぐ
    static let settleDelay: Duration = .milliseconds(600)

    /// 肯定を受けてよいか。面が出ていない（時刻が無い）・出てから settleDelay に満たない時は受けない
    static func mayConfirm(shownAt: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> Bool {
        guard let shownAt else { return false }
        return shownAt.duration(to: now) >= settleDelay
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(title)
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($titleFocused)
                // 名前は項目名と値を1つの要素に読ませる（読み上げは「PC の名前、A」）。指紋は選べるので、組にしない
                VStack(alignment: .leading, spacing: 4) {
                    Text("PC の名前").font(.footnote).foregroundStyle(.secondary)
                    Text(name).font(.body)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("pairing.check.name")
                VStack(alignment: .leading, spacing: 4) {
                    Text("鍵の指紋").font(.footnote).foregroundStyle(.secondary)
                    Text(fingerprint)
                        .font(.body.monospaced())
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("pairing.check.fingerprint")
                }
                Text(note).font(.footnote).foregroundStyle(.secondary)
                Button {
                    if Self.mayConfirm(shownAt: shownAt, now: now()) { onConfirm() }
                } label: {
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
        .onAppear {
            titleFocused = true
            shownAt = now()
        }
        .onChange(of: fingerprint) { shownAt = now() }
    }
}
