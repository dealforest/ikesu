/// 端末のマスの写し（K/TerminalPress.kt:4-66）
public struct TerminalScreenData: Equatable, Sendable {
    /// マスの中身（幅2の字の右は ""）。行は rows 個、各行は cols 個
    let lines: [[String]]
    /// 行が前の行から物理的に折り返されたか（画面の端の折り返し）
    let lineWraps: [Bool]
    let cols: Int
    let rows: Int

    public init(lines: [[String]], lineWraps: [Bool], cols: Int, rows: Int) {
        self.lines = lines
        self.lineWraps = lineWraps
        self.cols = cols
        self.rows = rows
    }

    /// 画面の文字（ビューポートの平文）から、cols × rows のマスを作る。Kotlin の fromText と同じ。
    public static func fromText(_ text: String, cols: Int, rows: Int, preserveRowIndex: Bool = false) -> TerminalScreenData {
        if cols <= 0 || rows <= 0 {
            return TerminalScreenData(lines: [], lineWraps: [], cols: cols, rows: rows)
        }
        // 改行は1文字（\r\n の \r は普通の字として扱う。Kotlin の split('\n') と同じ）
        var scalars = Array(text.unicodeScalars)
        if scalars.last == "\n" { scalars.removeLast() }
        var rawLines: [[Unicode.Scalar]] = []
        var current: [Unicode.Scalar] = []
        for s in scalars {
            if s == "\n" {
                rawLines.append(current)
                current = []
            } else {
                current.append(s)
            }
        }
        rawLines.append(current)
        let logicalLines = rawLines.count > rows ? Array(rawLines.suffix(rows)) : rawLines
        // 全画面の TUI の写しは、1行が1つの物理行。幅の見積もりが少しずれても余分な折り返し行を作らない
        // （作ると、以降の行の y 座標がずれて長押しの位置が合わなくなる）。
        let fixedRows = preserveRowIndex || logicalLines.count >= rows

        var outLines: [[String]] = []
        var wraps: [Bool] = []
        for logical in logicalLines {
            if outLines.count >= rows { break }
            var currentCells = [String](repeating: "", count: cols)
            var x = 0
            var last = -1
            for scalar in logical {
                let w = UnicodeWidth.width(scalar.value)
                let glyph = String(scalar)
                if w <= 0 {
                    if last >= 0 { currentCells[last] += glyph }
                } else {
                    if x + w > cols {
                        if fixedRows { break }
                        outLines.append(currentCells)
                        wraps.append(true)
                        if outLines.count >= rows { break }
                        currentCells = [String](repeating: "", count: cols)
                        x = 0
                        last = -1
                    }
                    if x < cols {
                        currentCells[x] = glyph
                        last = x
                        x += w
                    }
                }
            }
            if outLines.count < rows {
                outLines.append(currentCells)
                wraps.append(false)
            }
        }
        while outLines.count < rows {
            outLines.append([String](repeating: "", count: cols))
            wraps.append(false)
        }
        return TerminalScreenData(lines: outLines, lineWraps: wraps, cols: cols, rows: rows)
    }
}

/// text: the pane's rows as drawn. copyText: the same rows with the program's wraps and shared indent undone, for copying.
/// rawText: the rows as drawn, joined with line breaks (the "元のままコピー" text; trailing spaces removed).
public struct PressedTerminalContent: Equatable, Sendable {
    public let text: String
    public let url: String?
    public let copyText: String
    public let rawText: String            // ペインの元の行を、折り返しを戻さずに改行でつないだもの（「元のままコピー」。K/TerminalLongPressMenu.kt:58-75）
    public let mediaLink: DetectedMediaLink?
    public let paneMediaLinks: [DetectedMediaLink]
    public init(text: String, url: String?, copyText: String? = nil, rawText: String? = nil, mediaLink: DetectedMediaLink? = nil, paneMediaLinks: [DetectedMediaLink] = []) {   // copyText が nil なら text と同じ。rawText が nil なら copyText と同じ
        self.text = text
        self.url = url
        self.copyText = copyText ?? text
        self.rawText = rawText ?? (copyText ?? text)
        self.mediaLink = mediaLink
        self.paneMediaLinks = paneMediaLinks
    }
}

