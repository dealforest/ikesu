/// Kotlin と同じ空白・文字の判定と切り方（文字を写す処理の4ファイルで共用）。
/// Kotlin の Char.isWhitespace は Character.isWhitespace || isSpaceChar（Zs・Zl・Zp と、制御の 0x09-0x0D・0x1C-0x1F）。
/// 正規表現の `\s`・`\d` は、Android の実機に合わせて Unicode で見る（全角の空白・数字を含む。
/// 手元の JVM の試験は ASCII だけで見るので、実機とは違う）。
enum KotlinText {
    static func isWhitespace(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x09...0x0D, 0x1C...0x1F: return true
        default: break
        }
        switch s.properties.generalCategory {
        case .spaceSeparator, .lineSeparator, .paragraphSeparator: return true
        default: return false
        }
    }

    /// Android の正規表現の `\s`（White_Space）
    static func isRegexSpace(_ s: Unicode.Scalar) -> Bool { s.properties.isWhitespace }

    static func isBlank(_ s: String) -> Bool { s.unicodeScalars.allSatisfy(isWhitespace) }

    static func trimStart(_ s: String) -> String {
        string(scalars(s).drop(while: isWhitespace))
    }

    static func trimEnd(_ s: String) -> String {
        var v = scalars(s)
        while let last = v.last, isWhitespace(last) { v.removeLast() }
        return string(v)
    }

    static func scalars(_ s: String) -> [Unicode.Scalar] { Array(s.unicodeScalars) }

    static func string<S: Sequence>(_ values: S) -> String where S.Element == Unicode.Scalar {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: values)
        return String(view)
    }

    /// 表示のマス数（0 を下限にして、各文字の幅を足す）
    static func displayWidth(_ s: String) -> Int {
        s.unicodeScalars.reduce(0) { $0 + max(0, UnicodeWidth.width($1.value)) }
    }

    /// Kotlin の UTF-16 の添字と同じ単位で数える（写す範囲の位置は全部これで比べる）
    static func utf16Count(_ s: String) -> Int { s.utf16.count }

    /// Kotlin の startsWith（字の区切りではなく、Unicode の並びで比べる）
    static func startsWith(_ s: String, _ prefix: String) -> Bool {
        scalars(s).starts(with: scalars(prefix))
    }
}

/// Turns the rows of a pane, as drawn, back into the text the program wrote for copying.
/// K/CopyText.kt の移し替え。AI の折り返しと字下げを戻す。
public enum CopyText {
    /// Rows joined inside a URL or a file path get no space: it was cut by the width, not by a space.
    /// [rowFull]: the row before the join reached the last column.
    private static func joinSpace(_ prev: String, _ body: String, rowFull: Bool = false) -> Bool {
        let tail = KotlinText.trimEnd(prev)
        guard let last = tail.unicodeScalars.last, let first = body.unicodeScalars.first else { return false }
        if !needsSpace(last, first) || Tail.urlTail(tail) { return false }
        if Tail.pathTail(tail) && (last == "/" || (rowFull && !Tail.extensionTail(tail))) { return false }
        return true
    }

    /// Whether [next] continues [row]: its first word did not fit on [row] within [width] columns.
    private static func wrapped(_ row: String, _ next: String, _ width: Int) -> Bool {
        if width <= 0 || KotlinText.isBlank(row) || KotlinText.isBlank(next) { return false }
        let body = KotlinText.trimStart(next)
        if Tail.listItemLength(body) != nil || Tail.structured(row) || Tail.structured(next) { return false }
        // A continuation keeps the paragraph's indent; a list item's text is indented under its marker.
        let rowIndent = indentOf(row)
        let rowText = KotlinText.trimStart(row)
        let paragraphIndent = Tail.listItemLength(rowText).map { rowIndent + $0 } ?? rowIndent
        let nextIndent = indentOf(next)
        if nextIndent != rowIndent && nextIndent != paragraphIndent { return false }
        let bodyScalars = KotlinText.scalars(body)
        let first = bodyScalars[0]
        // 先頭が ASCII なら空白までの語。そうでなければ先頭の1字だけ（Kotlin は UTF-16 の1単位で切るので、
        // 字の外の1字（非 BMP）は単独の代理になり幅0。その数え方をそのまま移す）
        let firstWidth: Int
        if first.value < 0x80 {
            firstWidth = KotlinText.displayWidth(KotlinText.string(bodyScalars.prefix(while: { $0 != " " })))
        } else {
            firstWidth = first.value > 0xFFFF ? 0 : UnicodeWidth.width(first.value)
        }
        let gap = joinSpace(row, body) ? 1 : 0
        return KotlinText.displayWidth(row) + gap + firstWidth > width
    }

