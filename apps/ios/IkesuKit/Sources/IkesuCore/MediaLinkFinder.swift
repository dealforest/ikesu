public struct DetectedMediaLink: Equatable, Sendable {
    public let range: Range<Int>          // UTF-16 の位置（Kotlin の IntRange と同じ数え方。終わりは含まない）
    public let raw: String
    public let normalizedPath: String
    public let displayName: String
    public let kind: String               // "image"・"video"・"html"
    public init(range: Range<Int>, raw: String, normalizedPath: String, displayName: String, kind: String) {
        self.range = range
        self.raw = raw
        self.normalizedPath = normalizedPath
        self.displayName = displayName
        self.kind = kind
    }
}

/// K/MediaLinkFinder.kt の移し替え。Kotlin の正規表現は、同じ記号が続くと1つずつ後ろまで探し直して2次の時間になるので、
/// 区切りの位置を前もって1回ずつ数えて、1回の走査で全部を見つける。結果（範囲・順・重複の扱い）は Kotlin と同じ。
/// 文字は UTF-16 の単位で見る（Kotlin の添字と同じ）。
public enum MediaLinkFinder {
    public static func kindOf(_ path: String) -> String {
        let scalars = Array(path.unicodeScalars)
        guard let dot = scalars.lastIndex(of: ".") else { return "" }
        let ext = KotlinText.string(scalars[(dot + 1)...]).lowercased()
        switch ext {
        case "html", "htm": return "html"
        case "mp4", "mov", "m4v", "webm", "ogv", "ogg": return "video"
        case "png", "jpg", "jpeg", "gif", "webp": return "image"
        default: return ""
        }
    }

    public static func normalize(_ raw: String) -> String? {
        let trimmed = KotlinText.trimEnd(KotlinText.trimStart(raw))
        if trimmed.isEmpty || trimmed.unicodeScalars.contains("\u{0}") { return nil }
        let units = Array(trimmed.utf16)
        let path: String
        if Scan.equalsIgnoringASCIICase(units, 0, Scan.fileScheme) {
            let rest = Array(units[Scan.fileScheme.count...])
            let withoutHost: [UInt16]
            if Scan.equalsIgnoringASCIICase(rest, 0, Scan.localhostSlash) {
                withoutHost = Array(rest[(Scan.localhostSlash.count - 1)...])
            } else if rest.first == 0x2F {
                withoutHost = rest
            } else {
                return nil
            }
            // %XX だけを復号する（+ は空白にしない。パスとして正しいのは +）。不正な %XX は失敗。
            guard let decoded = percentDecode(String(decoding: withoutHost, as: UTF16.self)) else { return nil }
            path = decoded
        } else {
            path = trimmed
        }
        let pathUnits = Array(path.utf16)
        let absolute = pathUnits.first == 0x2F
        let home = pathUnits.count >= 2 && pathUnits[0] == 0x7E && pathUnits[1] == 0x2F
        if !(absolute || home) { return nil }
        return kindOf(path).isEmpty ? nil : path
    }

    /// 文の中のパス。同じパスは最初の1つだけ（メニュー・添付の一覧に、同じ物を並べない）
    public static func findAll(_ text: String) -> [DetectedMediaLink] {
        // 同じパスは、UTF-16 の並びが同じものだけ（Swift の == は、合成済みの é と e＋結合アクセントを同じと見るので使わない）
        var seen = Set<[UInt16]>()
        return occurrences(text).filter { seen.insert(Array($0.normalizedPath.utf16)).inserted }
    }

