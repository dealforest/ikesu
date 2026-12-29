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
    }

    private var text: String { arrival.line(readable: app.connections.canReadBody(source: arrival.source)) }

    private var line: some View {
        Text(text)
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var openButton: some View {
        Button {
            panel.openFromArrival(serial: arrival.serial, blocked: blockedNow())
        } label: {
            Text("開く").borderedTouchLabel()
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("screen.arrivalOpen")
        .background(TestMark(id: "mark.screen.arrivalOpen", text: "開く"))
    }
}
