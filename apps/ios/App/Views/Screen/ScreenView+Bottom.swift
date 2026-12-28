import SwiftUI
import IkesuCore
import IkesuLink
import IkesuFeatures

extension ScreenView {
    /// 追加のキーと、いつも出ている1行（ESC・入力欄・🎤・⏎）
    var bottomArea: some View {
        VStack(spacing: 4) {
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
        .padding(.bottom, WindowEdge.bottomGap(isPad: UIDevice.current.userInterfaceIdiom == .pad && !shortHeight, safeBottom: safeBottom))   // iPad は、いつも縦が短くない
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
