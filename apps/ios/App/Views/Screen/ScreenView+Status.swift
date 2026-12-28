import SwiftUI
import IkesuCore
import IkesuLink
import IkesuFeatures

extension ScreenView {
    /// 端末。帯（エラーの帯・帯の状態の文）は端末の上に重ね、端末の広さを変えない。中央の状態の文も重ねる
    var terminalArea: some View {
        TerminalContainer(app: app) { host in
            host.touch.model = touch
            host.touch.host = host
            host.touch.installRecognizers()
            touch.terminalAttached()
        }
        .accessibilityIdentifier("screen.terminal")
        .overlay(alignment: .top) {
            topBanners
        }
        .overlay {
            centerStatus
        }
        .overlay(alignment: .bottom) {
            // 途中の文字（上）と、送っている間の文（下）は、端末の下の端に重ねる同じ入れ物（入力欄の行に足すと、端末の広さが変わるため。行を足さないので、端末の大きさは変わらない）
            VStack(spacing: 0) {
                if let partial = VoiceButton.shownPartial(voice, owner: voiceOwner) {
                    Text(verbatim: partial)
                        .font(.footnote)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.regularMaterial)
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("screen.voice.partial")
                        .background(TestMark(id: "mark.screen.voice.partial", text: partial))
                }
                if let progress = files.progress {
                    FileProgressLine(progress: progress)
                }
            }
        }
    }

    @ViewBuilder private var topBanners: some View {
        VStack(spacing: 6) {
            // 設定を開いている間は、帯を設定の中（settings.banner）だけに出す
            if let banner = app.ui.banner, !app.ui.showSettings {
                ErrorBanner(text: banner.text, identifier: "screen.banner") { app.dismissBanner() }
            }
            if let saved = files.savedBanner {
                SavedBannerLine(text: saved)
            }
            if let result = screen.status, result.place == .banner {
                ScreenStatusView(result: result, onAction: screen.statusTapped)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .frame(maxWidth: 420)   // 広い幅で、帯が横いっぱいに伸びないように（狭い幅では、端末の幅のまま）
        .padding(8)
    }

    @ViewBuilder private var centerStatus: some View {
        if let result = screen.status, result.place == .center {
            ScreenStatusView(result: result, onAction: screen.statusTapped)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .frame(maxWidth: 420)   // 広い幅で、案内が横いっぱいに伸びないように
                .padding(16)
        }
    }
}