public enum TerminalPress {
    /// col・row は 1 から。layout があれば、押したペインの中だけを読む（K/TerminalPress.kt:78-253 の移し替え）
    public static func read(_ screen: TerminalScreenData, col: Int, row: Int, layout: TerminalPaneLayout? = nil) -> PressedTerminalContent {
        let cols = screen.cols
        let rows = screen.rows
        if cols <= 0 || rows <= 0 || col < 1 || col > cols || row < 1 || row > rows {
            return PressedTerminalContent(text: "", url: nil)
        }
        let x = col - 1
        let y = row - 1
        let pane = layout?.paneAt(cols: cols, rows: rows, x: x, y: y)
        if layout != nil && pane == nil { return PressedTerminalContent(text: "", url: nil) }
        let lines = screen.lines

        func isWrapped(_ rowIndex: Int) -> Bool {
            rowIndex >= 0 && rowIndex < screen.lineWraps.count && screen.lineWraps[rowIndex]
        }
        func at(_ cx: Int, _ cy: Int) -> String {
            guard cy >= 0, cy < lines.count, cx >= 0, cx < lines[cy].count else { return "" }
            return lines[cy][cx]
        }
        func wall(_ cell: String) -> Bool { cell == "│" || cell == "├" || cell == "┤" || cell == "┼" }
        func rowText(_ cy: Int, _ left: Int, _ right: Int) -> String {
            var out = ""
            if left < right {
                for cx in left..<right { out += at(cx, cy) }
            }
            return out
        }

        var frame = pane
        if frame == nil {
            frame = searchFrame(screen, x: x, y: y)
        }

        var outerSoftWrap = false
        let bounds: TerminalPaneRect
        if let f = frame {
            bounds = f
        } else if let wallLeft = stride(from: x - 1, through: 0, by: -1).first(where: { wall(at($0, y)) }),
                  let wallRight = stride(from: x + 1, to: cols, by: 1).first(where: { wall(at($0, y)) }) {
            // 同じ2本の壁に挟まれた行を、上と下へたどる（交差点・横の仕切りで止まる）
            func enclosed(_ cy: Int) -> Bool { at(wallLeft, cy) == "│" && at(wallRight, cy) == "│" }
            var top = y
            var bottom = y + 1
            while top > 0 && enclosed(top - 1) { top -= 1 }
            while bottom < rows && enclosed(bottom) { bottom += 1 }
            bounds = TerminalPaneRect(left: wallLeft + 1, top: top, right: wallRight, bottom: bottom)
        } else if isWrapped(y) || (y > 0 && isWrapped(y - 1)) {
            // 画面の端の物理的な折り返しは続きを表す（ペインの中の折り返しとは違う）
            var top = y
            var bottom = y + 1
            while top > 0 && isWrapped(top - 1) { top -= 1 }
            while bottom < rows && isWrapped(bottom - 1) { bottom += 1 }
            outerSoftWrap = true
            bounds = TerminalPaneRect(left: 0, top: top, right: cols, bottom: bottom)
        } else {
            let left = (stride(from: x - 1, through: 0, by: -1).first { isBlankCell(at($0, y)) || wall(at($0, y)) }).map { $0 + 1 } ?? 0
            let right = stride(from: x + 1, to: cols, by: 1).first { isBlankCell(at($0, y)) || wall(at($0, y)) } ?? cols
            bounds = TerminalPaneRect(left: left, top: y, right: right, bottom: y + 1)
        }
        let boundedPane = frame != nil || (bounds.left > 0 && bounds.right < cols && wall(at(bounds.left - 1, y)) && wall(at(bounds.right, y)))

        let text = KotlinStrings.trimEndNewlines(
            (bounds.top..<bounds.bottom).map { KotlinText.trimEnd(rowText($0, bounds.left, bounds.right)) }.joined(separator: "\n"))

        // 押した所を含むように、画面の行をつなぐ（改行は、行末が空白・次の行が空白・URL の始まりのとき）
        var joined = ""
        var joinedCount = 0          // UTF-16 の長さ（Kotlin の joined.length）
        func append(_ piece: String) {
            joined += piece
            joinedCount += piece.utf16.count
        }
        var pressedStart = -1
        var pressedEnd = -1
        var nearStart = Int.max
        var nearEnd = -1
        for cy in bounds.top..<bounds.bottom {
            if cy > bounds.top {
                let segment = rowText(cy, bounds.left, bounds.right)
                let startsUrl = KotlinText.startsWith(segment, "https://") || KotlinText.startsWith(segment, "http://")
                if (outerSoftWrap && !isWrapped(cy - 1)) || KotlinText.isBlank(at(bounds.right - 1, cy - 1))
                    || KotlinText.isBlank(at(bounds.left, cy)) || startsUrl {
                    append("\n")
                }
            }
            for cx in bounds.left..<bounds.right {
                let start = joinedCount
                append(at(cx, cy))
                if cx == x && cy == y {
                    pressedStart = start
                    pressedEnd = joinedCount
                }
                if cy == y && abs(cx - x) <= 2 && joinedCount > start {
                    nearStart = min(nearStart, start)
                    nearEnd = max(nearEnd, joinedCount)
                }
            }
        }

        // 一定の幅で改行された、同じ幅の URL の行（ハードに折り返された URL）を、押した所から組み直す
        var hardWrappedUrl: String? = nil
        if boundedPane {
            for startRow in bounds.top..<bounds.bottom {
                let raw = KotlinText.trimEnd(rowText(startRow, bounds.left, bounds.right))
                let rawScalars = KotlinText.scalars(raw)
                guard let indent = rawScalars.firstIndex(where: { !KotlinText.isWhitespace($0) }) else { continue }
                let first = KotlinText.string(rawScalars[indent...])
                if !(KotlinText.startsWith(first, "https://") || KotlinText.startsWith(first, "http://")) || !URLChars.allows(first) {
                    continue
                }

                // 画面の端の物理的な折り返しを組み直してから、硬い改行の幅を測る
                var logical: [String] = []
                var spans: [(row: Int, length: Int)] = []
                var cy = startRow
                while cy < bounds.bottom {
                    var part = ""
                    while cy < bounds.bottom {
                        let rowTrimmed = KotlinText.trimEnd(rowText(cy, bounds.left, bounds.right))
                        let rowScalars = KotlinText.scalars(rowTrimmed)
                        let rowLength = rowTrimmed.utf16.count
                        if rowLength <= indent || rowScalars.prefix(indent).contains(where: { !KotlinText.isWhitespace($0) }) { break }
                        let fragment = KotlinText.string(rowScalars[indent...])
                        if !URLChars.allows(fragment)
                            || (cy != startRow && (KotlinText.startsWith(fragment, "https://") || KotlinText.startsWith(fragment, "http://"))) {
                            break
                        }
                        part += fragment
                        spans.append((cy, rowLength))
                        cy += 1
                        if rowLength < bounds.right - bounds.left { break }
                    }
                    if part.isEmpty { break }
                    logical.append(part)
                }
                if logical.count < 3 { continue }
                let width = logical[0].utf16.count
                var fullRows = 1
                while fullRows < logical.count && logical[fullRows].utf16.count == width { fullRows += 1 }
                if fullRows < 2 || fullRows >= logical.count || logical[fullRows].utf16.count >= width { continue }
                let value = logical.prefix(fullRows + 1).joined()
                let includedRows = logical.prefix(fullRows + 1).reduce(0) { $0 + $1.utf16.count }
                var consumed = 0
                var pressedInUrl = false
                for span in spans {
                    let length = span.length - indent
                    let inside = consumed < includedRows && span.row == y
                        && x - bounds.left >= indent && x - bounds.left < span.length
                    consumed += length
                    if inside {
                        pressedInUrl = true
                        break
                    }
                }
                if pressedInUrl {
                    let whole = KotlinStrings.urlRanges(value)
                    if whole.count == 1, whole[0].lower == 0, whole[0].upper == value.utf16.count {
                        hardWrappedUrl = value
                    }
                }
            }
        }

        let joinedText = joined
        let foundUrls = KotlinStrings.urlRanges(joinedText)
        let exactMatch: KotlinStrings.UrlSpan?
        if pressedStart < 0 || pressedEnd <= pressedStart {
            exactMatch = nil
        } else {
            exactMatch = foundUrls.first { pressedStart < $0.upper && pressedEnd > $0.lower }
        }
        // 押した所の左にある全角の字（サイドバーの絵文字など）が、libghostty と1〜2マスずれることがある。同じ行の±2マス内の URL に当てる。
        func hasWideBefore() -> Bool {
            (0..<max(0, x)).contains { cx in
                let cell = at(cx, y)
                guard let first = cell.unicodeScalars.first else { return false }
                return UnicodeWidth.width(first.value) >= 2
            }
        }
        let match: KotlinStrings.UrlSpan?
        if let exact = exactMatch {
            match = exact
        } else if nearStart < nearEnd, hasWideBefore() {
            match = foundUrls.first { nearStart < $0.upper && nearEnd > $0.lower }
        } else {
            match = nil
        }
        // 最後の画面の行が折り返しのまま。内容は画面の外へ続く
        let truncated = outerSoftWrap && bounds.bottom == rows && isWrapped(rows - 1) && match?.upper == joinedText.utf16.count
        let ordinaryUrl = match?.text
        // この1つの流れ（認証の URL）だけ、見えている全部の引数がそろっていることを確かめる
        let authCandidate = hardWrappedUrl ?? ordinaryUrl
        let incompleteAuth = authCandidate.map(AuthFlow.isIncomplete) ?? false
        let url = (truncated || incompleteAuth) ? nil : (hardWrappedUrl ?? ordinaryUrl)

        let copyText = CopyText.unwrap(
            rows: (bounds.top..<bounds.bottom).map { rowText($0, bounds.left, bounds.right) },
            width: bounds.right - bounds.left)
        let mediaLink: DetectedMediaLink?
        if pressedStart >= 0 && pressedEnd > pressedStart {
            mediaLink = MediaLinkFinder.findAt(joinedText, startOffset: pressedStart, endOffset: pressedEnd)
        } else {
            mediaLink = nil
        }
        var paneMediaLinks: [DetectedMediaLink] = []
        if let link = mediaLink { paneMediaLinks.append(link) }
        for candidate in MediaLinkFinder.findAll(copyText) {
            if !paneMediaLinks.contains(where: { MediaLinkFinder.samePath($0.normalizedPath, candidate.normalizedPath) }) {
                paneMediaLinks.append(candidate)
            }
            if paneMediaLinks.count >= 3 { break }
        }
        return PressedTerminalContent(text: text, url: url, copyText: copyText, rawText: text,
                                      mediaLink: mediaLink, paneMediaLinks: paneMediaLinks)
    }

