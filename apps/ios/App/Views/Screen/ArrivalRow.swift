import SwiftUI
import IkesuFeatures

/// 開いている間に来た質問の、押せる知らせ（設計 6.7）。文と「開く」の1行。横に入らない時は、文の下に「開く」を置く。
/// 行はフォーカスを取らない（押した時だけ動く）。行の中の触れは、どこを押しても PC へ送らない（ToastView と同じく受けて捨てる）。
/// 押す時の `blocked` は、押した瞬間の値を `blockedNow` で取る（出した後に画面が変わっていても、今の値で止める）。
struct ArrivalRow: View {
    let app: AppModel
    let arrival: Arrival
    let panel: DecisionsPanelModel
    let blockedNow: () -> Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                line
                openButton
            }
            VStack(alignment: .leading, spacing: 8) {
                line
                openButton
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .noticeSurface()
        .contentShape(.rect)
        .onTapGesture { }   // 行の中の触れは受けて捨てる（「開く」以外は、何も送らない）
        .background(TestMark(id: "mark.screen.arrival", text: text))
        .background(SchemeMark(id: "mark.screen.arrival.scheme"))   // 行の配色（暗い窓の根の中で dark のまま、を試験で見る）
    }

    /// 「開く」ボタンの読み上げの名前（試験は、目印の文字でこれを見る）
    static let openLabel = "判断待ちを開く"

    private var text: String { arrival.line(readable: app.connections.canReadBody(source: arrival.source)) }

    /// 文は2行まで（長い見出しで、端末の広い範囲を覆わない。とても大きい文字でも2行。末尾は省く）
    private var line: some View {
        Text(text)
            .font(.callout)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var openButton: some View {
        Button {
            panel.openFromArrival(serial: arrival.serial, blocked: blockedNow())
        } label: {
            Text("開く").borderedTouchLabel()
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(Self.openLabel)
        .accessibilityInputLabels(["開く", Self.openLabel])   // 声の操作は、見えている「開く」でも、読み上げの名前でも動く
        .accessibilityIdentifier("screen.arrivalOpen")
        .background(TestMark(id: "mark.screen.arrivalOpen", text: Self.openLabel))
    }
}
