/// 端末のマス幅（0・1・2）。Kotlin の UnicodeWidth.kt と同じ範囲の表（外部の辞書を使わない）。
public enum UnicodeWidth {
    /// 1つの字（コードポイント）のマス数。0 は結合文字・幅0・制御文字・単独の代理。2 は全角。それ以外は 1。
    public static func width(_ scalar: UInt32) -> Int {
        let cp = scalar
        // ASCII の速い道（表と同じ答え）
        if cp >= 0x20 && cp < 0x7F { return 1 }
        if cp < 0x20 || (0x7F...0x9F).contains(cp) { return 0 }
        if (0x1160...0x11FF).contains(cp) || (0xD7B0...0xD7FF).contains(cp) { return 0 }
        if (0xFE00...0xFE0F).contains(cp) || (0xE0100...0xE01EF).contains(cp) { return 0 }
        if (0x200B...0x200F).contains(cp) || (0x202A...0x202E).contains(cp) || (0x2060...0x206F).contains(cp) || cp == 0xFEFF {
            return 0
        }
        // 単独の代理（0xD800...0xDFFF）は Unicode.Scalar にならない。Kotlin の SURROGATE と同じく 0。
        guard let s = Unicode.Scalar(cp) else { return 0 }
        switch s.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format, .control, .surrogate:
            return 0
        default:
            return isWide(cp) ? 2 : 1
        }
    }

    private static func isWide(_ cp: UInt32) -> Bool {
        guard cp >= 0x1100 else { return false }
        switch cp {
        case 0x1100...0x115F,
             0x231A, 0x231B, 0x2329, 0x232A,
             0x23E9...0x23EC, 0x23F0, 0x23F3,
             0x25FD...0x25FE,
             0x2614, 0x2615,
             0x2648...0x2653,
             0x267F, 0x2693, 0x26A1,
             0x26AA...0x26AB,
             0x26BD...0x26BE,
             0x26C4...0x26C5,
             0x26CE, 0x26D4, 0x26EA,
             0x26F2...0x26F3, 0x26F5, 0x26FA, 0x26FD,
             0x2705, 0x270A...0x270B, 0x2728,
             0x274C, 0x274E, 0x2753...0x2755, 0x2757,
             0x2795...0x2797, 0x27B0, 0x27BF,
             0x2B1B...0x2B1C, 0x2B50, 0x2B55,
             0x2E80...0x303E,
             0x3040...0x3247,
             0x3250...0x4DBF,
             0x4E00...0xA4CF,
             0xA960...0xA97F,
             0xAC00...0xD7A3,
             0xF900...0xFAFF,
             0xFE10...0xFE19,
             0xFE30...0xFE6F,
             0xFF01...0xFF60,
             0xFFE0...0xFFE6,
             0x1F300...0x1F64F,
             0x1F680...0x1F6FF,
             0x1F900...0x1FAFF,
             0x20000...0x3FFFD:
            return true
        default:
            return false
        }
    }
}