    /// 押した所 (x, y) を囲む枠を探す（0 から）。見つかる枠は、上は近い行から、左は近い列から、右は近い列から、下は近い行から、で最初に合う組。
    /// 記号で埋まった画面でも重くならないように、
    /// マスの記号の役目は1回だけ見分ける。押した行から上へ・下へ壁が続く範囲を列ごとに先に求めて、左・右の候補を絞る。
    /// 題は (上, 左) ごとに1回だけ読む。下の辺は (左, 右) だけで決まるので、組ごとに1回だけ求めて覚える。
    static func searchFrame(_ screen: TerminalScreenData, x: Int, y: Int) -> TerminalPaneRect? {
        let cols = screen.cols
        let rows = screen.rows
        guard x >= 0, x < cols, y >= 0, y < rows else { return nil }
        let marks: [[FrameMark]] = (0..<rows).map { cy in
            var row = cy < screen.lines.count ? screen.lines[cy].prefix(cols).map(FrameMark.init(cell:)) : []
            row += [FrameMark](repeating: [], count: cols - row.count)
            return row
        }

        // 列 c は、行 upWall[c]…y が全部壁（押した行が壁でなければ y+1 = 空の範囲）
        var upWall = [Int](repeating: y + 1, count: cols)
        // 列 c は、行 y+1…dnWall[c]-1 が全部壁（dnWall[c] = 最初の、壁でない行。無ければ rows）
        var dnWall = [Int](repeating: rows, count: cols)
        for c in 0..<cols {
            var r = y
            while r >= 0 && marks[r][c].contains(.wall) { r -= 1 }
            upWall[c] = r + 1
            r = y + 1
            while r < rows && marks[r][c].contains(.wall) { r += 1 }
            dnWall[c] = r
        }
        // 押した行より下の行 b で、列 c+1…hEnd[b][c] が全部横線（無ければ c）
        var hEnd = [[Int]](repeating: [], count: rows)
        for b in (y + 1)..<max(rows, y + 1) {
            var run = Array(0..<cols)
            for c in stride(from: cols - 2, through: 0, by: -1) where marks[b][c + 1].contains(.horizontal) { run[c] = run[c + 1] }
            hEnd[b] = run
        }
        // 組の表を cols×cols で作ると、列の多い画面で大きくなりすぎるので、調べた組だけを覚える
        var bottomMemo: [Int: Int?] = [:]
        func bottomFor(_ left: Int, _ right: Int) -> Int? {
            let key = left * cols + right
            if let known = bottomMemo[key] { return known }
            let last = min(dnWall[left], dnWall[right], rows - 1)
            let found = (y + 1..<max(last, y) + 1).first { b in
                marks[b][left].contains(.bottomLeft) && marks[b][right].contains(.bottomRight) && hEnd[b][left] >= right - 1
            }
            bottomMemo[key] = .some(found)
            return found
        }

        for top in stride(from: y - 1, through: 0, by: -1) {
            // 上の角のすぐ下から押した行まで壁が続く列だけが、左・右の候補になる
            let lefts = stride(from: x - 1, through: 0, by: -1).filter { top + 1 >= upWall[$0] && marks[top][$0].contains(.topLeft) }
            if lefts.isEmpty { continue }
            let rights = (x + 1..<max(cols, x + 1)).filter { top + 1 >= upWall[$0] && marks[top][$0].contains(.topRight) }
            if rights.isEmpty { continue }
            // 上の辺の行を、字（スカラー）の並びにする。列 c のマスの字は、start[c] から
            var text: [Unicode.Scalar] = []
            var start: [Int] = []
            for c in 0..<cols {
                start.append(text.count)
                if top < screen.lines.count, c < screen.lines[top].count { text += screen.lines[top][c].unicodeScalars }
            }
            for left in lefts {
                guard let title = PaneTitle(text, from: start[left + 1]) else { continue }
                for right in rights where title.fits(upTo: start[right]) {
                    if let bottom = bottomFor(left, right) {
                        return TerminalPaneRect(left: left + 1, top: top + 1, right: right, bottom: bottom)
                    }
                }
            }
        }
        return nil
    }

