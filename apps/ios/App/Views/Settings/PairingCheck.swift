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
    /// 押せるようになるまでの時間を測る時計（本物の時計・試験の時計）
    let clock: any Clock<Duration>
    @AccessibilityFocusState private var titleFocused: Bool
    /// 指紋を、押せるようになる時間の分だけ見せた後の指紋。指紋が替わると、新しい指紋の分が過ぎるまで押せない
    @State private var readyFor: String?

    /// 面が出てから、この時間の間は肯定を受けない。「追加」の連打の2打目が、出たばかりの面の肯定に当たり、指紋を見ないまま登録されるのを防ぐ
    static let settleDelay: Duration = .milliseconds(600)

    /// 今の指紋を、押せるまで見せ終えたか。替わった直後は、古い指紋の印が残っていても false
    private var ready: Bool { readyFor == fingerprint }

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
                    FingerprintText(fingerprint: fingerprint)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(fingerprint)   // 読み上げは全文を一つの要素で
                        .accessibilityIdentifier("pairing.check.fingerprint")
                }
                Text(note).font(.footnote).foregroundStyle(.secondary)
                Button {
                    if ready { onConfirm() }
                } label: {
                    Text(confirmTitle)
                        .frame(maxWidth: .infinity)
                        .foregroundStyle(ready ? Color.onAccent : Color.secondary)   // 押せない間は、文字を地の上で読める色にする
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)   // 画面の主役の大きさ（枠を含めて約 50）
                .disabled(!ready)      // 指紋を見せ終えるまで、押せない（押しても何も起きない）
                .accessibilityIdentifier(confirmID)
                .background(TestMark(id: "mark.pairing.check.confirm"))
            }
            .padding()
        }
        .clipped()   // 帯の下へ潜った中身は描かない。帯の取り消しのボタンが透けて、題と重なるため
        .task(id: fingerprint) {
            // 指紋が替わったら、いったん押せなくして、新しい指紋の分だけ待つ
            readyFor = nil
            guard (try? await clock.sleep(for: Self.settleDelay)) != nil else { return }
            readyFor = fingerprint
        }
        .onAppear { titleFocused = true }
    }
}

/// 指紋の文字。1行に入ればそのまま1行。入らない時（最大の文字）は、組の半分ずつの2行にする（指紋は目で比べる物なので、最後の組だけ次の行に落とさない）
private struct FingerprintText: View {
    let fingerprint: String

    var body: some View {
        let groups = fingerprint.split(separator: ":").map(String.init)
        let half = groups.count / 2
        let first = groups.prefix(half).joined(separator: ":") + ":"
        let second = groups.dropFirst(half).joined(separator: ":")
        ViewThatFits(in: .horizontal) {
            Text(fingerprint)
                .font(.body.monospaced())
                .lineLimit(1)
                .textSelection(.enabled)
            VStack(alignment: .leading, spacing: 0) {
                Text(first)
                    .font(.body.monospaced())
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .textSelection(.enabled)
                Text(second)
                    .font(.body.monospaced())
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .textSelection(.enabled)
            }
        }
        .foregroundStyle(.primary)
        .fixedSize(horizontal: false, vertical: true)
    }
}
