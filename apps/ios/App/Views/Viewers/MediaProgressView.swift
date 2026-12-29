import SwiftUI
import IkesuLink
import IkesuFeatures

/// 取得中の表示（設計 7.7。「安全に取得中」と進み具合、「キャンセル」= app.media.cancelCurrent()）。app.media.state が .fetching の間だけ出す。置くのは OverlayPresenter だけ
struct MediaProgressView: View {
    let app: AppModel
    var body: some View {
        if case .fetching(let origin, let received, let total) = app.media.state {
            VStack(alignment: .leading, spacing: 4) {
                Text(origin.name)
                    .lineLimit(1)
                HStack {
                    Text(Self.progressText(received: received, total: total))
                        .accessibilityIdentifier("mediaProgress.text")
                        .font(.footnote)
                    Spacer()
                    Button { app.media.cancelCurrent() } label: {
                        Text("キャンセル").borderedTouchLabel()
                    }
                    .buttonStyle(.bordered)
                    .contentShape(.rect)   // 当たりを、枠の四辺まで広げる（標準の当たりは文字の周りだけ）
                    .background(TestMark(id: "mark.mediaProgress.cancel"))
                    .accessibilityIdentifier("mediaProgress.cancel")
                }
            }
            .padding(12)
            .noteSurface()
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