    private static func needsSpace(_ before: Unicode.Scalar, _ after: Unicode.Scalar) -> Bool {
        before.value < 0x80 && after.value < 0x80 &&
            !KotlinText.isWhitespace(before) && !KotlinText.isWhitespace(after)
    }

    /// 先頭から続く空白（' '）の数。全部が空白なら、その長さ。
    private static func indentOf(_ line: String) -> Int {
        let s = KotlinText.scalars(line)
        return s.prefix(while: { $0 == " " }).count
    }

    public static func unwrap(rows: [String], width: Int) -> String {
        let lines = rows.map(KotlinText.trimEnd)
        let shared = lines.filter { !KotlinText.isBlank($0) }.map(indentOf).min() ?? 0
        var out = ""
        // out の最後の改行の後ろ（Kotlin の out.substring(out.lastIndexOf('\n') + 1)）。外すたびに数え直さないよう、足すときに持つ。
        var built = ""
        func emit(_ piece: String) {
            let sc = KotlinText.scalars(piece)
            if let k = sc.lastIndex(of: "\n") {
                built = KotlinText.string(sc[(k + 1)...])
            } else {
                built += piece
            }
            out += piece
        }
        var previous: String? = nil
        var inFence = false
        for raw in lines {
            let line: String
            if KotlinText.isBlank(raw) {
                line = ""
            } else {
                line = KotlinText.string(KotlinText.scalars(raw).dropFirst(min(shared, raw.unicodeScalars.count)))
            }
            let fence = KotlinText.startsWith(KotlinText.trimStart(raw), "```")
            // Inside a code fence every row stays as it is.
            if let prev = previous, !inFence, !fence, wrapped(prev, raw, width) {
                let body = KotlinText.trimStart(line)
                if !built.isEmpty && joinSpace(built, body, rowFull: KotlinText.displayWidth(prev) >= width) {
                    emit(" ")
                }
                emit(body)
            } else {
                if previous != nil { emit("\n") }
                emit(line)
            }
            if fence { inFence.toggle() }
            previous = raw
        }
        // Kotlin の trimEnd('\n'): 末尾の改行だけを外す
        var sc = KotlinText.scalars(out)
        while sc.last == "\n" { sc.removeLast() }
        return KotlinText.string(sc)
    }
}

/// 行の末尾の形（正規表現の代わり。Java の既定の意味で、1回の走査で済む）。
enum Tail {
    private static let markers: Set<UInt32> = [
        0x2D, 0x2A, 0x2B, 0x3E, 0x2022, 0x30FB, 0x25BC, 0x25B6, 0x25A0, 0x25A1, 0x25C6, 0x25CF, 0x25CB,
        0x2713, 0x2714, 0x2610, 0x2612, 0x23FA, 0x23BF,
    ] // - * + > • ・ ▼ ▶ ■ □ ◆ ● ○ ✓ ✔ ☐ ☒ ⏺ ⎿

