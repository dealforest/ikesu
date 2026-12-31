import SwiftUI
import IkesuFeatures
/// 判断待ちのパネルの置き方。`.inspector` は使わない（シートを少し引いただけで表示の印が false → true に書き換わり、回転でも書き換わるため、詳細やビューアが閉じてしまう）。
/// 形は、いつも `HStack(spacing: 0) { content; 広い幅で出している時だけ panel.frame(width: 380) }`。端末の側は、広い・狭い・出す・しまうのどれでも同じ位置にあり、作り直されない。
/// 狭い幅では、同じ panel を `.sheet` で出す（`.presentationDetents([.large])`）。
/// 幅の区分（horizontalSizeClass）は、`screen.panelLayoutChanged(shown:compactWidth:)` を呼ぶためだけに読む（初めに出た時と、パネルの出し入れ・幅の区分が変わった時）。
/// 出す・しまうの判断と閉包の中では、モデルの今の値 `app.ui.compactWidth` を読む（描いた時の環境値を閉包に捕まえると、大きい iPhone の回転でパネルが閉じてしまうため）。
struct AdaptiveLayout<Panel: View>: ViewModifier {
    @Environment(\.horizontalSizeClass) private var width
    let app: AppModel
    let screen: ScreenModel
    let panel: Panel     // ScreenView が組み立てた DecisionsPanel(…).modifier(OverlayPresenter(…, host: .panel))
    /// 写真・書類を選ぶ依頼を預かってから、選ぶ画面が出るまで（前のシートが閉じ切るのを待っている間）
    var pickPending = false
    /// 幅を知らせずに待つ間 = 依頼を預かった時から、選ぶ画面が閉じるまで。途中で知らせると、パネルのシートと選ぶ画面を同時に出そうとする
    private var holdsWidth: Bool { pickPending || app.ui.pickerShown }

    func body(content: Content) -> some View {
        HStack(spacing: 0) {
            content
            if app.ui.showDecisions && !app.ui.compactWidth {
                Divider()   // 端末とパネルの境目（縦いっぱい）
                panel
                    .frame(width: 380)
                    .background(Color(uiColor: .secondarySystemBackground))
                    .backgroundStyle(Color(uiColor: .secondarySystemBackground))   // 中の部品の「地の色」（回答のバー）を、列の地とそろえる
                    // 小さな一覧が出ている間は、パネルの上に受ける面を重ねる。外を押すと小さな一覧だけが閉じ、押した所はパネルへ抜けない（読み上げには出さない）
                    .overlay {
                        if app.ui.machinePopupShown {
                            Color.clear
                                .contentShape(.rect)
                                .onTapGesture { app.closeMachinePopup() }
                                .accessibilityHidden(true)
                                .background(TestMark(id: "mark.screen.popup.panelscrim"))
                        }
                    }
            }
        }
        .onChange(of: app.ui.showDecisions, initial: true) { _, shown in
            // 選ぶ画面のための間は、幅を読み直さず、モデルの今の値のまま知らせる（置き場所を変えない）
            screen.panelLayoutChanged(shown: shown, compactWidth: holdsWidth ? app.ui.compactWidth : width == .compact)
        }
        .onChange(of: width, initial: true) { _, now in
            // 選ぶ画面のための間は知らせを待つ。終わった時に、その時の幅を知らせる（下の onChange）
            guard !holdsWidth else { return }
            screen.panelLayoutChanged(shown: app.ui.showDecisions, compactWidth: now == .compact)
        }
        .onChange(of: holdsWidth) { _, holds in
            guard !holds else { return }
            screen.panelLayoutChanged(shown: app.ui.showDecisions, compactWidth: width == .compact)
        }
        .sheet(isPresented: .presented({ app.ui.showDecisions && app.ui.compactWidth }, closed: { app.setDecisionsShown(false) })) {
            panel.presentationDetents([.large]).background(FollowsOSScheme())
        }
    }
}
