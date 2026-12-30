import Foundation

/// キーの一覧（設定の「キーの使い方」に出す表）。値として持ち、試験で今のキーの決まりと合うかを見る（ExtraKeys・HardwareKeyMap の値を直し忘れると落ちる）
public enum KeyGuide {
    public struct Row: Equatable, Sendable {
        public let keys: String     // 押す所（画面の文）
        public let action: String   // 起きること（画面の文）
        public init(keys: String, action: String) {
            self.keys = keys
            self.action = action
        }
    }
    public static let rows: [Row] = [
        Row(keys: "入力欄の Return", action: "文字を送る（空なら Enter）"),
        Row(keys: "入力欄を編集している間の / などの記号と /clear", action: "入力欄に入る（CTRL などの後の記号は、すぐ PC へ）"),
        Row(keys: "CTRL を上へはじく", action: "Ctrl+C"),
        Row(keys: "TAB を上へはじく", action: "Shift+Tab"),
        Row(keys: "ESC を上へはじいて離す", action: "exit と Enter"),
        Row(keys: "外付けの F12", action: "F12"),
        Row(keys: "外付けの ⌘+.", action: "Esc"),
        Row(keys: "入力欄を編集している間の Ctrl+Tab", action: "PC へ届く"),
    ]
}