    /// `^(?:[-*+>•・▼▶■□◆●○✓✔☐☒⏺⎿]|\d+[.)]|[A-Za-z][.)])(?:\s|$)` の、一致の長さ（マーカーと続く空白 1 字まで）。合わなければ nil。
    static func listItemLength(_ text: String) -> Int? {
        let s = KotlinText.scalars(text)
        guard let first = s.first else { return nil }
        var marker = 0
        if markers.contains(first.value) {
            marker = 1
        } else if isRegexDigit(first) {
            var k = 0
            while k < s.count, isRegexDigit(s[k]) { k += 1 }
            guard k < s.count, s[k] == "." || s[k] == ")" else { return nil }
            marker = k + 1
        } else if isLetter(first) {
            guard s.count > 1, s[1] == "." || s[1] == ")" else { return nil }
            marker = 2
        } else {
            return nil
        }
        // Kotlin の find(...).value は、続く空白 1 字（(?:\s|$) の \s）も含む
        if marker == s.count { return marker }
        if KotlinText.isRegexSpace(s[marker]) { return marker + 1 }
        return nil
    }

    /// `[|│┃┆┊─━┌┐└┘├┤┬┴┼]` を含む、または `^\s*```` で始まる
    static func structured(_ row: String) -> Bool {
        let s = KotlinText.scalars(row)
        if s.contains(where: { structuredChars.contains($0.value) }) { return true }
        let lead = s.prefix(while: KotlinText.isRegexSpace).count
        return KotlinText.startsWith(KotlinText.string(s.dropFirst(lead)), "```")
    }

    private static let structuredChars: Set<UInt32> = [
        0x7C, 0x2502, 0x2503, 0x2506, 0x2508, 0x250A, 0x2500, 0x2501, 0x250C, 0x2510, 0x2514, 0x2518,
        0x251C, 0x2524, 0x252C, 0x2534, 0x253C,
    ]

    /// `[a-z][a-z0-9+.-]*://\S*$`（ASCII の大文字小文字を同じに扱う）
    static func urlTail(_ tail: String) -> Bool {
        let s = KotlinText.scalars(tail)
        var lastSpace = -1
        for (i, c) in s.enumerated() where KotlinText.isRegexSpace(c) { lastSpace = i }
        guard s.count >= 3 else { return false }
        for k in 0..<(s.count - 2) where s[k] == ":" && s[k + 1] == "/" && s[k + 2] == "/" && lastSpace < k + 3 {
            var j = k
            while j > 0, isSchemeChar(s[j - 1]) { j -= 1 }
            if s[j..<k].contains(where: isLetter) { return true }
        }
        return false
    }

    /// `(?:^|\s)~?/\S*$`: 最後の空白の後ろの語が、`/` か `~/` で始まる
    static func pathTail(_ tail: String) -> Bool {
        let s = KotlinText.scalars(tail)
        let start = (s.lastIndex(where: KotlinText.isRegexSpace) ?? -1) + 1
        let token = s[start...]
        if token.first == "/" { return true }
        return token.count >= 2 && token.first == "~" && token.dropFirst().first == "/"
    }

    /// `\.[A-Za-z0-9]{1,5}$`
    static func extensionTail(_ tail: String) -> Bool {
        let s = KotlinText.scalars(tail)
        for len in 1...5 where s.count >= len + 1 {
            let dot = s.count - len - 1
            if s[dot] == "." && s[(dot + 1)...].allSatisfy(isAlnum) { return true }
        }
        return false
    }

    /// Android の正規表現の `\d`（全角の数字なども含む）
    static func isRegexDigit(_ s: Unicode.Scalar) -> Bool { s.properties.generalCategory == .decimalNumber }
    static func isDigit(_ s: Unicode.Scalar) -> Bool { s.value >= 0x30 && s.value <= 0x39 }
    static func isLetter(_ s: Unicode.Scalar) -> Bool {
        (s.value >= 0x41 && s.value <= 0x5A) || (s.value >= 0x61 && s.value <= 0x7A)
    }
    static func isAlnum(_ s: Unicode.Scalar) -> Bool { isDigit(s) || isLetter(s) }
    static func isSchemeChar(_ s: Unicode.Scalar) -> Bool {
        isAlnum(s) || s == "+" || s == "." || s == "-"
    }
}