    /// 文の中のパスを、出てきた所ごとに全部。位置の順（同じ位置は見つけた順）
    private static func occurrences(_ text: String) -> [DetectedMediaLink] {
        if text.isEmpty { return [] }
        var scan = Scan(Array(text.utf16))
        var found: [DetectedMediaLink] = []
        var covered: [Range<Int>] = []          // Markdown のリンクの範囲（昇順、重ならない）

        // Markdown のリンク: !?\[[^\]\n]*\]\(\s*(?:<([^>\n]+\.EXT>)|([^\s)]+\.EXT))(?:\s+["'][^"'\n]*["'])?\s*\)
        // 「](」が無ければ一致しない（前もって見て、表を作らずに済ませる）
        var s = 0
        while s < scan.n && scan.hasMarkdownClose {
            var hit: (end: Int, raw: String)? = nil
            if scan.u[s] == 0x21, s + 1 < scan.n, scan.u[s + 1] == 0x5B {        // "!["
                hit = scan.markdownAt(bracket: s + 1)
            } else if scan.u[s] == 0x5B {                                       // "["
                hit = scan.markdownAt(bracket: s)
            }
            if let h = hit {
                let raw = KotlinText.trimEnd(KotlinText.trimStart(h.raw))
                if let normalized = normalize(raw) {
                    found.append(makeLink(range: s..<h.end, raw: raw, normalized: normalized))
                    covered.append(s..<h.end)
                }
                s = h.end
            } else {
                s += 1
            }
        }

        // 直接書いたパス: (?:file://[^\s<>"'`]+?|(?:~/|/)[^\s<>"'`()\[\]{}「」『』【】、。，,;!?]+?)\.EXT(?=$|[区切り])
        // 覆われた所と重なったら捨てる（Kotlin と同じ。捨てても、探す位置は一致した所の後ろから続ける）
        // 拡張子には「.」が要るので、「.」が無ければ一致しない
        s = 0
        while s < scan.n && scan.hasDot {
            if let end = scan.plainEnd(at: s) {
                let range = s..<end
                if !overlapsCovered(range, covered) {
                    let raw = String(decoding: scan.u[range], as: UTF16.self)
                    if let normalized = normalize(raw) {
                        found.append(makeLink(range: range, raw: raw, normalized: normalized))
                    }
                }
                s = end
            } else {
                s += 1
            }
        }

        return found.enumerated().sorted { a, b in
            a.element.range.lowerBound != b.element.range.lowerBound
                ? a.element.range.lowerBound < b.element.range.lowerBound
                : a.offset < b.offset
        }.map { $0.element }
    }

    /// 2つのパスが同じか（UTF-16 の並びで比べる）
    public static func samePath(_ a: String, _ b: String) -> Bool {
        a.utf16.elementsEqual(b.utf16)
    }

    /// 押した所にあるパス。同じパスが何度も出ている時は、2つ目以降の所を押しても見つかる
    /// （Android は、同じパスを1つに絞った一覧から探すので、最初の所でしか見つからない）
    public static func findAt(_ text: String, startOffset: Int, endOffset: Int) -> DetectedMediaLink? {
        if startOffset < 0 || endOffset <= startOffset { return nil }
        return occurrences(text).first { startOffset < $0.range.upperBound && endOffset > $0.range.lowerBound }
    }

    // MARK: - 内部

    private static func makeLink(range: Range<Int>, raw: String, normalized: String) -> DetectedMediaLink {
        let scalars = Array(normalized.unicodeScalars)
        let name: String
        if let slash = scalars.lastIndex(of: "/") {
            name = KotlinText.string(scalars[(slash + 1)...])
        } else {
            name = normalized
        }
        return DetectedMediaLink(range: range, raw: raw, normalizedPath: normalized,
                                 displayName: name.isEmpty ? normalized : name, kind: kindOf(normalized))
    }

