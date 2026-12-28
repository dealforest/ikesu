import Foundation

/// 一覧で別の PC を押した時の確かめ（U10）。打ちかけの文字か、端末への声が残っていれば、替える前に確かめる。
/// 声が動いているか（準備中・録音中・文字にしている間）は、呼ぶ側が見て渡す。コメントの録音は数えない。
public enum MachineSwitch {
    public static func needsConfirm(inputText: String, voiceOnScreen: Bool) -> Bool {
        !inputText.isEmpty || voiceOnScreen
    }
}
