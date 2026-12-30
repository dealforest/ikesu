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

    @State var box = HardwareKeyBox()
    @State private var picks = PickerSheetState<SendTarget>()
    @State private var flag = KeyboardFocusFlag()
    @State var waits = PickWaitState()
    @Environment(\.scenePhase) private var phase
    @Environment(\.verticalSizeClass) private var height
    @FocusState var inputFocused: Bool
    /// 画面のキーボードが出ているか（ただ1つの判定。中身を送る画面と、端末のスクロールが読む）
    @State private var keyboard = KeyboardWatch()
    /// 入力欄の実際の幅（声で足した全文が入り切るか）。InputLineView が知らせる
    @State var inputWidth: CGFloat = 0
    /// 文字の大きさ（状態の重ねが、欄と同じ段階で声の全文を測るため。欄の clamp は ScreenView+Status の中で掛ける）
    @Environment(\.dynamicTypeSize) var fieldTypeSize
    @State var barWidth: CGFloat = 0
    @State var handleLeft: CGFloat = 0   // 取っ手の文字の左の端（送り先の1行は、ここより手前で止まる）
    /// 上の帯の幅（追加のキーの幅 barWidth とは別の値）
    @State var toolbarWidth: CGFloat = 0
    /// 上の帯（エラー・保存先・状態）の高さ。中央の状態の文を、帯の下へずらすのに使う
    @State var bannersHeight: CGFloat = 0
    /// 端末（TerminalContainer）の高さ。上の帯は、この半分までしか広がらない（低い窓で、端末を覆い過ぎないように）
    @State var terminalHeight: CGFloat = 0
    @State var terminalWidth: CGFloat = 0   // 端末の幅（低い場所で、知らせと取得中を横に並べるかの判断）
    @Environment(\.dynamicTypeSize) var typeSize
    /// 状態を帯に出すか。幅 375 以上で、文字が xLarge より小さい時だけ（この範囲で、ボタンの題が切れない。xLarge 以上は端末の上端）
    var statusInBar: Bool { typeSize < .xLarge && toolbarWidth >= 375 }
    /// 下の安全領域（キーボードが出ている間は、その高さ）
    @State var safeBottom: CGFloat = 0
    /// 追加のキーのいちばん長い名前（BKSP・CTRL）の、今の文字の大きさでの幅
    @ScaledMetric(relativeTo: .callout) private var keyLabelWidth = 44.0

    /// PC の画面から出す短いシートの、今の1つ（出していなければ nil）。前に設定・狭い幅のパネル・📎 の選択・選ぶ画面があれば出さない（ScreenSheetGate）
    var shortSheet: ShortSheet? {
        ScreenSheetGate.visible(ShortSheet.resolve(native: native.shownID != nil, longPress: touch.menu != nil,
                                                   paneText: touch.paneText != nil, machines: app.ui.showMachines, adding: app.ui.addingMachine),
                                settings: app.ui.showSettings,
                                narrowPanel: app.ui.showDecisions && app.ui.compactWidth,
                                attach: waits.attachShown, picker: app.ui.pickerShown)
    }
    /// PC の画面が自分のシート（短いシート・📎 の選択）を出しているか。写真・書類を選ぶ画面は、ここでは数えない
    private var screenSheetShown: Bool { shortSheet != nil || waits.attachShown }
    /// 写真・書類を選ぶ依頼を預かった時から、選ぶ画面を出すまで（出た後は app.ui.pickerShown）
    var pickPending: Bool { waits.pending != nil || picks.current != nil }
    /// 設定か、狭い幅のパネル（シート）か、ビューアが前にある（待たせている選ぶ依頼を捨てる判断。ほかでは使わない）
    private var frontTaken: Bool { app.ui.showSettings || (app.ui.showDecisions && app.ui.compactWidth) || viewer.hasContent }
    /// 上に何かが出ている（設定・狭い幅のパネル・PC の画面の短いシートと選ぶ画面・ビューア）
    var presenting: Bool {
        KeyGate.stops(overlayHost: app.overlayHost, viewerHasContent: viewer.hasContent, pickPending: pickPending, popupShown: app.ui.machinePopupShown)
    }
    /// 端末をキーボードで縮めるか（1つの値）
    private var shrinks: Bool {
        KeyFocusPolicy.shrinksTerminalForKeyboard(inputFocused: inputFocused, commentFocused: app.ui.commentFocused,
                                                  compactWidth: app.ui.compactWidth)
    }

    /// 縦が短い画面（横向きの iPhone）
    var shortHeight: Bool { height == .compact }
    /// 列の高さ（キーボードで縮んだ後の値。`column` の高さを測る）
    @State var columnHeight: CGFloat = 0
    /// 列の幅（小さな一覧の横の位置。回転を見る）
    @State var columnWidth: CGFloat = 0
    /// PC 名のボタンの枠（列の座標。小さな一覧は、この下に出す）
    @State var machineFrame: CGRect = .zero
    /// 小さな一覧を閉じた後に、読み上げの焦点を PC 名へ戻す
    @AccessibilityFocusState var barFocus: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 低い場所: 横向きの iPhone。または、低い iPad の窓（列が 400 より低い）。キーは 40、盆のガラスは無し、段は1つに詰める
    var lowArea: Bool { Self.isLowArea(shortHeight: shortHeight, pad: UIDevice.current.userInterfaceIdiom == .pad, columnHeight: columnHeight) }
    /// 低い場所の決まり（純粋な関数。試験は、iPhone でも iPad でも同じ値で見る）
    static func isLowArea(shortHeight: Bool, pad: Bool, columnHeight: CGFloat) -> Bool {
        // 高さがまだ測れていない時（0）は、低い場所にしない（iPad で開いた一瞬に、盆を外して端末の大きさを余分に変えないため）
        shortHeight || (pad && columnHeight > 0 && columnHeight < 400)
    }
    var keyLayout: KeyLayout {
        KeyLayout.resolve(compactHeight: lowArea, width: barWidth, labelWidth: keyLabelWidth)
    }
    /// 上の帯の、文字の大きさの上限。縦が短い画面では、これより大きいと、キーボードを出した時に、上の帯と端末が画面の外へ出る
    private var barTypeLimit: PartialRangeThrough<DynamicTypeSize> {
        shortHeight ? ...DynamicTypeSize.accessibility1 : ...DynamicTypeSize.accessibility5
    }

    var body: some View {
        column
            .testHookWidth()
            .modifier(AdaptiveLayout(app: app, screen: screen, panel: panelView, pickPending: pickPending))
            .sheet(isPresented: .presented({ shortSheet != nil }, closed: { closeShortSheet() }),
                   onDismiss: { sheetDismissed() }) {
                shortSheetBody
                    .onAppear { waits.sheetOnScreen = true }
                    .background(TestMark(id: "mark.screen.shortSheet"))
            }
            .sheet(isPresented: .presented({ app.ui.showSettings }, closed: { app.closeSettings() }),
                   onDismiss: { touch.applySavedTextSize() }) {   // 閉じた時に、保存値を端末へ当てる（利用者が閉じても、プログラムが閉じても）
                settingsSheet.modifier(DarkSheet())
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
            .onChange(of: spacesShown) { _, now in
                // スペースの一覧が開いた: 入力欄が隠れるので、キーボードと、押しているキーを終える。
                // hideKeyboard() は使わない: 端末を選んだ扱いになり、一覧を閉じた後に外付けキーで打つ下書きの続きが、直に PC へ届く。onChange の中から takeKeys() を呼ぶと落ちる事もある（HardwareKeyController）
                guard now else { return }
                keys.touchCancelled()
                inputFocused = false
            }
            .onChange(of: phase) { _, now in
                waits.phaseChanged(to: now)
            }
            .onAppear { keyboard.start() }
            .onDisappear { keyboard.stop() }
            .environment(\.keyboardOnScreen, keyboard.onScreen)
            // 小さな一覧の閉じる条件（入口は AppModel.closeMachinePopup の1つ）: 端末の画像・動画が出た・PC の画面のシートが出た・PC が2台を切った・幅や高さが変わった（回転）
            .onChange(of: viewer.hasContent) { _, now in if now { app.closeMachinePopup() } }
            .onChange(of: screenSheetShown) { _, shown in if shown { app.closeMachinePopup() } }
            .onChange(of: app.machines.count) { _, count in if count < 2 { app.closeMachinePopup() } }
            .onChange(of: app.ui.compactWidth) { _, _ in app.closeMachinePopup() }
            .onChange(of: columnWidth) { _, _ in app.closeMachinePopup() }
            .onChange(of: height) { _, _ in app.closeMachinePopup() }
            .onChange(of: app.ui.machinePopupShown) { _, now in
                // 閉じた時は、読み上げの焦点を PC 名へ戻す。ほかに何も出ていない時だけ（一覧・設定・パネル・画像へ行った時は、その焦点に任せる）
                if !now && !presenting { barFocus = true }
            }
    }

    // MARK: 組み立て（body を短く分ける）

    /// 上の帯・端末・追加のキー・入力欄の縦の列。端末の広さは、キーボードで縮めるかの1つの値で決まる
    private var column: some View {
        VStack(spacing: 0) {
            ScreenToolbar(app: app, screen: screen, statusInBar: statusInBar, narrow: toolbarWidth > 0 && toolbarWidth < 375, spacesShown: spacesShown, onBell: { panel.bellTapped() },
                          onMachineFrame: { machineFrame = $0 }, barFocus: $barFocus)
                .dynamicTypeSize(barTypeLimit)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { toolbarWidth = $0 }
            terminalArea
            bottomArea
        }
        // 列の最小の高さを外へ伝えない。最小の高さがキーボードの上の残りより高い時（大きな文字でキーの段を開いた時など）に、伝えると列が上下にはみ出して、
        // 縮めない時も端末の高さが変わる。足りない分は上へはみ出させ、入力欄をキーボードのすぐ上に残す
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .bottom)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { safeBottom = $0 }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { columnHeight = $0 }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { columnWidth = $0 }
        .coordinateSpace(name: "screenColumn")   // 上の帯の PC 名の枠を、この列の座標で測る（小さな一覧の位置）
        .ignoresSafeArea(shrinks ? [] : .keyboard, edges: .bottom)
        .background(HardwareKeyHost(box: box, input: input, screenOperable: screen.screenOperable, presenting: presenting))
        .background {
            if app.screen.acceptsUserInput {
                TestMark(id: "mark.screen.accepts")
            }
        }
        .background(SchemeMark(id: "mark.screen.column.scheme"))
        .overlay { machinePopupLayer }
    }

    /// PC の帯の長押しで出す、小さな一覧の層（列の全面）。外側の透明な面は、押すと閉じる（端末へは抜けない）。
    /// 層そのものは常にある（動きを付ける場所にするため）。動きは、この層だけに付ける（列や端末には付けない。端末の配置まで動くため）。
    /// 閉じ始めたら、触れは受けない（閉じる途中の面が、次の触れを取らない）。
    @ViewBuilder private var machinePopupLayer: some View {
        ZStack(alignment: .topLeading) {
            if app.ui.machinePopupShown, app.machines.count >= 2 {
                Color.clear
                    .contentShape(.rect)
                    .onTapGesture { app.closeMachinePopup() }
                    .accessibilityHidden(true)
                    .transition(.opacity)
                    .background(TestMark(id: "mark.screen.popup.layer"))
                MachinePopup(app: app, screen: screen, input: input, voice: voice, anchor: machineFrame,
                             columnWidth: columnWidth, columnHeight: columnHeight)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.85, anchor: .topLeading).combined(with: .opacity))
            }
        }
        .allowsHitTesting(app.ui.machinePopupShown)
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .snappy(duration: 0.2), value: app.ui.machinePopupShown)
    }

    // MARK: 操作（モデルへ渡すだけ）

    /// 写真・ファイルを選ぶ画面を出す。送り先が取れない時は出さない（送り先は、今この時に固定する）。短いシート・📎 の選択が画面に出ている間は、onDismiss で閉じ切った後に出す（閉じ途中に出すと、選ぶ画面が出ない）
    func pick(_ kind: PickKind) {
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
        // キーボードが画面に出ている時だけ、端末のなぞり・ピンチの始まりで閉じる（入力欄・横のパネルのコメントの欄とも。出ている物は keyboard の1つの値だけで決める）
        touch.keyboardShown = { [keyboard] in keyboard.onScreen }
        touch.onCloseKeyboard = { hideKeyboard() }
        touch.onTerminalTapped = { [box, flag] in
            if !flag.editing { box.controller?.takeKeys() }
        }
        models.onAttachment = { waits.attachShown = true }
        models.pickBusy = { [waits, picks] in waits.attachShown || waits.pending != nil || picks.current != nil }
    }
}
