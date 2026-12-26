import SwiftUI
import IkesuFeatures
/// 判断待ちのパネルの置き方（**.inspector は使わない**: シートを少し引いただけで false → true を書き、回転でも書く。攻める役と親が測った）。
/// **形は、いつも HStack(spacing: 0) { content; 広い幅で出している時だけ panel.frame(width: 380) }**（content = 端末の側は、広い・狭い・出す・しまうのどれでも同じ位置 = 作り直されない）。
/// **狭い幅では、同じ panel を .sheet(isPresented: .presented({ app.ui.showDecisions && app.ui.compactWidth }, closed: { app.setDecisionsShown(false) }))**（.presentationDetents([.large])）。
/// **幅の区分（horizontalSizeClass）は、screen.panelLayoutChanged(shown:compactWidth:) を呼ぶためだけに読む**（初めに出た時・app.ui.showDecisions か幅の区分が変わった時）。出す・しまうの判断と閉包の中では、モデルの今の値 app.ui.compactWidth を読む（環境値を閉包に捕まえると、iPhone の大きい機種の回転でパネルが閉じた）
struct AdaptiveLayout<Panel: View>: ViewModifier {
    @Environment(\.horizontalSizeClass) private var width
    let app: AppModel
    let screen: ScreenModel
    let panel: Panel     // ScreenView が組み立てた DecisionsPanel(…).modifier(OverlayPresenter(…, host: .panel))

    func body(content: Content) -> some View {
        HStack(spacing: 0) {
            content
            if app.ui.showDecisions && !app.ui.compactWidth {
                panel.frame(width: 380)
            }
        }
        .onChange(of: app.ui.showDecisions, initial: true) { _, shown in
            screen.panelLayoutChanged(shown: shown, compactWidth: width == .compact)
        }
        .onChange(of: width, initial: true) { _, now in
            screen.panelLayoutChanged(shown: app.ui.showDecisions, compactWidth: now == .compact)
        }
        .sheet(isPresented: .presented({ app.ui.showDecisions && app.ui.compactWidth }, closed: { app.setDecisionsShown(false) })) {
            panel.presentationDetents([.large])
        }
    }
}
