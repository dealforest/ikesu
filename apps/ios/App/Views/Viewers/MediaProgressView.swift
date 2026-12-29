import SwiftUI
import IkesuLink
import IkesuFeatures

/// 取得中の表示（設計 7.7。「安全に取得中」と進み具合、「キャンセル」= app.media.cancelCurrent()）。app.media.state が .fetching の間だけ出す。置くのは OverlayPresenter だけ
/// `row`: 1行に並べる（低い場所で、幅が十分な時だけ）。縦と横は AnyLayout で切り替え、「キャンセル」の部品は作り直さない
struct MediaProgressView: View {
    let app: AppModel
    var row = false
    /// 上下の余白を 0 にし、ボタンの 44pt だけにする（端末がとても低い時。NoticeForm が決める）
    var flat = false
    var body: some View {
        if case .fetching(let origin, let received, let total) = app.media.state {
            AnyLayout(row ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 4))) {
                Text(origin.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 8) {
                    Text(Self.progressText(received: received, total: total))
                        .accessibilityIdentifier("mediaProgress.text")
                        .font(.footnote)
                        .lineLimit(row ? 1 : nil)   // 1行の時だけ切る。縦の時は、キャンセルに幅を譲って折り返す
                        .layoutPriority(0)
                    Spacer(minLength: 0)
                    Button { app.media.cancelCurrent() } label: {
                        Text("キャンセル")
                            .lineLimit(1)                              // 取り消しの言葉は、切らず・折らずに出す
                            .fixedSize()
                            .dynamicTypeSize(...DynamicTypeSize.accessibility1)   // 文字の上限は、ボタンの中だけ accessibility1（これより大きくても、ここは上がらない）
                            .borderedTouchLabel()
                    }
                    .buttonStyle(.bordered)
                    .contentShape(.rect)   // 当たりを、枠の四辺まで広げる（標準の当たりは文字の周りだけ）
                    .layoutPriority(1)     // 幅が足りない時は、進みの文字を先に縮める（「キャンセル」を切らない）
                    .background(TestMark(id: "mark.mediaProgress.cancel"))
                    .accessibilityIdentifier("mediaProgress.cancel")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, flat ? 0 : (row ? 6 : 12))
            .noticeSurface()
            .contentShape(.rect)
            .onTapGesture { }   // 面を押しても、下の端末（PC）へ届けない（端末の上に出る時）
            .background(TestMark(id: "mark.media.progress"))
        }
    }
    /// 2行目の文。合計が分かる前（0）は % を出さない（0 で割らない）
    static func progressText(received: Int64, total: Int64) -> String {
        guard total > 0 else { return "安全に取得中" }
        let percent = min(100, Int((Double(received) * 100 / Double(total)).rounded(.down)))
        return "安全に取得中 \(percent)%"
    }
}
