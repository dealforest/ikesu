import SwiftUI
import IkesuLink
import IkesuCore
import IkesuFeatures

/// 狭い幅の判断待ちのパネル。一覧の上に、閉じると件数の帯を置き、行を押すと詳細を次の画面として重ねる（NavigationStack の戻る・左端からの払う）。
/// 詳細の「閉じた」は、いま出している詳細だけを閉じる（closeDetail(_:)）。
struct DecisionsNarrowPanel: View {
    let app: AppModel
    let panel: DecisionsPanelModel
    let voice: VoiceModel

    var body: some View {
        let shown = panel.detail   // この回に出している詳細を覚える（閉じた時に、替わった後の詳細を閉じないため）
        NavigationStack {
            VStack(spacing: 0) {
                if let banner = app.ui.banner {
                    HStack(alignment: .top) {
                        Text(banner.text)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("decisions.banner")
                        Spacer()
                        Button("閉じる") { app.dismissBanner() }
                    }
                    .padding(.horizontal)
                }
                DecisionListView(panel: panel)
            }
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
            .navigationDestination(isPresented: .presented(
                { app.ui.compactWidth && app.ui.showDecisions && panel.detail != nil },
                closed: { if let shown { panel.closeDetail(shown) } })) {
                if let detail = panel.detail {
                    DecisionDetailView(app: app, detail: detail, voice: voice)
                        .id(ObjectIdentifier(detail))
                }
            }
        }
    }
}