    private static func isBlankCell(_ cell: String) -> Bool {
        !cell.isEmpty && KotlinText.isBlank(cell)
    }
}

// MARK: - 内部（Kotlin の正規表現の代わり。すべて一度の走査で済む）

/// K/TerminalPress.kt:79 の `^ +(?:ZOOM )?(?:🔔 )?%[0-9]+(?: |$)`
/// マスの記号が、枠のどの役目になれるか
private struct FrameMark: OptionSet {
    let rawValue: UInt8
    static let topLeft = FrameMark(rawValue: 1), topRight = FrameMark(rawValue: 2)
    static let bottomLeft = FrameMark(rawValue: 4), bottomRight = FrameMark(rawValue: 8)
    static let wall = FrameMark(rawValue: 16), horizontal = FrameMark(rawValue: 32)

    init(rawValue: UInt8) { self.rawValue = rawValue }
    init(cell: String) {
        guard cell.utf8.count == 3 else { self = []; return }   // 枠の記号は、どれも3バイト
        switch cell {
        case "│": self = .wall
        case "─": self = .horizontal
        case "┌": self = .topLeft
        case "┐": self = .topRight
        case "└": self = .bottomLeft
        case "┘": self = .bottomRight
        case "┬": self = [.topLeft, .topRight, .horizontal]
        case "┴": self = [.bottomLeft, .bottomRight, .horizontal]
        case "├": self = [.topLeft, .bottomLeft, .wall]
        case "┤": self = [.topRight, .bottomRight, .wall]
        case "┼": self = [.topLeft, .topRight, .bottomLeft, .bottomRight, .wall, .horizontal]
        default: self = []
        }
    }
}

