import SwiftUI
import IkesuFeatures

/// ビューアの中身。出すものは viewer.presented で決まり、開けなかった理由（viewer.message）は文で出す。閉じるボタンは上の帯の1つだけ。
/// 出すものごとに、開く操作の番号を identity にして、別の物へ替わるときは前の実体（WKWebView・QLPreviewController など）を使い回さない。
/// 一時の知らせ（viewer.notice）は、ビューアの上に描く（app.showToast はビューアの裏に隠れるため使わない）。
struct ViewerHost: View {
    let viewer: ViewerModel
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        NavigationStack {
            ZStack {
                // 地は、いつも敷く。長押しのメニュー（半分の高さのシート）が閉じきる前に開くと、OS は全画面の重ねの地を透明にするので、敷かないと後ろの端末の文字が透ける。黒は、画像・動画の後ろだけ
                (isMedia ? Color.black : Color(uiColor: .systemBackground)).ignoresSafeArea()
                // 画像・動画・HTML は、画面の端まで使う（余白を付けると、拡大した画像がその内側で切れる）。余白は、文の側に付ける
                VStack(spacing: 12) {
                    content
                        .id(shownItem?.origin.openToken)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // 一時の知らせは、中身の下の流れの中に出す（動画の「音を出す」と重ならない）
                    if let notice = viewer.notice {
                        Text(notice)
                            .foregroundStyle(Color.primary)   // 地は明るい（noteSurface）。画像の時の白の文字を引き継がない
                            .padding(8)
                            .noteSurface()
                            .accessibilityIdentifier("viewer.notice")
                            .background(TestMark(id: "mark.viewer.notice"))
                            .padding(.horizontal)
                            .padding(.bottom, 8)
                    }
                    if let message = viewer.message {
                        Text(message)
                            .padding()
                            .accessibilityIdentifier("viewer.message")
                            .background(TestMark(id: "mark.viewer.message"))
                    }
                }
            }
            .foregroundStyle(isMedia ? .white : .primary)
            .navigationBarTitleDisplayMode(.inline)
            // 画像・動画は黒い帯と白い文字。ほかは、システムの地と文字（HTML・書き出しの説明・開けなかった理由）
            .toolbarColorScheme(isMedia ? .dark : colorScheme, for: .navigationBar)
            .toolbarBackground(isMedia ? Color.black : Color(uiColor: .systemBackground), for: .navigationBar)
            .toolbarBackgroundVisibility(isMedia ? .visible : .automatic, for: .navigationBar)
            .toolbar {
                // 閉じるは左上、残り時間は真ん中、共有は右上。取得した物が無い時（開けなかった理由だけ）は、残り時間と共有を出さない
                ToolbarItem(placement: .cancellationAction) {
                    // 題を渡さない（文字の「閉じる」にせず × にする）。読み上げの名前だけ日本語で付ける
                    Button(role: .close) { viewer.close() }
                        .accessibilityLabel("閉じる")
                        .accessibilityIdentifier("viewer.close")
                        .background(TestMark(id: "mark.viewer.close"))
                }
                if let item = shownItem {
                    ToolbarItem(placement: .principal) {
                        Text(item.remaining)
                            .accessibilityIdentifier("viewer.remaining")
                            .background(TestMark(id: "mark.viewer.remaining"))
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        ExportButton(viewer: viewer)
                            .frame(width: 44, height: 44)
                            .accessibilityIdentifier("viewer.share")
                    }
                }
            }
        }
        .background(FollowsOSScheme())
    }

    /// 画像・動画を出している間だけ true（黒い地と白い文字は、この時だけ使う）
    private var isMedia: Bool {
        switch viewer.presented {
        case .image(_)?, .video(_)?: return true
        case .html(_)?, .exportOnly(_, _)?, nil: return false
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
                .environment(\.colorScheme, .dark)   // 明るい設定の端末でも、画像の後ろは黒（QuickLook の地は、設定に合わせて白になる）
                .accessibilityIdentifier("viewer.image")
                .ignoresSafeArea(edges: .bottom)
        case .video(let item)?:
            VideoPlayerView(url: item.url)
        case .html(let item)?:
            HtmlViewer(item: item, viewer: viewer)
                .ignoresSafeArea(edges: .bottom)   // 下の端まで使う（最後の行がホームの印に隠れないよう、WKWebView が中の余白を足す）
        case .exportOnly(_, let note)?:
            Text(note)
                .multilineTextAlignment(.center)
                .padding()
        case nil:
            EmptyView()
        }
    }
}
