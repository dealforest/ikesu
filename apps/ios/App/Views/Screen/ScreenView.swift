import SwiftUI
import IkesuCore
import IkesuLink
import IkesuFeatures

/// 端末の入力欄が編集中かを、ボタンの処理（端末を押した時）から読むための箱（@State に1つ）
@MainActor final class KeyboardFocusFlag {
    var editing = false
}

/// PC の画面。端末・追加のキー・入力欄を縦に並べ、上の帯と、エラーの帯・状態の文言を端末の上に重ねる。
/// 出すもの（短いシート・設定・判断待ちのパネル・ビューア）は、それぞれのモデルが決め、ここは値を出して操作をモデルへ渡すだけ。
struct ScreenView: View {
    let app: AppModel
    let screen: ScreenModel
    let keys: ExtraKeysModel
    let input: InputLineModel
    let native: NativeUiModel
    let files: FileSendModel
    let panel: DecisionsPanelModel
    let viewer: ViewerModel
    let voice: VoiceModel
    let touch: TerminalInteractionModel
    let settings: SettingsModel
    let pairing: PairingModel
    /// 📎 の選択（追加のキーの .pickFile）の入口を入れるため、画面のモデルの入れ物を受け取る（作るのは IkesuApp.init だけ）
    let models: ScreenModels

    @State private var box = HardwareKeyBox()
    @State private var picks = PickerSheetState<SendTarget>()
    @State private var flag = KeyboardFocusFlag()
    @State private var waits = PickWaitState()
    @Environment(\.scenePhase) private var phase
    @Environment(\.verticalSizeClass) private var height
    @FocusState private var inputFocused: Bool
    @State private var barWidth: CGFloat = 0
    /// 下の安全領域（キーボードが出ている間は、その高さ）
    @State private var safeBottom: CGFloat = 0
    /// 追加のキーのいちばん長い名前（BKSP・CTRL）の、今の文字の大きさでの幅
    @ScaledMetric(relativeTo: .callout) private var keyLabelWidth = 44.0

    /// PC の画面から出す短いシートの、今の1つ（出していなければ nil）。前に設定・狭い幅のパネル・📎 の選択・選ぶ画面があれば出さない（ScreenSheetGate）
    private var shortSheet: ShortSheet? {
        ScreenSheetGate.visible(ShortSheet.resolve(native: native.shownID != nil, longPress: touch.menu != nil,
                                                   paneText: touch.paneText != nil, machines: app.ui.showMachines),
                                settings: app.ui.showSettings,
                                narrowPanel: app.ui.showDecisions && app.ui.compactWidth,
                                attach: waits.attachShown, picker: app.ui.pickerShown)
    }
    /// PC の画面が自分のシート（短いシート・📎 の選択）を出しているか。写真・書類を選ぶ画面は、ここでは数えない
    private var screenSheetShown: Bool { shortSheet != nil || waits.attachShown }
    /// 写真・書類を選ぶ依頼を預かった時から、選ぶ画面を出すまで（出た後は app.ui.pickerShown）
    private var pickPending: Bool { waits.pending != nil || picks.current != nil }
    /// 設定か、狭い幅のパネル（シート）が前にある
    private var frontTaken: Bool { app.ui.showSettings || (app.ui.showDecisions && app.ui.compactWidth) }
    /// 上に何かが出ている（設定・狭い幅のパネル・PC の画面の短いシートと選ぶ画面・ビューア）
    private var presenting: Bool { app.overlayHost != .root || viewer.hasContent }
    /// 端末をキーボードで縮めるか（1つの値）
    private var shrinks: Bool {
        KeyFocusPolicy.shrinksTerminalForKeyboard(inputFocused: inputFocused, commentFocused: app.ui.commentFocused,
                                                  compactWidth: app.ui.compactWidth)
    }