/// 枠の上の辺の題（`^ +(?:ZOOM )?(?:🔔 )?%[0-9]+(?: |$)`）
private struct PaneTitle {
    private let end: Int            // 番号の終わりの次の位置
    private let nextIsSpace: Bool   // 番号の次が空白

    /// text の from から、番号までの形で始まるか。始まらなければ nil
    init?(_ text: [Unicode.Scalar], from: Int) {
        var i = from
        func skip(_ word: String) { if text[i...].starts(with: word.unicodeScalars) { i += word.unicodeScalars.count } }
        while i < text.count, text[i] == " " { i += 1 }
        guard i > from else { return nil }
        skip("ZOOM ")
        skip("🔔 ")
        guard i < text.count, text[i] == "%" else { return nil }
        i += 1
        let digits = i
        while i < text.count, ("0"..."9").contains(text[i]) { i += 1 }
        guard i > digits else { return nil }
        end = i
        nextIsSpace = i < text.count && text[i] == " "
    }

    /// 位置 limit の手前（いつも右の角の記号の手前）で切った時、題の形に合うか
    func fits(upTo limit: Int) -> Bool { limit <= end || nextIsSpace }
}

/// K/TerminalPress.kt:165 の `^[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]+$`（ハードに折り返した URL の字）
private enum URLChars {
    static func allows(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.unicodeScalars.allSatisfy { s in
            let v = s.value
            if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) || (0x30...0x39).contains(v) { return true }
            return "-._~:/?#[]@!$&'()*+,;=%".unicodeScalars.contains(s)
        }
    }
}

