import SwiftUI
import IkesuCore
import IkesuLink
import IkesuFeatures

extension ScreenView {
    /// 追加のキーと、いつも出ている1行（ESC・入力欄・🎤・⏎）
    var bottomArea: some View {
        VStack(spacing: 0) {   // 段の間は、各段が持つ（取っ手の下・キーの段の下・🎤 の文の下）
            ExtraKeysView(keys: keys, layout: keyLayout, hideKeyboard: inputFocused ? { hideKeyboard() } : nil, low: lowArea)
            voiceMessage
            InputLineView(input: input, keys: keys, placeholder: screen.inputPlaceholder,
                          enabled: screen.inputFieldEnabled, stacked: keyLayout == .grid, low: lowArea, stopped: presenting, focus: $inputFocused) {
                voiceButton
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

    /// 盆の外側の下の空き。低くない時は、盆の内側の下 4 を引く（合計は前と同じ 4。0 未満にしない）。低い場所は今のまま
    var bottomOuterGap: Double {
        let gap = WindowEdge.bottomGap(isPad: UIDevice.current.userInterfaceIdiom == .pad && !shortHeight, safeBottom: safeBottom)
        return lowArea ? gap : max(0, gap - WindowEdge.plainGap)
    }

    /// 🎤の持ち主は、この PC の画面（source）
    var voiceOwner: VoiceModel.Owner { .screen(source: app.screen.source ?? "") }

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
                .padding(.bottom, 4)   // 入力の段との間
                .accessibilityIdentifier("screen.voice.message")
                .background(TestMark(id: "mark.screen.voice.message"))
        }
    }

    /// キーボードを閉じる（ボタンは ExtraKeysView が、入力欄にフォーカスがある間だけ出す）
    private func hideKeyboard() {
        inputFocused = false
        box.controller?.takeKeys()
    }
}