    /// 縦が短い画面（横向きの iPhone）
    private var shortHeight: Bool { height == .compact }
    private var keyLayout: KeyLayout {
        KeyLayout.resolve(compactHeight: shortHeight, width: barWidth, labelWidth: keyLabelWidth)
    }
    /// 上の帯と下の段の、文字の大きさの上限。縦が短い画面では、これより大きいと、キーボードを出した時に、上の帯と端末が画面の外へ出る
    private var barTypeLimit: PartialRangeThrough<DynamicTypeSize> {
        shortHeight ? ...DynamicTypeSize.accessibility1 : ...DynamicTypeSize.accessibility5
    }

    var body: some View {
        column
            .modifier(AdaptiveLayout(app: app, screen: screen, panel: panelView, pickPending: pickPending))
            .sheet(isPresented: .presented({ shortSheet != nil }, closed: { closeShortSheet() }),
                   onDismiss: { sheetDismissed() }) {
                shortSheetBody
                    .onAppear { waits.sheetOnScreen = true }
                    .background(TestMark(id: "mark.screen.shortSheet"))
            }
            .sheet(isPresented: .presented({ app.ui.showSettings }, closed: { app.closeSettings() })) {
                settingsSheet
            }
            .sheet(isPresented: .presented({ waits.attachShown }, closed: { waits.attachShown = false }),
                   onDismiss: { sheetDismissed() }) {
                attachSheet.onAppear { waits.sheetOnScreen = true }
            }
            .modifier(PickerSheetHost(app: app, state: picks, onPicked: deliver))
            .onAppear(perform: wire)
            .onChange(of: screenSheetShown, initial: true) { _, shown in
                screen.screenSheetChanged(shown: shown)
            }
            .onChange(of: inputFocused) { _, now in
                flag.editing = now
            }
            .onChange(of: presenting) { _, now in
                if now { keys.touchCancelled() }   // 押している途中で上に何か出たら、押し続けを止める（隠れたキーには、指を離した知らせが来ないことがある）
            }
            .onChange(of: phase) { _, now in
                waits.phaseChanged(to: now)
            }
    }

    // MARK: 組み立て（body を短く分ける）

