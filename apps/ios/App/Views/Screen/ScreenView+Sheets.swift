import SwiftUI
import IkesuCore
import IkesuLink
import IkesuFeatures

extension ScreenView {
    /// 📎 の選択（写真・ファイル・やめる）。押したら、先に選ぶ依頼を作ってから閉じる（閉じる知らせで、待たせていた依頼を出す）
    var attachSheet: some View {
        attachContent.background(TestMark(id: "mark.screen.attach"))
    }

    /// 短いシート（ただ1つ）の中身。ikesu のメニュー・ダイアログ、長押しのメニュー、ペインの文字、PC 名の一覧
    @ViewBuilder var shortSheetBody: some View {
        switch shortSheet {
        case .native?:
            NativeSheet(native: native)
                .id(native.shownID)
                .interactiveDismissDisabled(native.dismissDisabled)
                .presentationDetents([.large])   // 長押しのメニュー（半分）から替わっても、半分のまま残さない
        case .longPress?:
            LongPressMenuSheet(model: touch)
                .modifier(ShortSheetHeight(compactWidth: app.ui.compactWidth, shortHeight: shortHeight))
        case .paneText?:
            PaneTextSheet(model: touch)
                .presentationDetents([.large])   // 読む物なので、いつも全部の高さ
        case .machines?:
            MachineListSheet(app: app, screen: screen, settings: settings, input: input, voice: voice)
                .modifier(ShortSheetHeight(compactWidth: app.ui.compactWidth, shortHeight: shortHeight))
        case nil:
            EmptyView()
        }
    }

    /// 設定。エラーの帯は、設定の中身の上に積む（重ねない = 「閉じる」を隠さない）
    var settingsSheet: some View {
        VStack(spacing: 0) {
            if let banner = app.ui.banner {
                ErrorBanner(text: banner.text, identifier: "settings.banner") { app.dismissBanner() }
                    .padding(8)
            }
            SettingsView(settings: settings, pairing: pairing,
                         qrPreview: app.deps.qr as? (any QRPreviewProviding),
                         clock: app.deps.clock)
                .onAppear { settings.reloadTerminalFontSize() }   // 設定を出すたびに、保存値（ピンチで変わったもの）を読み直す（モデルは使い回すため）
                .modifier(OverlayPresenter(app: app, viewer: viewer, host: .settings))
        }
    }

    /// 判断待ちのパネル（広い幅では横に並び、狭い幅では AdaptiveLayout がシートで出す）
    var panelView: some View {
        DecisionsPanel(app: app, panel: panel, voice: voice)
            .modifier(OverlayPresenter(app: app, viewer: viewer, host: .panel))
    }

    /// 短いシートを払って閉じた時。出ていたものを、それぞれのモデルの閉じる入口へ渡す
    func closeShortSheet() {
        switch shortSheet {
        case .native?: native.sheetClosed()
        case .longPress?: touch.dismissMenu()
        case .paneText?: touch.closePaneText()
        case .machines?: app.setMachineListShown(false)
        case nil: break
        }
    }
}
