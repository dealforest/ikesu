import SwiftUI
import IkesuLink
import IkesuCore
import IkesuFeatures

/// 判断待ちのパネル。中身のいちばん上に自分の1行（戻る・件数・エラーの帯）を置き、その下に一覧か詳細のどちらかを出す。
/// NavigationStack・toolbar は使わない。
struct DecisionsPanel: View {
    let app: AppModel
    let panel: DecisionsPanelModel
    let voice: VoiceModel

    var body: some View {
        Group {
            if app.ui.compactWidth {
                DecisionsNarrowPanel(app: app, panel: panel, voice: voice)
            } else {
                content
            }
        }
        .background(TestMark(id: "mark.decisions.panel"))
    }

    /// 中身（目印は、この外側に付ける）
    private var content: some View {
        VStack(spacing: 0) {
            topBar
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
            if let detail = panel.detail {
                DecisionDetailView(app: app, detail: detail, voice: voice)
                    .id(ObjectIdentifier(detail))
            } else {
                DecisionListView(panel: panel)
            }
        }
    }

    private var topBar: some View {
        HStack {
            Button {
                switch panel.back() {
                case .toList: panel.closeDetail()
                case .nothing: app.setDecisionsShown(false)
                case .closeSettings: app.closeSettings()
                }
            } label: {
                Label("戻る", systemImage: "chevron.backward")
            }
            .accessibilityIdentifier("decisions.back")
            Spacer()
            if panel.detail == nil {
                Text("判断待ち \(panel.count) 件")
                    .font(.headline)
                    .accessibilityIdentifier("decisions.count")
            }
        }
        .padding()
    }
}