    /// 覆われた範囲（昇順で重ならない）と、range が重なるか。二分探索。
    private static func overlapsCovered(_ range: Range<Int>, _ covered: [Range<Int>]) -> Bool {
        var lo = 0
        var hi = covered.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if covered[mid].upperBound > range.lowerBound { hi = mid } else { lo = mid + 1 }
        }
        return lo < covered.count && covered[lo].lowerBound < range.upperBound
    }

    /// %XX を復号する。Android（Java の URLDecoder）は + を空白に変えるが、ファイルのパスの + は + なので残す（C9）。%の後ろに16進2字が無ければ nil。
    private static func percentDecode(_ s: String) -> String? {
        let bytes = Array(s.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x25 {
                guard i + 2 < bytes.count, let hi = hexValue(bytes[i + 1]), let lo = hexValue(bytes[i + 2]) else { return nil }
                out.append(hi * 16 + lo)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func hexValue(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x30...0x39: return b - 0x30
        case 0x41...0x46: return b - 0x41 + 10
        case 0x61...0x66: return b - 0x61 + 10
        default: return nil
        }
    }
}

/// 1回の検索に要る位置の表（UTF-16 の単位）。使う所で初めて作る（候補が無い入力では作らない）。作るのは文字数に比例する。
private struct Scan {
    /// 拡張子（Kotlin の正規表現の選び方の順。`jpe?g` は jpeg の後に jpg、`html?` は html の後に htm）
    static let exts: [[UInt16]] = ["png", "jpeg", "jpg", "gif", "webp", "mp4", "mov", "m4v", "webm", "ogv", "ogg", "html", "htm"]
        .map { Array($0.utf16) }
    static let fileScheme: [UInt16] = Array("file://".utf16)
    static let localhostSlash: [UInt16] = Array("localhost/".utf16)

    let u: [UInt16]
    let n: Int
    /// 「.」が無ければ、直接書いたパスは一致しない
    let hasDot: Bool
    /// 「](」が無ければ、Markdown のリンクは一致しない
    let hasMarkdownClose: Bool

    init(_ units: [UInt16]) {
        u = units
        n = units.count
        hasDot = units.contains(0x2E)
        var close = false
        for i in 0..<max(0, units.count - 1) where units[i] == 0x5D && units[i + 1] == 0x28 {
            close = true
            break
        }
        hasMarkdownClose = close
    }

    /// 「.」の位置から、拡張子が続き、その後ろが区切り（または終わり）なら、その後ろの位置。ほかは -1。
    private lazy var validDotEnd: [Int] = {
        var table = [Int](repeating: -1, count: n)
        for p in 0..<n where u[p] == 0x2E {
            table[p] = Scan.dotEnd(u, p)
        }
        return table
    }()
    /// 添字以上で最初の「有効な .EXT の .」の位置（無ければ n）。長さは n+2。
    private lazy var nextValidDot: [Int] = {
        let dots = validDotEnd
        return Scan.nextIndex(n) { dots[$0] >= 0 }
    }()
    /// 添字以上で最初の区切り文字（パスの中で止まる）。長さは n+2。
    private lazy var nextBigStop: [Int] = Scan.nextIndex(n) { Scan.isBigStop(u[$0]) }
    /// 添字以上で最初の `<>"'`` と空白（file:// のパスの中で止まる）。長さは n+2。
    private lazy var nextFileStop: [Int] = Scan.nextIndex(n) { Scan.isFileStop(u[$0]) }
    /// 添字以上で最初の `]` か改行。長さは n+2。
    private lazy var nextCloseOrNL: [Int] = Scan.nextIndex(n) { u[$0] == 0x5D || u[$0] == 0x0A }
    /// 添字以上で最初の `>` か改行。長さは n+2。
    private lazy var nextGtOrNL: [Int] = Scan.nextIndex(n) { u[$0] == 0x3E || u[$0] == 0x0A }
    /// 添字以上で最初の空白か `)`。長さは n+2。
    private lazy var nextWsOrParen: [Int] = Scan.nextIndex(n) { Scan.isRegexSpace(u[$0]) || u[$0] == 0x29 }
    /// 添字以上で最初の `"`・`'`・改行。長さは n+2。
    private lazy var nextQuoteOrNL: [Int] = Scan.nextIndex(n) { u[$0] == 0x22 || u[$0] == 0x27 || u[$0] == 0x0A }

    /// 添字 i 以上で最初に pred が真になる位置。無ければ n。長さは n+2（n と n+1 も引けるように）。
    private static func nextIndex(_ n: Int, _ pred: (Int) -> Bool) -> [Int] {
        var table = [Int](repeating: n, count: n + 2)
        var i = n - 1
        while i >= 0 {
            table[i] = pred(i) ? i : table[i + 1]
            i -= 1
        }
        return table
    }

    /// 「.」の位置 p から、拡張子が続き、その後ろが区切り（または終わり）なら、その後ろの位置。無ければ -1。
    static func dotEnd(_ units: [UInt16], _ p: Int) -> Int {
        // 拡張子の最初の字（p・j・g・w・m・o・h）で、まず落とす（比べる回数を減らす。結果は変わらない）
        guard p + 1 < units.count else { return -1 }
        switch lowerASCII(units[p + 1]) {
        case 0x70, 0x6A, 0x67, 0x77, 0x6D, 0x6F, 0x68: break      // p j g w m o h
        default: return -1
        }
        for ext in exts {
            let end = p + 1 + ext.count
            guard end <= units.count, equalsIgnoringASCIICase(units, p + 1, ext) else { continue }
            if isLookahead(units, end) { return end }
        }
        return -1
    }

    /// 拡張子の後ろの先読み `(?=$|[区切り])`: 終わりか、区切りの字（`$` が見る終わりの直前の改行も、区切りの字に入っている）
    static func isLookahead(_ units: [UInt16], _ end: Int) -> Bool {
        end >= units.count || isBigStop(units[end])
    }

    /// パスの中で止まる文字（\s と、<>"'`()[]{}「」『』【】、。，,;!? ）
    static func isBigStop(_ c: UInt16) -> Bool {
        if isRegexSpace(c) { return true }
        switch c {
        case 0x3C, 0x3E, 0x22, 0x27, 0x60, 0x28, 0x29, 0x5B, 0x5D, 0x7B, 0x7D,
             0x300C, 0x300D, 0x300E, 0x300F, 0x3010, 0x3011, 0x3001, 0x3002, 0xFF0C, 0x2C, 0x3B, 0x21, 0x3F:
            return true
        default:
            return false
        }
    }

    /// file:// のパスの中で止まる文字（空白と <>"'`）
    static func isFileStop(_ c: UInt16) -> Bool {
        if isRegexSpace(c) { return true }
        switch c {
        case 0x3C, 0x3E, 0x22, 0x27, 0x60: return true
        default: return false
        }
    }

    /// Android の正規表現の \s（White_Space。全角の空白を含む。全部 BMP の中）
    static func isRegexSpace(_ c: UInt16) -> Bool {
        switch c {
        case 0x20, 0x09...0x0D, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000: return true
        default: return false
        }
    }

    static func isQuote(_ c: UInt16) -> Bool { c == 0x22 || c == 0x27 }

    /// units の at から、word と ASCII の大文字小文字だけを同じに見て比べる（Java の IGNORE_CASE の既定）
    static func equalsIgnoringASCIICase(_ units: [UInt16], _ at: Int, _ word: [UInt16]) -> Bool {
        guard at >= 0, at + word.count <= units.count else { return false }
        for i in 0..<word.count where lowerASCII(units[at + i]) != lowerASCII(word[i]) {
            return false
        }
        return true
    }

    static func lowerASCII(_ c: UInt16) -> UInt16 {
        (c >= 0x41 && c <= 0x5A) ? c + 0x20 : c
    }

    /// 位置 s から始まる、直接書いたパスの候補。範囲の終わり（UTF-16）を返す。
    mutating func plainEnd(at s: Int) -> Int? {
        if Scan.equalsIgnoringASCIICase(u, s, Scan.fileScheme) {
            let body = s + Scan.fileScheme.count
            let p = nextValidDot[body + 1]
            if p < n, p < nextFileStop[body] { return validDotEnd[p] }
            return nil
        }
        let body: Int
        if u[s] == 0x7E {                                    // "~/"
            guard s + 1 < n, u[s + 1] == 0x2F else { return nil }
            body = s + 2
        } else if u[s] == 0x2F {                             // "/"
            body = s + 1
        } else {
            return nil
        }
        let p = nextValidDot[body + 1]
        if p < n, p < nextBigStop[body] { return validDotEnd[p] }
        return nil
    }

    /// 「[」の位置 bracket から Markdown のリンクの形を見る。範囲の終わりと、リンクの中身（raw）。
    mutating func markdownAt(bracket: Int) -> (end: Int, raw: String)? {
        let q = nextCloseOrNL[bracket + 1]
        guard q < n, u[q] == 0x5D, q + 1 < n, u[q + 1] == 0x28 else { return nil }   // "](" の形
        var g = q + 2
        while g < n, Scan.isRegexSpace(u[g]) { g += 1 }
        // 1つ目の形: <…拡張子>。中身は最初の「>」まで（改行を含まない）。拡張子は「>」の直前で終わる。
        // 空白の入ったパスを書ける、ただ1つの形。
        if g < n, u[g] == 0x3C {
            let c = nextGtOrNL[g + 1]
            if c < n, u[c] == 0x3E, extensionEnds(at: c, minDot: g + 2), let end = tail(after: c + 1) {
                return (end, String(decoding: u[(g + 1)..<c], as: UTF16.self))
            }
        }
        // 2つ目の形: 空白と ) の前までの続き。拡張子は続きの最後で終わる。
        let r = nextWsOrParen[g]
        if r > g, extensionEnds(at: r, minDot: g + 1), let end = tail(after: r) {
            return (end, String(decoding: u[g..<r], as: UTF16.self))
        }
        return nil
    }

    /// 拡張子（大文字小文字を同じに）が位置 end で終わり、その前が「.」で、「.」は minDot 以上。
    private func extensionEnds(at end: Int, minDot: Int) -> Bool {
        for ext in Scan.exts {
            let dot = end - ext.count - 1
            guard dot >= minDot, u[dot] == 0x2E, Scan.equalsIgnoringASCIICase(u, dot + 1, ext) else { continue }
            return true
        }
        return false
    }

    /// (?:\s+["'][^"'\n]*["'])?\s*\) の続き。")" の後ろの位置を返す。
    private mutating func tail(after p: Int) -> Int? {
        var q = p
        while q < n, Scan.isRegexSpace(u[q]) { q += 1 }
        if q > p, q < n, Scan.isQuote(u[q]) {
            let c = nextQuoteOrNL[q + 1]
            if c < n, Scan.isQuote(u[c]) {
                var w = c + 1
                while w < n, Scan.isRegexSpace(u[w]) { w += 1 }
                if w < n, u[w] == 0x29 { return w + 1 }
            }
        }
        var w = p
        while w < n, Scan.isRegexSpace(u[w]) { w += 1 }
        if w < n, u[w] == 0x29 { return w + 1 }
        return nil
    }
}
