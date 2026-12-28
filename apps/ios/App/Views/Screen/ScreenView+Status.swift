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
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { terminalHeight = $0 }
        // 中央の状態のとき、端末の上に不透明な地を重ね、端末への当たりを取る
        .overlay {
            centerBackdrop
        }
        .overlay {
            centerStatus
        }
        .overlay(alignment: .top) {
            topBanners
        }
        .overlay(alignment: .bottom) {
            // 送っている間の文は、端末の下の端に重ねる（入力欄の行に足すと、端末の広さが変わるため）
            if let progress = files.progress {
                FileProgressLine(progress: progress)
            }
        }
    }

    /// 上の帯の中の物（エラー・保存先・状態）。状態を帯に出している時は、状態は帯の中（ScreenToolbar）に出す
    @ViewBuilder private var topBanners: some View {
        ScrollView {
            bannerStack
                .frame(maxWidth: 420)   // 広い幅で、帯が横いっぱいに伸びないように（狭い幅では、端末の幅のまま）
                .padding(8)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bannersHeight = $0 }
        }
        // 中身の高さまで（空いた所が端末の当たりを取らない）。端末の半分を超える時は、半分で止めて中を動かす
        .frame(height: terminalHeight > 0 ? min(bannersHeight, terminalHeight / 2) : bannersHeight)
        .background(TestMark(id: "mark.screen.banners"))
    }

    private var bannerStack: some View {
        VStack(spacing: 6) {
            // 設定を開いている間は、帯を設定の中（settings.banner）だけに出す
            if let banner = app.ui.banner, !app.ui.showSettings {
                ErrorBanner(text: banner.text, identifier: "screen.banner") { app.dismissBanner() }
            }
            if let saved = files.savedBanner {
                SavedBannerLine(text: saved)
            }
            if let result = screen.status, !statusInBar, result.place == .banner {
                ScreenStatusView(result: result, onAction: screen.statusTapped)
                    .noteSurface()
            }
        }
    }

    /// 中央の状態のときの、端末の上の不透明な地（端末の当たりを取る）
    @ViewBuilder private var centerBackdrop: some View {
        if let result = screen.status, result.place == .center {
            Color(uiColor: .systemBackground)
        }
    }

    /// 中央の状態の文（とボタン）。上の帯の高さの分だけ下へずらし、帯の × と重ねない
    @ViewBuilder private var centerStatus: some View {
        if let result = screen.status, result.place == .center {
            // 低い窓（横の iPhone など）では、案内を上下に動かせるようにする
            if shortHeight {
                ScrollView { centerBody(result).frame(maxWidth: .infinity) }
            } else {
                centerBody(result)
            }
        }
    }

    private func centerBody(_ result: ScreenStatus.Result) -> some View {
        VStack(spacing: 12) {
            Text(result.text)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("screen.status")
            if let title = ScreenStatusView.title(for: result.button) {
                Button(title) {
                    screen.statusTapped(result.button)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("screen.statusAction")
            }
        }
        .frame(maxWidth: 420)   // 広い幅で、案内が横いっぱいに伸びないように
        .padding(16)
        .padding(.top, bannersHeight)
    }
}
