import SwiftUI
import IkesuLink
import IkesuFeatures

/// 画面の入れ物（段9の形）。取り付けが済むまで中身を出さない。
/// 場面が決まったら、覆い → 収録の最初の値 → 起動、の順に渡す。場面の変化（scenePhase）は、中身が出た後に渡す。
struct RootView: View {
    @Environment(\.scenePhase) private var phase
    let app: AppModel
    let cover: PrivacyCoverWindow
    @State private var attached = false   // **この場面への取り付け（覆い → 収録の最初の値）が済んだか。初めは false**（新しい RootView ごとに false から始まる。前の場面の値を使わない）
    let models: ScreenModels   // IkesuApp.init が1回だけ作ったもの。ここでは作らない

    var body: some View {
        Group {
            if attached {
                NavigationStack {
                    ScreenView(app: app, screen: models.screen, keys: models.keys, input: models.input,
                               native: models.native, files: models.files, panel: models.panel,
                               viewer: models.viewer, voice: models.voice, touch: models.touch,
                               settings: models.settings, pairing: models.pairing, models: models)
                        .toolbar(.hidden, for: .navigationBar)
                        .modifier(OverlayPresenter(app: app, viewer: models.viewer, host: .root))
                        .background(TestMark(id: "mark.root.content"))
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("root.content")
                .onChange(of: phase, initial: true) { _, now in
                    Self.forward(now, to: app)
                }
            } else {
                Color.black.ignoresSafeArea()
            }
        }
        // 回答の結果の触感。受け入れた結果の後の1回だけ（送った時・確認待ちでは鳴らさない。Coordinator.answerResult が serial を進める）
        .sensoryFeedback(trigger: app.ui.answerFeedback) { _, new in new.map { $0.success ? SensoryFeedback.success : SensoryFeedback.error } }
        .background(SystemAppearanceProbe { app.ui.systemAppearance = $0 })
        .background(
            SceneProbe(
                onScene: { scene, capture in
                    cover.attach(to: scene)
                    Self.attach(background: Self.isBackground(scene.activationState), capture: capture, to: app)
                    attached = true
                },
                onCaptureChange: { capture in
                    app.captureStateChanged(capture)
                }))
        // 打った文字を iOS に書き換えさせない（設計 6.3。シートの中の欄にも効く）
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
    }

    /// 裏の状態で付いたか（通知の「もう10分後」などで、裏で起こされた時は true）
    static func isBackground(_ state: UIScene.ActivationState) -> Bool { state == .background || state == .unattached }

    /// 場面を付ける（値で呼べる形）。裏で起こされたなら、起動の前に知らせる（起動は裏を見て、つながない）
    static func attach(background: Bool, capture: CaptureState, to app: AppModel) {
        if background { app.launchedInBackground() }
        app.sceneAttached(capture: capture)
        app.start()
    }

    /// 場面の状態を渡す。**戻った時には、覆いを出し終えている**（Task.immediate は、最初の待ちまでを、この場で行う。ふつうの Task だと、覆いが次の順番まで遅れ、切り替え画面の画像に中身が写りうる）
    static func forward(_ now: ScenePhase, to app: AppModel) {
        let mapped: ScenePhase3
        switch now {
        case .active: mapped = .active
        case .inactive: mapped = .inactive
        case .background: mapped = .background
        @unknown default: mapped = .inactive
        }
        Task.immediate { await app.scenePhaseChanged(mapped) }
    }
}