    /// 上の帯・端末・追加のキー・入力欄の縦の列。端末の広さは、キーボードで縮めるかの1つの値で決まる
    private var column: some View {
        VStack(spacing: 0) {
            ScreenToolbar(app: app, screen: screen)
                .dynamicTypeSize(barTypeLimit)
            terminalArea
            bottomArea
                .dynamicTypeSize(barTypeLimit)
        }
        // 列の最小の高さを外へ伝えない。最小の高さがキーボードの上の残りより高い時（大きな文字でキーの段を開いた時など）に、伝えると列が上下にはみ出して、
        // 縮めない時も端末の高さが変わる。足りない分は上へはみ出させ、入力欄をキーボードのすぐ上に残す
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .bottom)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { safeBottom = $0 }
        .ignoresSafeArea(shrinks ? [] : .keyboard, edges: .bottom)
        .background(HardwareKeyHost(box: box, input: input, screenOperable: screen.screenOperable, presenting: presenting))
        .background {
            if app.screen.acceptsUserInput {
                TestMark(id: "mark.screen.accepts")
            }
        }
    }

    /// 端末。帯（エラーの帯・帯の状態の文）は端末の上に重ね、端末の広さを変えない。中央の状態の文も重ねる
    private var terminalArea: some View {
        TerminalContainer(app: app) { host in
            host.touch.model = touch
            host.touch.host = host
            host.touch.installRecognizers()
            touch.terminalAttached()
        }
        .accessibilityIdentifier("screen.terminal")
        .overlay(alignment: .top) {
            topBanners
        }
        .overlay {
            centerStatus
        }
        .overlay(alignment: .bottom) {
            // 途中の文字（上）と、送っている間の文（下）は、端末の下の端に重ねる同じ入れ物（入力欄の行に足すと、端末の広さが変わるため。行を足さないので、端末の大きさは変わらない）
            VStack(spacing: 0) {
                if let partial = VoiceButton.shownPartial(voice, owner: voiceOwner) {
                    Text(verbatim: partial)
                        .font(.footnote)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.regularMaterial)
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("screen.voice.partial")
                        .background(TestMark(id: "mark.screen.voice.partial", text: partial))
                }
                if let progress = files.progress {
                    FileProgressLine(progress: progress)
                }
            }
        }
    }

    @ViewBuilder private var topBanners: some View {
        VStack(spacing: 6) {
            // 設定を開いている間は、帯を設定の中（settings.banner）だけに出す
            if let banner = app.ui.banner, !app.ui.showSettings {
                ErrorBanner(text: banner.text, identifier: "screen.banner") { app.dismissBanner() }
            }
            if let saved = files.savedBanner {
                SavedBannerLine(text: saved)
            }
            if let result = screen.status, result.place == .banner {
                ScreenStatusView(result: result, onAction: screen.statusTapped)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .frame(maxWidth: 420)   // 広い幅で、帯が横いっぱいに伸びないように（狭い幅では、端末の幅のまま）
        .padding(8)
    }

    @ViewBuilder private var centerStatus: some View {
        if let result = screen.status, result.place == .center {
            ScreenStatusView(result: result, onAction: screen.statusTapped)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .frame(maxWidth: 420)   // 広い幅で、案内が横いっぱいに伸びないように
                .padding(16)
        }
    }

    /// 追加のキーと、いつも出ている1行（ESC・入力欄・🎤・⏎）
    private var bottomArea: some View {
        VStack(spacing: 4) {
            ExtraKeysView(keys: keys, layout: keyLayout, hideKeyboard: inputFocused ? { hideKeyboard() } : nil)
            voiceMessage
            InputLineView(input: input, keys: keys, placeholder: screen.inputPlaceholder,
                          enabled: screen.inputFieldEnabled, stacked: keyLayout == .grid, focus: $inputFocused) {
                voiceButton
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { barWidth = $0 }
        .padding(.horizontal, 8)
        .padding(.bottom, WindowEdge.bottomGap(isPad: UIDevice.current.userInterfaceIdiom == .pad && !shortHeight, safeBottom: safeBottom))   // iPad は、いつも縦が短くない
    }

    /// 🎤の持ち主は、この PC の画面（source）
    private var voiceOwner: VoiceModel.Owner { .screen(source: app.screen.source ?? "") }

    /// 🎤。押せるかは VoiceModel.buttonEnabled の1つだけで決める。理由の文は、下の行の上に出す（ここには出さない）
    private var voiceButton: some View {
        VoiceButton(voice: voice, owner: voiceOwner, canStart: true, start: { models.startVoice() }, showsMessage: false)
            .accessibilityIdentifier("screen.voice")
    }

    /// 🎤 の理由の文。入力欄の幅を取らず、入力欄の行の上に折り返して出す（判定は VoiceButton.shownMessage の1つ）
    @ViewBuilder private var voiceMessage: some View {
        if let message = VoiceButton.shownMessage(voice, owner: voiceOwner) {
            Text(message)
                .font(.footnote)
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("screen.voice.message")
                .background(TestMark(id: "mark.screen.voice.message"))
        }
    }

    /// キーボードを閉じる（ボタンは ExtraKeysView が、入力欄にフォーカスがある間だけ出す）
    private func hideKeyboard() {
        inputFocused = false
        box.controller?.takeKeys()
    }

    /// 📎 の選択（写真・ファイル・やめる）。押したら、先に選ぶ依頼を作ってから閉じる（閉じる知らせで、待たせていた依頼を出す）
    private var attachSheet: some View {
        VStack(spacing: 8) {
            Button {
                pick(.sendPhoto)
                waits.attachShown = false
            } label: {
                Text("写真（カメラロール）").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("screen.attach.photo")
            Button {
                pick(.sendDocument)
                waits.attachShown = false
            } label: {
                Text("ファイル（ファイラー）").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("screen.attach.file")
            Button {
                waits.attachShown = false
            } label: {
                Text("やめる").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("screen.attach.cancel")
        }
        .padding()
        .presentationDetents([.medium])
    }

    /// 短いシート（ただ1つ）の中身。ikesu のメニュー・ダイアログ、長押しのメニュー、ペインの文字、PC 名の一覧
    @ViewBuilder private var shortSheetBody: some View {
        switch shortSheet {
        case .native?:
            NativeSheet(native: native)
                .id(native.shownID)
                .interactiveDismissDisabled(native.dismissDisabled)
        case .longPress?:
            LongPressMenuSheet(model: touch)
        case .paneText?:
            PaneTextSheet(model: touch)
        case .machines?:
            MachineListSheet(app: app, screen: screen)
        case nil:
            EmptyView()
        }
    }

    /// 設定。エラーの帯は、設定の中身の上に積む（重ねない = 「閉じる」を隠さない）
    private var settingsSheet: some View {
        VStack(spacing: 0) {
            if let banner = app.ui.banner {
                ErrorBanner(text: banner.text, identifier: "settings.banner") { app.dismissBanner() }
                    .padding(8)
            }
            SettingsView(settings: settings, pairing: pairing,
                         qrPreview: app.deps.qr as? (any QRPreviewProviding))
                .modifier(OverlayPresenter(app: app, viewer: viewer, host: .settings))
        }
    }

    /// 判断待ちのパネル（広い幅では横に並び、狭い幅では AdaptiveLayout がシートで出す）
    private var panelView: some View {
        DecisionsPanel(app: app, panel: panel, voice: voice)
            .modifier(OverlayPresenter(app: app, viewer: viewer, host: .panel))
    }

    // MARK: 操作（モデルへ渡すだけ）

    /// 短いシートを払って閉じた時。出ていたものを、それぞれのモデルの閉じる入口へ渡す
    private func closeShortSheet() {
        switch shortSheet {
        case .native?: native.sheetClosed()
        case .longPress?: touch.dismissMenu()
        case .paneText?: touch.closePaneText()
        case .machines?: app.setMachineListShown(false)
        case nil: break
        }
    }

    /// 写真・ファイルを選ぶ画面を出す。送り先が取れない時は出さない（送り先は、今この時に固定する）。短いシート・📎 の選択が画面に出ている間は、onDismiss で閉じ切った後に出す（閉じ途中に出すと、選ぶ画面が出ない）
    private func pick(_ kind: PickKind) {
        guard let target = files.begin() else { return }
        if waits.mustWait(modelShown: screenSheetShown) {
            waits.hold(PendingPick(kind: kind, target: target))
        } else {
            picks.present(kind, context: target)
        }
    }

    /// 短いシート・📎 の選択が、画面から消え終わった（onDismiss）。待たせていた依頼を出す
    private func sheetDismissed() {
        waits.sheetOnScreen = false
        flushPendingPick()
    }

    /// 待たせていた依頼を、前の物が閉じ切った後に出す。送り先が無効なら出さず、知らせる（FileSendModel.confirm）
    private func flushPendingPick() {
        guard let ready = waits.takeReady(modelShown: screenSheetShown, frontTaken: frontTaken, confirm: { files.confirm($0) }) else { return }
        picks.present(ready.kind, context: ready.target)
    }

    /// 選んだ物を、その回の送り先で送る（送り先は、選ぶ画面を出した時の物）
    private func deliver(_ target: SendTarget, _ items: [PickedItem]) {
        for item in items {
            Task { await files.picked(target: target, name: item.name, fileExtension: item.fileExtension, load: item.load) }
        }
    }

    /// 画面の側が入れる閉包（モデルは、ここで入れられた物を呼ぶだけ）
    private func wire() {
        touch.onPickPhoto = { pick(.sendPhoto) }
        touch.onPickFile = { pick(.sendDocument) }
        touch.onShowKeyboard = { inputFocused = true }
        touch.onTerminalTapped = { [box, flag] in
            if !flag.editing { box.controller?.takeKeys() }
        }
        models.onAttachment = { waits.attachShown = true }
    }
}

/// エラーの帯の1行（文と ×）。識別子は、呼ぶ側が決める（PC の画面と設定で違う）
private struct ErrorBanner: View {
    let text: String
    let identifier: String
    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(text)
                .font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier(identifier)
            Button(action: onClose) {
                Image(systemName: "xmark")
            }
            .accessibilityLabel("閉じる")
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .background(TestMark(id: "mark." + identifier))
    }
}
