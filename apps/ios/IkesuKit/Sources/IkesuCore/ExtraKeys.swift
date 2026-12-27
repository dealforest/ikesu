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
/// 追加のキーの並べ方。キーそのもの（ラベル・中身・上へはじいたとき）は、どの並べ方でも ExtraKeys.rows と同じ物
public enum KeyLayout: Equatable, Sendable {
    case rows         // ふつう: 3段を全部出す（Android と同じ並び）
    case strip        // 縦が短い画面（横向きの iPhone）: 1段。キーボードを一緒に出しても、上の帯と端末が残る
    case narrowStrip  // 縦が短く、幅も足りない（大きい iPhone の横向きでパネルを並べた時など）: 1段のまま、組を細かく分ける
    case grid         // 文字が大きくて、3段の1つの幅に名前が入らない: 1段に4つまで

    /// 切り替えて出す1組。name は切り替えのボタンの文字、spoken は読み上げ（「<spoken>のキーを出す」）
    public struct Page: Equatable, Sendable {
        public let name: String
        public let spoken: String
        public let rows: [[ExtraKey]]
        /// この組にある修飾キー（ここに無い修飾キーが待っている時は、取っ手の文字で見せる）
        public var modifiers: KeyMods {
            rows.joined().reduce(into: []) { mods, key in
                if case .modifier(let m) = key.main { mods.formUnion(m) }
            }
        }
    }

    /// キーの間の空き
    public static let spacing = 4.0
    /// キーの名前を、列に入れるために縮めてよい割合。これより縮むなら、3段をやめる
    public static let smallestScale = 0.7
    /// 1段の時の、縮めてよい割合。これより縮むなら、組を細かく分ける
    public static let smallestStripScale = 0.6
    /// 1段の時の文字は accessibility1 まで（画面の側が上限を付ける）なので、名前の幅も、そこまでで見積もる
    public static let largestStripLabel = 72.0

    /// 1段の時に、取っ手・組の切り替え・「キーボードを閉じる」が使う幅（キーとの空きを含む）
    public static func stripButtons(labelWidth: Double) -> Double {
        max(3 * 44, min(labelWidth, largestStripLabel) * 2.2) + 3 * spacing
    }

    /// width = 段の幅（まだ測っていなければ 0）。labelWidth = いちばん長い名前（BKSP）の、今の文字の大きさでの幅
    public static func resolve(compactHeight: Bool, width: Double, labelWidth: Double) -> KeyLayout {
        if compactHeight {
            guard width > 0 else { return .strip }
            let cell = cellWidth(width - stripButtons(labelWidth: labelWidth), columns: strip.columns)
            return cell < min(labelWidth, largestStripLabel) * smallestStripScale ? .narrowStrip : .strip
        }
        guard width > 0 else { return .rows }
        return cellWidth(width, columns: rows.columns) < labelWidth * smallestScale ? .grid : .rows
    }

    /// いちばん多い段の、キーの数
    public var columns: Int { pages.flatMap(\.rows).map(\.count).max() ?? 1 }

    /// 1つのキーの幅
    public static func cellWidth(_ width: Double, columns: Int) -> Double {
        (width - spacing * Double(columns - 1)) / Double(columns)
    }

    /// 切り替えて出す組。1組だけなら、切り替えのボタンは出さない（ボタンは、画面が最後の段の右に足す）
    public var pages: [Page] {
        switch self {
        case .rows:
            return [Page(name: "", spoken: "", rows: ExtraKeys.rows)]
        case .strip:
            return [Page(name: "矢印", spoken: "矢印と修飾", rows: [Self.keys("TAB", "CTRL", "ALT", "⇧", "⌘", "←", "↓", "↑", "→", "BKSP", "⏎")]),
                    Page(name: "記号", spoken: "記号と貼付", rows: [Self.keys("^T", "貼付", "📎", "|", "$", "/", "#", "@", "\\", "!", "~")])]
        case .narrowStrip:
            return [Page(name: "矢印", spoken: "矢印と Enter", rows: [Self.keys("←", "↓", "↑", "→", "BKSP", "⏎")]),
                    Page(name: "修飾", spoken: "修飾と TAB", rows: [Self.keys("TAB", "CTRL", "ALT", "⇧", "⌘", "^T")]),
                    Page(name: "ほか", spoken: "貼付とファイル", rows: [Self.keys("貼付", "📎", "|", "$", "/")]),
                    Page(name: "記号", spoken: "記号", rows: [Self.keys("#", "@", "\\", "!", "~")])]
        case .grid:
            return [Page(name: "矢印", spoken: "矢印と修飾",
                         rows: [Self.keys("TAB", "CTRL", "ALT", "BKSP"), Self.keys("⇧", "↑", "⌘", "⏎"), Self.keys("←", "↓", "→")]),
                    Page(name: "記号", spoken: "記号と貼付",
                         rows: [Self.keys("^T", "貼付", "📎", "|"), Self.keys("$", "/", "#", "@"), Self.keys("\\", "!", "~")])]
        }
    }

    private static func keys(_ labels: String...) -> [ExtraKey] {
        let all = ExtraKeys.rows.flatMap { $0 }
        return labels.compactMap { label in all.first { $0.label == label } }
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
    // 待っている修飾キーを、CTRL・ALT・⌘・⇧ の順で文字にする。開いているときは、今の組に出ているキー（visible）は色で分かるので除く（全部出ていれば空）
    public static func handleLabel(open: Bool, mods: KeyMods, visible: KeyMods = [.ctrl, .alt, .meta, .shift]) -> String {
        let mods = open ? mods.subtracting(visible) : mods
        var parts: [String] = []
        if mods.contains(.ctrl) { parts.append("CTRL") }
        if mods.contains(.alt) { parts.append("ALT") }
        if mods.contains(.meta) { parts.append("⌘") }
        if mods.contains(.shift) { parts.append("⇧") }
        return parts.joined(separator: " ")
    }
}
