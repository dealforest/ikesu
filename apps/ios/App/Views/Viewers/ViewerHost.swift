import SwiftUI
import IkesuFeatures

/// ビューアの中身。出すものは viewer.presented で決まり、開けなかった理由（viewer.message）は文で出す。閉じるボタンは上の帯の1つだけ。
/// 出すものごとに、開く操作の番号を identity にして、別の物へ替わるときは前の実体（WKWebView・QLPreviewController など）を使い回さない。
/// 一時の知らせ（viewer.notice）は、ビューアの上に描く（app.showToast はビューアの裏に隠れるため使わない）。
struct ViewerHost: View {
    let viewer: ViewerModel
    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 12) {
                    content
                        .id(shownItem?.origin.openToken)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if let message = viewer.message {
                        Text(message)
                            .padding()
                            .accessibilityIdentifier("viewer.message")
                            .background(TestMark(id: "mark.viewer.message"))
                    }
                }
                .padding()
                if let notice = viewer.notice {
                    VStack {
                        Spacer()
                        Text(notice)
                            .padding(8)
                            .background(.thinMaterial, in: Capsule())
                            .padding(.bottom, 24)
                    }
                }
            }
            .foregroundStyle(.white)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // 閉じるは左上、残り時間は真ん中、共有は右上。取得した物が無い時（開けなかった理由だけ）は、残り時間と共有を出さない
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { viewer.close() }
                        .accessibilityIdentifier("viewer.close")
                }
                if let item = shownItem {
                    ToolbarItem(placement: .principal) {
                        Text(item.remaining)
                            .accessibilityIdentifier("viewer.remaining")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        ExportButton(viewer: viewer)
                            .frame(width: 44, height: 44)
                            .accessibilityIdentifier("viewer.share")
                    }
                }
            }
        }
    }

    /// 今出している項目（文だけの時は nil）
    private var shownItem: ViewerModel.Item? {
        switch viewer.presented {
        case .image(let item)?, .video(let item)?, .html(let item)?, .exportOnly(let item, _)?: return item
        case nil: return nil
        }
    }

    @ViewBuilder private var content: some View {
        switch viewer.presented {
        case .image(let item)?:
            ImagePreview(url: item.url)
                .accessibilityIdentifier("viewer.image")
        case .video(let item)?:
            VideoPlayerView(url: item.url)
        case .html(let item)?:
            HtmlViewer(item: item, viewer: viewer)
        case .exportOnly(_, let note)?:
            Text(note)
                .multilineTextAlignment(.center)
        case nil:
            EmptyView()
        }
    }
}