/// 認証の URL の確かめ（K/TerminalPress.kt:229-240）。Kotlin の正規表現と同じ意味を、1回の走査で行う。
private enum AuthFlow {
    /// 認証（/authorize・code=true・client_id=）で、必要な引数が全部そろっていないか
    static func isIncomplete(_ candidate: String) -> Bool {
        let b = Array(candidate.utf8)
        guard authPathEndsWithAuthorize(b), containsParam(b, "code=true", endsOK: true), containsKey(b, "client_id=") else {
            return false
        }
        let required = ["redirect_uri", "scope", "code_challenge", "code_challenge_method", "state"]
        if required.contains(where: { !hasValuedParam(b, $0) }) { return true }
        return hasBadPercent(b)
    }

    /// `^https?://[^/?#]+(/[^?#]*)?\?` の、パス（グループ1。無ければ空）が /authorize で終わるか
    private static func authPathEndsWithAuthorize(_ b: [UInt8]) -> Bool {
        let prefixes: [[UInt8]] = [Array("https://".utf8), Array("http://".utf8)]
        guard let p = prefixes.first(where: { b.starts(with: $0) }) else { return false }
        var j = p.count
        while j < b.count, !isHostEnd(b[j]) { j += 1 }
        guard j > p.count, j < b.count else { return false }
        // パスの無い「?」は、グループ1が空（Kotlin の groupValues は空文字）なので /authorize では終わらない
        guard b[j] == 0x2F else { return false }         // "/" で始まるパス
        var k = j
        while k < b.count, b[k] != 0x3F, b[k] != 0x23 { k += 1 }
        guard k < b.count, b[k] == 0x3F else { return false }
        return endsWith(b[j..<k], Array("/authorize".utf8))
    }

