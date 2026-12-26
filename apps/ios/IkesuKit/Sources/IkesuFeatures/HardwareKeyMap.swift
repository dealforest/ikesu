import Foundation
import IkesuCore
/// 外付けキーボードのキー → PC へ送る通。**決まりは、ここ1か所**（HardwareKeyController は、UIKey の値を渡すだけ）。測って確かめた値の表は、設計 6.3
public enum HardwareKeyMap {
    /// usage = UIKey.keyCode（UIKeyboardHIDUsage）の生の値。characters = UIKey.characters。charactersIgnoringModifiers = UIKey.charactersIgnoringModifiers。**上から順に当てはめる**:
    /// 1. **番号が特別なキー** → KeyBytes.code(そのキー, mods: mods, cursorApp: cursorApp)。**文字は見ない**（矢印の characters は "UIKeyInputUpArrow" という文字列、Shift+↑ は 0x1E）。
    ///    矢印（79〜82）・Home（74）・End（77）・PageUp（75）・PageDown（78）・F1〜F12（58〜69）・Esc（41）・Tab（43）・Return（40）とテンキーの Enter（88）= .enter・削除（42）= .backspace・前方削除（76）= .delete・Insert（73）
    /// 2. **characters が "UIKeyInputEscape"**（⌘+. = Esc の無いキーボードの Esc。iOS が、番号 55・修飾なしで渡す）→ KeyBytes.code(.escape, mods: mods, cursorApp: cursorApp)。
    /// 3. **修飾キーだけ**（224〜231。知らせは来る）→ nil。
    /// 4. **⌘ が無く、Ctrl があり、characters が制御文字1つ**（0x20 未満か 0x7F）→ その1バイトをそのまま送る。Option があれば、前に ESC（0x1B）を付ける（Ctrl+a は 0x01、Ctrl+Shift+- は 0x1F。iOS が作った値を使う）。
    /// 5. **⌘ か Ctrl がある** → KeyBytes.text(charactersIgnoringModifiers, mods: mods)。charactersIgnoringModifiers が空なら nil（Ctrl+空白は、ここで 0x00 になる）。
    /// 6. **それ以外** → characters が**印字できる文字**なら KeyBytes.text(characters, mods: [])（**修飾を付けない**。Shift は、もう文字に入っている。Option は、iOS が作った文字のまま = Option+b は ∫、日本語配列の Option+¥ は \。
    ///    Android も unicodeChar をそのまま送る = K/ScreenActivity.kt:1514）。**"UIKeyInput" で始まる物・0x20 未満や 0x7F を含む物・空は nil**（F13〜F19 や、次の文字を待つ Option+e）
    public static func bytes(usage: Int, characters: String, charactersIgnoringModifiers: String, mods: KeyMods, cursorApp: Bool) -> Data? {
        // 1
        if let key = specialKey(usage) {
            return KeyBytes.code(key, mods: mods, cursorApp: cursorApp)
        }
        // 2
        if characters == "UIKeyInputEscape" {
            return KeyBytes.code(.escape, mods: mods, cursorApp: cursorApp)
        }
        // 3
        if (224...231).contains(usage) {
            return nil
        }
        let scalars = Array(characters.unicodeScalars)
        // 4
        if !mods.contains(.meta), mods.contains(.ctrl), scalars.count == 1, isControl(scalars[0]) {
            let byte = Data([UInt8(scalars[0].value)])
            return mods.contains(.alt) ? Data([0x1B]) + byte : byte
        }
        // 5
        if mods.contains(.meta) || mods.contains(.ctrl) {
            if charactersIgnoringModifiers.isEmpty { return nil }
            return KeyBytes.text(charactersIgnoringModifiers, mods: mods)
        }
        // 6
        if characters.isEmpty || characters.hasPrefix("UIKeyInput") || scalars.contains(where: isControl) { return nil }
        return KeyBytes.text(characters, mods: [])
    }

    /// 押し続けで、くり返すか。**false は2つ**: ⌘ 付き（離した知らせが来ないことがある）・修飾キーだけ（224〜231）
    public static func repeats(usage: Int, mods: KeyMods) -> Bool {
        if mods.contains(.meta) { return false }
        if (224...231).contains(usage) { return false }
        return true
    }

    /// 1 の番号の表（上の決まりの1だけ）
    private static func specialKey(_ usage: Int) -> TermKey? {
        switch usage {
        case 79: return .right
        case 80: return .left
        case 81: return .down
        case 82: return .up
        case 74: return .home
        case 77: return .end
        case 75: return .pageUp
        case 78: return .pageDown
        case 58...69: return .f(usage - 57)
        case 41: return .escape
        case 43: return .tab
        case 40, 88: return .enter
        case 42: return .backspace
        case 76: return .delete
        case 73: return .insert
        default: return nil
        }
    }

    /// 0x20 未満か 0x7F（制御文字）
    private static func isControl(_ s: Unicode.Scalar) -> Bool {
        s.value < 0x20 || s.value == 0x7F
    }
}
