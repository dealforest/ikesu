public enum KeyFocusPolicy {
    public enum Focus: Equatable, Sendable { case none, terminalInput, comment, settings, dialog }
    /// presenting = 何かが端末の上に出ている（設定・狭い幅のパネル・PC の画面の短いシートと選ぶ画面・ビューア）。**画面は「app.overlayHost != .root || viewer.hasContent」を渡す**（自分で数え上げない）。
    /// **文字を打つ欄にフォーカスがあるかは、ここでは受けない**（HardwareKeyController が、自分で見る。画面から渡すと、欄から欄へ移る時に、コメントの文字が PC へ行った。攻める役と親が測った）
    public static func shouldCaptureHardwareKeys(screenOperable: Bool, presenting: Bool) -> Bool { screenOperable && !presenting }
    public static func forwardsCtrlTab(focus: Focus) -> Bool { focus == .terminalInput }
    /// **端末をキーボードで縮めるか（1つの値）**: PC の画面の入力欄にフォーカスがある、または、パネルが横に並んでいて（compactWidth が false）コメントの欄にフォーカスがある、の時だけ true。**シートの中の欄（ダイアログ・絞り込み・設定・狭い幅のパネルのコメント）では false**
    /// （横向きの iPhone で、ダイアログの欄のキーボードが、後ろの端末を1行より小さくして、E24 になるのを防ぐ。**「シートが出ているか」は見ない** = 閉じる時に一瞬縮む。攻める役が測った）
    public static func shrinksTerminalForKeyboard(inputFocused: Bool, commentFocused: Bool, compactWidth: Bool) -> Bool {
        inputFocused || (commentFocused && !compactWidth)
    }
}
