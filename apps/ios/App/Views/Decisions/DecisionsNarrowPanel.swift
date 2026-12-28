import SwiftUI
import IkesuLink
import IkesuCore
import IkesuFeatures

/// 狭い幅の判断待ちのパネル。一覧を根にして、行を押すと詳細を次の画面として重ねる（NavigationStack の戻る・左端からの払う）。
/// 詳細の「閉じた」は、いま出している詳細だけを閉じる（closeDetail(_:)）。エラーの帯は、一覧と詳細の両方の上に付ける。
struct DecisionsNarrowPanel: View {
    let app: AppModel
    let panel: DecisionsPanelModel
    let voice: VoiceModel
    /// 帯の文の上限（パネルの高さの3分の1）。0 なら、まだ測っていない
    var bannerLimit: CGFloat = 0

    var body: some View {
        let shown = panel.detail   // この回に出している詳細を覚える（閉じた時に、替わった後の詳細を閉じないため）
        NavigationStack {
            DecisionListView(panel: panel)
                .safeAreaInset(edge: .top, spacing: 0) { PanelBanner(app: app, place: "list", limit: bannerLimit) }
                .navigationTitle("判断待ち")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(role: .close) { app.setDecisionsShown(false) }
                            .accessibilityIdentifier("decisions.close")
                    }
                    ToolbarItem(placement: .principal) {
                        Text("判断待ち \(panel.count) 件")
                            .font(.headline)
                            .accessibilityIdentifier("decisions.count")
                    }
                }
                .navigationDestination(isPresented: narrowDetailBinding(app: app, panel: panel, shown: shown)) {
                    if let detail = panel.detail {
                        DecisionDetailView(app: app, detail: detail, voice: voice)
                            .id(ObjectIdentifier(detail))
                            .safeAreaInset(edge: .top, spacing: 0) { PanelBanner(app: app, place: "detail", limit: bannerLimit) }
                    }
                }
        }
    }
}

/// 狭い幅で詳細を重ねている画面の「出している」と「閉じた」。閉じた時は、描いた時の詳細（shown）だけを閉じる。
/// 替わった後の詳細は残す（幅を往復した後に届いた、前の詳細の「閉じた」で、今の詳細を閉じないため）。
@MainActor func narrowDetailBinding(app: AppModel, panel: DecisionsPanelModel, shown: DecisionDetailModel?) -> Binding<Bool> {
    .presented({ app.ui.compactWidth && app.ui.showDecisions && panel.detail != nil },
               closed: { if let shown { panel.closeDetail(shown) } })
}
