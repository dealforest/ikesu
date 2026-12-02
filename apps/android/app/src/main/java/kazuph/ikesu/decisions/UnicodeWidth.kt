package kazuph.ikesu.decisions

/** Terminal cell display width (0, 1, or 2 columns) for a Unicode code point, without external native/Termux dependencies. */
internal object UnicodeWidth {
    fun width(cp: Int): Int {
        if (cp <= 0 || cp < 0x20 || cp in 0x7f..0x9f) return 0
        if (cp in 0x1160..0x11ff || cp in 0xd7b0..0xd7ff) return 0
        if (cp in 0xfe00..0xfe0f || cp in 0xe0100..0xe01ef) return 0
        if (cp in 0x200b..0x200f || cp in 0x202a..0x202e || cp in 0x2060..0x206f || cp == 0xfeff) return 0
        when (Character.getType(cp).toByte()) {
            Character.NON_SPACING_MARK,
            Character.ENCLOSING_MARK,
            Character.FORMAT,
            Character.CONTROL,
            Character.SURROGATE -> return 0
        }
        return if (isWide(cp)) 2 else 1
    }

    private fun isWide(cp: Int): Boolean = cp >= 0x1100 && (
        cp <= 0x115f ||
            cp == 0x231a || cp == 0x231b ||
            cp == 0x2329 || cp == 0x232a ||
            cp in 0x23e9..0x23ec || cp == 0x23f0 || cp == 0x23f3 ||
            cp in 0x25fd..0x25fe ||
            cp == 0x2614 || cp == 0x2615 ||
            cp in 0x2648..0x2653 ||
            cp == 0x267f || cp == 0x2693 || cp == 0x26a1 ||
            cp in 0x26aa..0x26ab ||
            cp in 0x26bd..0x26be ||
            cp in 0x26c4..0x26c5 ||
            cp == 0x26ce || cp == 0x26d4 || cp == 0x26ea ||
            cp in 0x26f2..0x26f3 || cp == 0x26f5 || cp == 0x26fa || cp == 0x26fd ||
            cp == 0x2705 || cp in 0x270a..0x270b || cp == 0x2728 ||
            cp == 0x274c || cp == 0x274e || cp in 0x2753..0x2755 || cp == 0x2757 ||
            cp in 0x2795..0x2797 || cp == 0x27b0 || cp == 0x27bf ||
            cp in 0x2b1b..0x2b1c || cp == 0x2b50 || cp == 0x2b55 ||
            cp in 0x2e80..0x303e ||
            cp in 0x3040..0x3247 ||
            cp in 0x3250..0x4dbf ||
            cp in 0x4e00..0xa4cf ||
            cp in 0xa960..0xa97f ||
            cp in 0xac00..0xd7a3 ||
            cp in 0xf900..0xfaff ||
            cp in 0xfe10..0xfe19 ||
            cp in 0xfe30..0xfe6f ||
            cp in 0xff01..0xff60 ||
            cp in 0xffe0..0xffe6 ||
            cp in 0x1f300..0x1f64f ||
            cp in 0x1f680..0x1f6ff ||
            cp in 0x1f900..0x1faff ||
            cp in 0x20000..0x3fffd
        )
}
