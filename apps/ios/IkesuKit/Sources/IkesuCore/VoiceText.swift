public enum VoiceText {
    // 声の文字を、入力欄の今の文に足す（VoiceInput.kt:110-116 と同じ決まり）。
    // 空の文字は何も足さない。入力欄が空白だけなら、声の文字だけにする。
    // 行末が改行か空白なら、そのまま続ける。ほかは改行を1つ挟んで、次の行に置く。
    public static func append(existing: String, spoken: String) -> String {
        if spoken.isEmpty { return existing }
        if existing.unicodeScalars.allSatisfy(isKotlinWhitespace) { return spoken }
        if let last = existing.unicodeScalars.last, last == "\n" || last == " " { return existing + spoken }
        return existing + "\n" + spoken
    }

    // 声の文字を、PC の画面へ打てる文字にする（ScreenActivity.kt:1065）。
    // 改行・タブ・復帰の続いた分は、まとめて空白1つに替える（Enter を押させないため）。
    // そのほかの制御文字（U+0000〜U+001F と U+007F）は除く。
    public static func forTyping(_ spoken: String) -> String {
        var out = String.UnicodeScalarView()
        var inBreakRun = false
        for scalar in spoken.unicodeScalars {
            if scalar == "\r" || scalar == "\n" || scalar == "\t" {
                if !inBreakRun { out.append(" ") }
                inBreakRun = true
                continue
            }
            inBreakRun = false
            if isControlForTyping(scalar) { continue }
            out.append(scalar)
        }
        return String(out)
    }

    // Kotlin の isBlank（Char.isWhitespace）に合わせる。
    // Kotlin は、改行しない空白（U+00A0 など）と U+001C〜U+001F も空白に数え、U+0085 は数えない。
    private static func isKotlinWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x1C...0x1F: return true
        case 0x85: return false
        default: return scalar.properties.isWhitespace
        }
    }

    // Java の \p{Cntrl}（ASCII の制御文字と DEL）に合わせる。
    private static func isControlForTyping(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value <= 0x1F || scalar.value == 0x7F
    }
}
