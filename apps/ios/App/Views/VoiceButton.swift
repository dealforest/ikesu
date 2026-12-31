import SwiftUI
import IkesuFeatures

/// 🎤。押せるかは voice.buttonEnabled(for:canStart:) の1つだけで決める。自分の録音中は「止める」。
/// start と stop は同期（呼ぶ側は Task で包まない）。止めるのは voice.stopTapped() が、押した時点で受け付ける。結果は、モデルの中で待つ。
struct VoiceButton: View {
    let voice: VoiceModel
    let owner: VoiceModel.Owner
    let canStart: Bool
    let start: () -> Void
    /// 理由の文を、ボタンの横に並べるか（判断待ちの詳細は true。PC の画面は false で、文は入力欄の上に出す）
    var showsMessage = true

    private var recordingHere: Bool { voice.owner == owner && voice.state == .recording }

    private var valueText: String {
        guard voice.owner == owner else { return "待機" }
        switch voice.state {
        case .idle: return "待機"
        case .preparing: return "準備中"
        case .recording: return "録音中"
        case .transcribing: return "文字にしています"
        }
    }

    /// 理由の文。持ち主が今の物か、持ち主が無い（待ちが終わって戻った後の失敗の文）時だけ出す。ほかの持ち主の録音の失敗は、このボタンには出さない
    private var shownMessage: String? { Self.shownMessage(voice, owner: owner) }

    /// 理由の文を出すかの判定（1つの関数。PC の画面が入力欄の上に文を出す時も、これを使う）
    static func shownMessage(_ voice: VoiceModel, owner: VoiceModel.Owner) -> String? {
        guard let message = voice.message else { return nil }
        return voice.owner == nil || voice.owner == owner ? message : nil
    }

    /// 途中の文字を出すか（持ち主が今の物の時だけ。持ち主が無い・ほかの持ち主の録音の文字は出さない）。下書きには入れない
    static func shownPartial(_ voice: VoiceModel, owner: VoiceModel.Owner) -> String? {
        guard voice.owner == owner, let text = voice.partial, !text.isEmpty else { return nil }
        return text
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            button
            if showsMessage, let message = shownMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(Color.danger)
                    .textSelection(.enabled)
            }
        }
    }

    private var button: some View {
        Button {
            if recordingHere {
                voice.stopTapped()
            } else {
                start()
            }
        } label: {
            Image(systemName: recordingHere ? "stop.circle.fill" : "mic.fill")
                .imageScale(.large)
                .foregroundStyle(recordingHere ? Color.accentColor : Color.primary)   // 待機は文字の色。録音中の印は今のまま（強調色）
                .frame(minWidth: 44, minHeight: 44)
                .opacity(voice.buttonEnabled(for: owner, canStart: canStart) ? 1 : 0.35)   // 押せない時の薄さを、.plain でも保つ
        }
        .buttonStyle(.plain)
        .disabled(!voice.buttonEnabled(for: owner, canStart: canStart))
        .accessibilityLabel(recordingHere ? "録音を止める" : "話して入力")
        .accessibilityValue(valueText)
        // 押している間に録音の状態が替わったら、押下は捨てる（ID が替わると、押し続けていたボタンは作り直され、指を離しても押下の動作を起こさない）
        .id(recordingHere)
    }
}