    private static func isHostEnd(_ c: UInt8) -> Bool { c == 0x2F || c == 0x3F || c == 0x23 }

    private static func endsWith(_ slice: ArraySlice<UInt8>, _ suffix: [UInt8]) -> Bool {
        slice.count >= suffix.count && Array(slice.suffix(suffix.count)) == suffix
    }

    /// `(?:[?&])key` があるか。endsOK のときは `(?:&|$)` を後ろに付ける
    private static func containsParam(_ b: [UInt8], _ key: String, endsOK: Bool) -> Bool {
        let k = Array(key.utf8)
        for i in 0..<b.count where (b[i] == 0x3F || b[i] == 0x26) && i + 1 + k.count <= b.count {
            guard Array(b[(i + 1)..<(i + 1 + k.count)]) == k else { continue }
            let after = i + 1 + k.count
            if !endsOK || after == b.count || b[after] == 0x26 { return true }
        }
        return false
    }

    private static func containsKey(_ b: [UInt8], _ key: String) -> Bool {
        containsParam(b, key, endsOK: false)
    }

    /// `(?:[?&])name=[^&#]+`
    private static func hasValuedParam(_ b: [UInt8], _ name: String) -> Bool {
        let k = Array((name + "=").utf8)
        for i in 0..<b.count where (b[i] == 0x3F || b[i] == 0x26) && i + 1 + k.count < b.count {
            guard Array(b[(i + 1)..<(i + 1 + k.count)]) == k else { continue }
            let v = b[i + 1 + k.count]
            if v != 0x26 && v != 0x23 { return true }
        }
        return false
    }

    /// `%(?![0-9A-Fa-f]{2})`: 2 桁の16進が続かない %
    private static func hasBadPercent(_ b: [UInt8]) -> Bool {
        for i in 0..<b.count where b[i] == 0x25 {
            let ok = i + 2 < b.count && isHex(b[i + 1]) && isHex(b[i + 2])
            if !ok { return true }
        }
        return false
    }

    private static func isHex(_ c: UInt8) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x46) || (c >= 0x61 && c <= 0x66)
    }
}

/// K/UrlFinder の結果を、UTF-16 の位置で扱う（Kotlin の IntRange と同じ位置）
private enum KotlinStrings {
    struct UrlSpan {
        let lower: Int
        let upper: Int
        let text: String
    }

    static func urlRanges(_ text: String) -> [UrlSpan] {
        UrlFinder.find(text).map { range in
            let lower = text.utf16.distance(from: text.startIndex, to: range.lowerBound)
            let upper = text.utf16.distance(from: text.startIndex, to: range.upperBound)
            return UrlSpan(lower: lower, upper: upper, text: String(text[range]))
        }
    }

    /// Kotlin の trimEnd('\n')
    static func trimEndNewlines(_ text: String) -> String {
        var sc = KotlinText.scalars(text)
        while sc.last == "\n" { sc.removeLast() }
        return KotlinText.string(sc)
    }
}
