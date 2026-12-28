import Foundation

/// 一覧で別の PC を押した時の確かめ（U10）。打ちかけの文字か、端末への声が残っていれば、替える前に確かめる。
/// 声が動いているか（準備中・録音中・文字にしている間）は、呼ぶ側が見て渡す。コメントの録音は数えない。
public enum MachineSwitch {
    public static func needsConfirm(inputText: String, voiceOnScreen: Bool) -> Bool {
        !inputText.isEmpty || voiceOnScreen
    }
    /// 確かめの文。実際に消える物だけを書く。何も消えない時は nil（確かめは出さない。needsConfirm と同じ条件）
    public static func confirmMessage(inputText: String, voiceOnScreen: Bool) -> String? {
        switch (!inputText.isEmpty, voiceOnScreen) {
        case (true, true): return "切り替えると、打ちかけの文字と録音が消えます"
        case (true, false): return "切り替えると、打ちかけの文字が消えます"
        case (false, true): return "切り替えると、録音が消えます"
        case (false, false): return nil
        }
    }
}
