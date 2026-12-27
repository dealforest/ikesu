import Foundation
/// キーを押したときにすること（K/ScreenActivity.kt:93-101 の ScreenKey）
public enum ExtraKeyAction: Equatable, Sendable { case paste, pickFile, voice, submit }   // 貼付・📎・🎤・⏎
public enum ScreenKey: Equatable, Sendable {
    case text(String)
    case code(TermKey, mods: KeyMods)     // Kotlin の Code(keyCode, modifiers)
    case modifier(KeyMods)
    case bytes(Data)
    case action(ExtraKeyAction)
}
public struct ExtraKey: Equatable, Sendable {
    public let label: String
    public let main: ScreenKey
    public let popupLabel: String?        // 上へはじいたときのキーの表示（無ければ nil）
    public let popup: ScreenKey?
    public let popupOnRelease: Bool       // 上へはじいたときのキーを、指を離した時だけ打つ（取り消せない操作 = ESC の exit だけ。ほかのキーは、はじいたその場で打つ）
    public init(label: String, main: ScreenKey, popupLabel: String? = nil, popup: ScreenKey? = nil, popupOnRelease: Bool = false) {
        self.label = label
        self.main = main
        self.popupLabel = popupLabel
        self.popup = popup
        self.popupOnRelease = popupOnRelease
    }
}
public enum ExtraKeys {
    // 出し入れする3段（K/ScreenActivity.kt:445-456 の並びのとおり。ラベル・上へはじいたときの表示と中身・バイト列は1つも変えない）
    public static var rows: [[ExtraKey]] {
        [
            [
                ExtraKey(label: "⇧", main: .modifier(.shift)),
                ExtraKey(label: "⌘", main: .modifier(.meta)),
                ExtraKey(label: "^T", main: .bytes(Data([20]))),
                ExtraKey(label: "貼付", main: .action(.paste)),
                ExtraKey(label: "📎", main: .action(.pickFile)),
            ],
            [
                ExtraKey(label: "|", main: .text("|"), popupLabel: "PGUP", popup: .code(.pageUp, mods: [])),
                ExtraKey(label: "$", main: .text("$"), popupLabel: "PGDN", popup: .code(.pageDown, mods: [])),
                ExtraKey(label: "/", main: .text("/"), popupLabel: "clear", popup: .text("/clear")),
                ExtraKey(label: "#", main: .text("#")),
                ExtraKey(label: "↑", main: .code(.up, mods: []), popupLabel: "new", popup: .bytes(Data([20]))),
                ExtraKey(label: "@", main: .text("@")),
                ExtraKey(label: "\\", main: .text("\\")),
                ExtraKey(label: "BKSP", main: .code(.backspace, mods: [])),
            ],
            [
                ExtraKey(label: "TAB", main: .code(.tab, mods: []), popupLabel: "S-TAB", popup: .code(.tab, mods: .shift)),
                ExtraKey(label: "CTRL", main: .modifier(.ctrl), popupLabel: "^C", popup: .bytes(Data([3]))),
                ExtraKey(label: "ALT", main: .modifier(.alt)),
                ExtraKey(label: "!", main: .text("!")),
                ExtraKey(label: "←", main: .code(.left, mods: []), popupLabel: "prev", popup: .bytes(Data([16]))),
                ExtraKey(label: "↓", main: .code(.down, mods: [])),
                ExtraKey(label: "→", main: .code(.right, mods: []), popupLabel: "next", popup: .bytes(Data([14]))),
                ExtraKey(label: "~", main: .text("~"), popupLabel: "^", popup: .text("^")),
                ExtraKey(label: "⏎", main: .code(.enter, mods: []), popupLabel: "\\⏎", popup: .bytes(Data([0x5C, 0x0D]))),
            ],
        ]
    }
    // いつも出ている段のキー: ESC（上へはじいて離すと exit と Enter。Android は、はじいたその場で打つ）・🎤・⏎（K/ScreenActivity.kt:500-504。間に入力欄が入る）
    public static var fixedRow: [ExtraKey] {
        [
            ExtraKey(label: "ESC", main: .code(.escape, mods: []), popupLabel: "exit", popup: .bytes(Data("exit\r".utf8)), popupOnRelease: true),
            ExtraKey(label: "🎤", main: .action(.voice)),
            ExtraKey(label: "⏎", main: .action(.submit)),
        ]
    }
}
public enum KeyRepeat {
    public static let delay = 0.35
    public static let interval = 0.05
    // popup が無く、main が文字（text）かキー（code）のときだけ、押し続けると繰り返す（修飾・操作・バイトは繰り返さない）
    public static func repeats(_ key: ExtraKey) -> Bool {
        guard key.popup == nil else { return false }
        switch key.main {
        case .text, .code: return true
        case .modifier, .bytes, .action: return false
        }
    }
}
public enum KeyPanel {
    // 閉じているときだけ、待っている修飾キーを、CTRL・ALT・⌘・⇧ の順で文字にする（開いているときは、キーの上に出るので空）
    public static func handleLabel(open: Bool, mods: KeyMods) -> String {
        if open { return "" }
        var parts: [String] = []
        if mods.contains(.ctrl) { parts.append("CTRL") }
        if mods.contains(.alt) { parts.append("ALT") }
        if mods.contains(.meta) { parts.append("⌘") }
        if mods.contains(.shift) { parts.append("⇧") }
        return parts.joined(separator: " ")
    }
}
