import SwiftUI
import IkesuCore
import IkesuLink
import IkesuFeatures

extension ScreenView {
    /// 追加のキーと、いつも出ている1行（ESC・入力欄・🎤・⏎）
    var bottomArea: some View {
        VStack(spacing: 0) {   // 段の間は、各段が持つ（取っ手の下・キーの段の下・🎤 の文の下）
            ExtraKeysView(keys: keys, layout: keyLayout, hideKeyboard: inputFocused ? { hideKeyboard() } : nil, low: lowArea,
                          onHandleLeft: { handleLeft = $0 })
                .coordinateSpace(name: "extraKeys")
                .overlay(alignment: .topLeading) { if showsKeyTarget { keyTarget } }   // 取っ手の行の左の空き（高さは増やさない）
            voiceMessage
            InputLineView(input: input, keys: keys, placeholder: screen.inputPlaceholder,
                          enabled: screen.inputFieldEnabled && !spacesShown, stacked: keyLayout == .grid, low: lowArea, stopped: presenting || spacesShown, focus: $inputFocused, width: $inputWidth) {
                voiceButton
            }
        }
        // スペースの一覧の間は、見えなくして押せなくするだけ（外すと、打ちかけの文字の位置と盆の高さが失われる）。入力欄は無効にもする（見えない欄にカーソルが戻り、見えないまま送る事が無いように）
        .opacity(spacesShown ? 0 : 1)
        .allowsHitTesting(!spacesShown)
        .accessibilityHidden(spacesShown)
        .overlay {
            if spacesShown {
                SpacesBar(machineName: screen.plainMachineName, onMachines: { app.setMachineListShown(true) }, onSettings: { app.openSettings() })
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { barWidth = $0 }
        .padding(.horizontal, 6)
        .padding(.top, 0)   // 盆の上の余白は 0（取っ手が上の余白を持つ）
        .padding(.bottom, lowArea ? 0 : 4)
        // 盆は、ガラス1枚（角 20）。低い場所では盆を置かない（段を詰める）
        .background { if !lowArea { Color.clear.glassEffect(.regular, in: .rect(cornerRadius: GlassShape.tray)) } }
        .padding(.horizontal, 2)
        .padding(.bottom, bottomOuterGap)
        // 低い場所の1段は、文字の上限が accessibility1 までを前提に幅を決める（ExtraKeys の1段の幅）。上の帯は今の上限のまま
        .dynamicTypeSize(lowArea ? ...DynamicTypeSize.accessibility1 : ...DynamicTypeSize.accessibility5)
    }

    /// スペースの一覧の間の帯と下の段にするか（帯と下の段は、この1つの値で替わる）。端末への声が動いている間は、🎤 で止められるように入力欄のまま
    var spacesShown: Bool { screen.spacesShown && !MachineListSheet.voiceIsOnScreen(voice) }

    /// 盆の外側の下の空き。低くない時は、盆の内側の下 4 を引く（合計は前と同じ 4。0 未満にしない）。低い場所は今のまま
    var bottomOuterGap: Double {
        let gap = WindowEdge.bottomGap(isPad: UIDevice.current.userInterfaceIdiom == .pad && !shortHeight, safeBottom: safeBottom)
        return lowArea ? gap : max(0, gap - WindowEdge.plainGap)
    }

    /// キーの送り先の1行を出すのは、広い幅で、低い場所でない時だけ（低い場所は1段に詰めていて、取っ手の行に空きが無いため）
    private var showsKeyTarget: Bool { !app.ui.compactWidth && !lowArea }

    /// キーの送り先。取っ手の行の左の空きに重ねる（高さは増やさない）。文は KeyGate が作る（画面は3つの値を渡すだけ）。どの文でも1行
    private var keyTarget: some View {
        let sends = KeyGate.sends(screenOperable: screen.screenOperable, stops: presenting, terminalChosen: input.terminalChosen)
        let text = KeyGate.label(sends: sends, machineName: screen.machineName)   // 見えている文（試験は、目印の文字でこれを読む）
        return KeyTargetLine(text: text)
            .frame(maxWidth: max(0, min(barWidth * 0.4, handleLeft - 6)), alignment: .leading)   // 取っ手の文字の手前で止まる（40% を上限に）
            .allowsHitTesting(false)     // 取っ手の行の上の押す所は、そのまま取っ手
            .accessibilityLabel(KeyGate.spokenLabel(sends: sends, machineName: screen.machineName))
            .accessibilityIdentifier("screen.keyTarget")
            .background(TestMark(id: "mark.screen.keyTarget", text: text))
    }

    /// 🎤の持ち主は、この PC の画面（source）
    var voiceOwner: VoiceModel.Owner { .screen(source: app.screen.source ?? "") }

    /// 🎤。押せるかは VoiceModel.buttonEnabled の1つだけで決める。理由の文は、下の行の上に出す（ここには出さない）
    private var voiceButton: some View {
        VoiceButton(voice: voice, owner: voiceOwner, canStart: screen.inputFieldEnabled, start: { models.startVoice() }, showsMessage: false)   // 入力欄と同じ条件（0台・登録を外された間は、録音できても入れる先が無いので始めない）
            .accessibilityIdentifier("screen.voice")
    }

    /// 🎤 の理由の文。入力欄の幅を取らず、入力欄の行の上に折り返して出す（判定は VoiceButton.shownMessage の1つ）
    @ViewBuilder private var voiceMessage: some View {
        if let message = VoiceButton.shownMessage(voice, owner: voiceOwner) {
            Text(message)
                .font(.footnote)
                .foregroundStyle(Color.danger)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 4)   // 入力の段との間
                .accessibilityIdentifier("screen.voice.message")
                .background(TestMark(id: "mark.screen.voice.message"))
        }
    }

    /// キーボードを閉じる（ボタンは ExtraKeysView が、入力欄にフォーカスがある間だけ出す。端末のなぞりからも、この道で閉じる）
    func hideKeyboard() {
        inputFocused = false
        box.controller?.takeKeys()
    }
}

/// 送り先の文の見た目。普通の大きさでは縮めず、長い PC 名は真ん中を省く（大きい文字の時だけ縮める）
private struct KeyTargetLine: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(typeSize.isAccessibilitySize ? ExtraKeyButton.smallestScale : 1)
            .truncationMode(.middle)
            .padding(.top, 4)            // 取っ手の文字と、同じ高さ
            .padding(.leading, 8)        // 下の ESC の左端
    }
}
