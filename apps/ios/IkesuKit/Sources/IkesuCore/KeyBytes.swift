import Foundation
public enum TermKey: Sendable, Equatable { case enter, tab, escape, backspace, delete, up, down, left, right, home, end, pageUp, pageDown, insert, f(Int) }
public struct KeyMods: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }   // 渡された値をそのまま持つ
    public static let shift = KeyMods(rawValue: 1), alt = KeyMods(rawValue: 2), ctrl = KeyMods(rawValue: 4), meta = KeyMods(rawValue: 8)   // 値は Kotlin の SHIFT・ALT・CTRL・SUPER と同じ（K/ScreenActivity.kt:104）
}
public enum KeyBytes {
    public static func text(_ s: String, mods: KeyMods) -> Data {
        // 1文字（Unicode のスカラーが1つ）だけに修飾キーを付ける。それ以外は、そのまま送る。
        let scalars = Array(s.unicodeScalars)
        if mods.isEmpty || scalars.count != 1 { return Data(s.utf8) }
        var cp = scalars[0]
        // ⌘ には、バイトの形が無いので、kitty の super の印（CSI u）で送る。ikesu はこれを読む。
        if mods.contains(.meta) {
            return bytes("\u{1B}[\(lowerScalar(cp).value);\(1 + mods.rawValue)u")
        }
        if mods.contains(.shift) { cp = upperScalar(cp) }
        var out = Data(String(Character(cp)).utf8)
        if mods.contains(.ctrl) {
            let c = upperScalar(cp)
            if (0x40...0x5F).contains(c.value) {
                out = Data([UInt8(c.value & 0x1F)])
            } else if cp == " " {
                out = Data([0])
            } else if cp == "?" {
                out = Data([0x7F])
            }
        }
        if mods.contains(.alt) { out = Data([27]) + out }
        return out
    }

    public static func code(_ key: TermKey, mods: KeyMods, cursorApp: Bool) -> Data? {
        // Legacy TAB と Ctrl+TAB は 0x09 を共有するので、Ctrl を残すために CSI u にする。
        if key == .tab && mods.contains(.ctrl) { return bytes("\u{1B}[9;\(1 + mods.rawValue)u") }
        if mods.contains(.meta) {
            switch key {
            case .up: return bytes("\u{1B}[1;\(1 + mods.rawValue)A")
            case .down: return bytes("\u{1B}[1;\(1 + mods.rawValue)B")
            case .right: return bytes("\u{1B}[1;\(1 + mods.rawValue)C")
            case .left: return bytes("\u{1B}[1;\(1 + mods.rawValue)D")
            default: break
            }
            let base: Int
            switch key {
            case .enter: base = 13
            case .tab: base = 9
            case .backspace: base = 127
            case .escape: base = 27
            default: return nil
            }
            return bytes("\u{1B}[\(base);\(1 + mods.rawValue)u")
        }
        // 縦横の修飾（⇧・ALT・CTRL）だけを、xterm の数字（1 + 合計）で表す。
        let vt = mods.intersection([.shift, .alt, .ctrl])
        let modParam = 1 + vt.rawValue
        func arrowOrHomeEnd(_ letter: String) -> Data {
            if !vt.isEmpty { return bytes("\u{1B}[1;\(modParam)\(letter)") }
            if cursorApp { return bytes("\u{1B}O\(letter)") }
            return bytes("\u{1B}[\(letter)")
        }
        func tilde(_ num: Int) -> Data {
            vt.isEmpty ? bytes("\u{1B}[\(num)~") : bytes("\u{1B}[\(num);\(modParam)~")
        }
        func ss3Function(_ letter: String) -> Data {
            vt.isEmpty ? bytes("\u{1B}O\(letter)") : bytes("\u{1B}[1;\(modParam)\(letter)")
        }
        switch key {
        case .up: return arrowOrHomeEnd("A")
        case .down: return arrowOrHomeEnd("B")
        case .right: return arrowOrHomeEnd("C")
        case .left: return arrowOrHomeEnd("D")
        case .home: return arrowOrHomeEnd("H")
        case .end: return arrowOrHomeEnd("F")
        case .insert: return tilde(2)
        case .delete: return tilde(3)
        case .pageUp: return tilde(5)
        case .pageDown: return tilde(6)
        case .f(let n):
            switch n {
            case 1: return ss3Function("P")
            case 2: return ss3Function("Q")
            case 3: return ss3Function("R")
            case 4: return ss3Function("S")
            case 5: return tilde(15)
            case 6: return tilde(17)
            case 7: return tilde(18)
            case 8: return tilde(19)
            case 9: return tilde(20)
            case 10: return tilde(21)
            case 11: return tilde(23)
            case 12: return tilde(24)
            default: return nil
            }
        case .tab:
            if vt.isEmpty { return Data([9]) }
            if vt == .shift { return bytes("\u{1B}[Z") }
            if vt == .alt { return bytes("\u{1B}\t") }
            return bytes("\u{1B}[9;\(modParam)u")
        case .enter:
            if vt.isEmpty { return Data([13]) }
            if vt == .alt { return bytes("\u{1B}\r") }
            return bytes("\u{1B}[13;\(modParam)u")
        case .backspace:
            if vt.isEmpty { return Data([0x7F]) }
            if vt == .alt { return Data([27, 0x7F]) }
            if vt == .ctrl { return Data([0x08]) }
            return bytes("\u{1B}[127;\(modParam)u")
        case .escape:
            return vt.contains(.alt) ? Data([27, 27]) : Data([27])
        }
    }
    public static func wheel(up: Bool, col: Int, row: Int) -> Data {
        bytes("\u{1B}[<\(up ? 64 : 65);\(col);\(row)M")   // SGR のマウスの回転。上は古い行を見る（ikesu が自分の履歴を動かすか、アプリへ渡す）
    }
    public static func click(col: Int, row: Int, button: Int = 0) -> Data {
        bytes("\u{1B}[<\(button);\(col);\(row)M\u{1B}[<\(button);\(col);\(row)m")   // SGR のクリック（押すと離す）。1 から始まる桁・行
    }
    public static func paste(_ s: String) -> Data {
        // ESC を除き、全体を1回だけ囲む（K/ScreenActivity.kt:212 と同じ）。
        // バイトで除く: 文字の置き換え（replacingOccurrences）は、ESC の直後に結合文字があると見落とす。
        bytes("\u{1B}[200~") + Data(s.utf8.filter { $0 != 0x1B }) + bytes("\u{1B}[201~")
    }

    private static func bytes(_ s: String) -> Data { Data(s.utf8) }

    // 1文字の大文字・小文字（Java の Character.toUpperCase と同じく、1文字に変換できるときだけ変える）
    private static func upperScalar(_ s: Unicode.Scalar) -> Unicode.Scalar {
        let m = s.properties.uppercaseMapping.unicodeScalars
        if m.count == 1, let u = m.first { return u }
        return s
    }
    private static func lowerScalar(_ s: Unicode.Scalar) -> Unicode.Scalar {
        let m = s.properties.lowercaseMapping.unicodeScalars
        if m.count == 1, let l = m.first { return l }
        return s
    }
}
