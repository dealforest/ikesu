import SwiftUI
import IkesuLink
import IkesuCore
import IkesuFeatures

/// 狭い幅で、詳細を1回出している間の控え。出したまま次の質問へ替わったら、同じ箱の中身が替わる（出した時の「閉じた」が、今の詳細を閉じられる）
@MainActor final class NarrowDetailEntry {
    var detail: DecisionDetailModel
    init(_ detail: DecisionDetailModel) { self.detail = detail }
}

/// body のたびに呼ぶ。出していない → 箱を捨てる / 新しく出す → 新しい箱 / 出したまま替わる → 同じ箱の中身を替える。観察しない普通のクラス（書いても描き直さない）
@MainActor final class NarrowDetailTracker {
    private var entry: NarrowDetailEntry?
    func entry(for detail: DecisionDetailModel?) -> NarrowDetailEntry? {
        guard let detail else { entry = nil; return nil }
        if let entry { entry.detail = detail; return entry }
        let made = NarrowDetailEntry(detail)
        entry = made
        return made
    }
}

/// 狭い幅の判断待ちのパネル。一覧を根にして、行を押すと詳細を次の画面として重ねる（NavigationStack の戻る・左端からの払う）。
/// 詳細の「閉じた」は、いま出している詳細だけを閉じる（closeDetail(_:)）。エラーの帯は、一覧と詳細の両方の上に付ける。
struct DecisionsNarrowPanel: View {
    let app: AppModel
    let panel: DecisionsPanelModel
    let voice: VoiceModel
    /// 帯の文の上限（パネルの高さの3分の1）。0 なら、まだ測っていない
    var bannerLimit: CGFloat = 0
    /// この回の出し方の箱（描いた時の詳細ではなく、箱の今の中身を閉じる。詳細が替わっても、出したままなら同じ箱）
    @State private var tracker = NarrowDetailTracker()

    var body: some View {
        let entry = tracker.entry(for: narrowDetailShown(app: app, panel: panel) ? panel.detail : nil)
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
                .navigationDestination(isPresented: .presented({ narrowDetailShown(app: app, panel: panel) },
                                                               closed: { narrowDetailClosed(panel: panel, shown: entry?.detail) })) {
                    if let detail = panel.detail {
                        DecisionDetailView(app: app, detail: detail, voice: voice)
                            .id(ObjectIdentifier(detail))
                            .safeAreaInset(edge: .top, spacing: 0) { PanelBanner(app: app, place: "detail", limit: bannerLimit) }
                            .toolbar {   // 巡回中の詳細の題: 「2 / 5」（一覧の「判断待ち N 件」と同じ作り）
                                ToolbarItem(placement: .principal) {
                                    if let position = panel.tourPositionText {
                                        Text(position)
                                            .font(.headline)
                                            .accessibilityLabel(panel.tourPositionSpoken ?? position)
                                            .accessibilityIdentifier("decisions.tour.position")
                                            .background(TestMark(id: "mark.decisions.tour.position", text: position))
                                    }
                                }
                            }
                    }
                }
        }
    }
}

/// 狭い幅で詳細を重ねている画面が、今出しているか（一覧が出ていて、詳細がある時）
@MainActor func narrowDetailShown(app: AppModel, panel: DecisionsPanelModel) -> Bool {
    app.ui.compactWidth && app.ui.showDecisions && panel.detail != nil
}

/// 狭い幅で詳細を重ねている画面の「閉じた」。描いた時の詳細（shown）だけを閉じる。
/// 替わった後の詳細は残す（幅を往復した後に届いた、前の詳細の「閉じた」で、今の詳細を閉じないため）。
@MainActor func narrowDetailClosed(panel: DecisionsPanelModel, shown: DecisionDetailModel?) {
    if let shown { panel.backTapped(shown) }
}
