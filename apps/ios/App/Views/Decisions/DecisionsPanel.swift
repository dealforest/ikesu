import SwiftUI
import IkesuLink
import IkesuCore
import IkesuFeatures

/// 判断待ちのパネル。広い幅は、中身のいちばん上に1行（戻る／閉じる・件数）、その下にエラーの帯、そのまた下に一覧か詳細。
/// 狭い幅は DecisionsNarrowPanel（NavigationStack）。
struct DecisionsPanel: View {
    let app: AppModel
    let panel: DecisionsPanelModel
    let voice: VoiceModel
    /// パネルの高さ（帯の文の上限は、その3分の1）。測るまでは 0
    @State private var panelHeight: CGFloat = 0

    var body: some View {
        Group {
            if app.ui.compactWidth {
                DecisionsNarrowPanel(app: app, panel: panel, voice: voice, bannerLimit: panelHeight / 3)
            } else {
                content
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panelHeight = $0 }
        .background(TestMark(id: "mark.decisions.panel"))
    }

    /// 広い幅の中身（目印は、この外側に付ける）
    private var content: some View {
        VStack(spacing: 0) {
            topBar
            PanelBanner(app: app, place: panel.detail == nil ? "list" : "detail", limit: panelHeight / 3)
            if let detail = panel.detail {
                DecisionDetailView(app: app, detail: detail, voice: voice)
                    .id(ObjectIdentifier(detail))
            } else {
                DecisionListView(panel: panel, wide: true)
            }
        }
    }

    /// 詳細が出ている時は「戻る」（decisions.back）、一覧の時は「閉じる」（decisions.close）
    private var topBar: some View {
        HStack {
            let shownDetail = panel.detail != nil
            let shown = panel.detail   // 描いた時の詳細。押した時に替わっていれば、古い操作として何もしない
            Button {
                guard panel.detail === shown else { return }
                switch panel.back() {
                case .toList: if let shown { panel.backTapped(shown) }   // 利用者の「戻る」は backTapped（巡回の中断を含む）
                case .nothing: app.setDecisionsShown(false)
                case .closeSettings: app.closeSettings()
                }
            } label: {
                Image(systemName: shownDetail ? "chevron.backward" : "xmark")
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)   // 丸（44pt）からはみ出さないよう、字の大きさを下の段と同じ上限に抑える（題には付けない）
                    .frame(width: 44, height: 44)
                    .background(TestMark(id: "mark.decisions.topbutton"))
                    .glassEffect(.regular.interactive(), in: .circle)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(shownDetail ? "戻る" : "閉じる")
            .accessibilityIdentifier(shownDetail ? "decisions.back" : "decisions.close")
            Spacer()
            if !shownDetail {
                Text("判断待ち \(panel.count) 件")
                    .font(.headline)
                    .accessibilityIdentifier("decisions.count")
            } else if let position = panel.tourPositionText {   // 巡回中の詳細: 「2 / 5」（一覧の件数と同じ場所・同じ字の大きさ）
                Text(position)
                    .font(.headline)
                    .accessibilityLabel(panel.tourPositionSpoken ?? position)
                    .accessibilityIdentifier("decisions.tour.position")
                    .background(TestMark(id: "mark.decisions.tour.position", text: position))
            }
        }
        .padding()
    }
}
