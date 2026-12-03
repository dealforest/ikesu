package kazuph.ikesu.decisions

/** Terminal grid snapshot decoupled from any specific emulator library. */
internal data class TerminalScreenData(
    val cols: Int,
    val rows: Int,
    val lines: List<List<String>>,
    val lineWraps: BooleanArray = BooleanArray(rows),
) {
    companion object {
        /** Builds a col x row cell grid from viewport plain text (`GhosttyTerminalSession.screenText()`). */
        fun fromText(text: String, cols: Int, rows: Int, preserveRowIndex: Boolean = false): TerminalScreenData {
            if (cols <= 0 || rows <= 0) return TerminalScreenData(cols, rows, emptyList(), BooleanArray(0))
            val outLines = ArrayList<List<String>>(rows)
            val wraps = ArrayList<Boolean>(rows)

            val rawLines = text.removeSuffix("\n").split('\n')
            val logicalLines = if (rawLines.size > rows) rawLines.takeLast(rows) else rawLines
            // Full-screen TUI snapshots already provide one line per physical row; never insert
            // extra synthetic wrap rows on slight emoji/glyph width disagreements, which would
            // shift every subsequent row's y-coordinate and break long-press hit testing.
            val fixedRows = preserveRowIndex || logicalLines.size >= rows
            for (logical in logicalLines) {
                if (outLines.size >= rows) break
                val cells = MutableList(cols) { "" }
                var x = 0
                var last = -1
                var currentCells = cells
                var offset = 0
                while (offset < logical.length) {
                    val cp = logical.codePointAt(offset)
                    val count = Character.charCount(cp)
                    val glyph = logical.substring(offset, offset + count)
                    val w = UnicodeWidth.width(cp)
                    if (w <= 0) {
                        if (last >= 0) currentCells[last] += glyph
                    } else {
                        if (x + w > cols) {
                            if (fixedRows) break
                            outLines.add(currentCells)
                            wraps.add(true)
                            if (outLines.size >= rows) break
                            currentCells = MutableList(cols) { "" }
                            x = 0
                            last = -1
                        }
                        if (x < cols) {
                            currentCells[x] = glyph
                            last = x
                            x += w
                        }
                    }
                    offset += count
                }
                if (outLines.size < rows) {
                    outLines.add(currentCells)
                    wraps.add(false)
                }
            }
            while (outLines.size < rows) {
                outLines.add(MutableList(cols) { "" })
                wraps.add(false)
            }
            return TerminalScreenData(cols, rows, outLines, wraps.toBooleanArray())
        }
    }
}

/** text: the pane's rows as drawn. copyText: the same rows with the program's wraps and shared indent undone, for copying. */
internal data class PressedTerminalContent(
    val text: String,
    val url: String?,
    val copyText: String = text,
    val mediaLink: DetectedMediaLink? = null,
    val paneMediaLinks: List<DetectedMediaLink> = emptyList(),
)

internal object TerminalPress {
    private val paneTitle = Regex("^ +(?:ZOOM )?(?:🔔 )?%[0-9]+(?: |$)")

    fun read(
        screen: TerminalScreenData, col: Int, row: Int, layout: TerminalPaneLayout? = null,
    ): PressedTerminalContent {
        val cols = screen.cols
        val rows = screen.rows
        if (cols <= 0 || rows <= 0 || col !in 1..cols || row !in 1..rows) return PressedTerminalContent("", null)
        val x = col - 1
        val y = row - 1
        val pane = layout?.paneAt(cols, rows, x, y)
        if (layout != null && pane == null) return PressedTerminalContent("", null)
        val lines = screen.lines
        fun isWrapped(rowIndex: Int): Boolean = rowIndex in screen.lineWraps.indices && screen.lineWraps[rowIndex]
        fun at(cx: Int, cy: Int) = if (cy in lines.indices && cx in lines[cy].indices) lines[cy][cx] else ""
        fun wall(cell: String) = cell == "│" || cell == "├" || cell == "┤" || cell == "┼"
        var frame = pane
        if (frame == null) loop@ for (top in y - 1 downTo 0) for (left in x - 1 downTo 0) {
            if (at(left, top) !in listOf("┌", "┬", "├", "┼")) continue
            for (right in x + 1 until cols) {
                if (at(right, top) !in listOf("┐", "┬", "┤", "┼")) continue
                if (!paneTitle.containsMatchIn(lines[top].subList(left + 1, right).joinToString(""))) continue
                for (bottom in y + 1 until rows) {
                    if (at(left, bottom) !in listOf("└", "┴", "├", "┼")) continue
                    if (at(right, bottom) !in listOf("┘", "┴", "┤", "┼")) continue
                    if ((left + 1 until right).any { at(it, bottom) !in listOf("─", "┬", "┴", "┼") }) continue
                    if ((top + 1 until bottom).any { !wall(at(left, it)) || !wall(at(right, it)) }) continue
                    frame = TerminalPaneRect(left + 1, top + 1, right, bottom)
                    break@loop
                }
            }
        }
        var outerSoftWrap = false
        val bounds = frame ?: run {
            val wallLeft = (x - 1 downTo 0).firstOrNull { wall(at(it, y)) }
            val wallRight = (x + 1 until cols).firstOrNull { wall(at(it, y)) }
            if (wallLeft != null && wallRight != null) {
                // Follow the same two walls, but stop at a junction or horizontal divider.
                fun enclosed(cy: Int) = at(wallLeft, cy) == "│" && at(wallRight, cy) == "│"
                var top = y
                var bottom = y + 1
                while (top > 0 && enclosed(top - 1)) top--
                while (bottom < rows && enclosed(bottom)) bottom++
                TerminalPaneRect(wallLeft + 1, top, wallRight, bottom)
            } else if (isWrapped(y) || (y > 0 && isWrapped(y - 1))) {
                // Physical screen-edge wraps mark continuations, unlike pane-local wraps.
                var top = y
                var bottom = y + 1
                while (top > 0 && isWrapped(top - 1)) top--
                while (bottom < rows && isWrapped(bottom - 1)) bottom++
                outerSoftWrap = true
                TerminalPaneRect(0, top, cols, bottom)
            } else {
                val left = (x - 1 downTo 0).firstOrNull { (at(it, y).isNotEmpty() && at(it, y).isBlank()) || wall(at(it, y)) }?.plus(1) ?: 0
                val right = (x + 1 until cols).firstOrNull { (at(it, y).isNotEmpty() && at(it, y).isBlank()) || wall(at(it, y)) } ?: cols
                TerminalPaneRect(left, y, right, y + 1)
            }
        }
        val boundedPane = frame != null || (bounds.left > 0 && bounds.right < cols && wall(at(bounds.left - 1, y)) && wall(at(bounds.right, y)))
        val text = (bounds.top until bounds.bottom).joinToString("\n") { lines[it].subList(bounds.left, bounds.right).joinToString("").trimEnd() }.trimEnd('\n')
        val joined = StringBuilder()
        var pressedStart = -1
        var pressedEnd = -1
        var nearStart = Int.MAX_VALUE
        var nearEnd = -1
        for (cy in bounds.top until bounds.bottom) {
            if (cy > bounds.top) {
                val startsUrl = lines[cy].subList(bounds.left, bounds.right).joinToString("").let {
                    it.startsWith("https://") || it.startsWith("http://")
                }
                if ((outerSoftWrap && !isWrapped(cy - 1)) || at(bounds.right - 1, cy - 1).isBlank() || at(bounds.left, cy).isBlank() || startsUrl) joined.append('\n')
            }
            for (cx in bounds.left until bounds.right) {
                val start = joined.length
                joined.append(at(cx, cy))
                if (cx == x && cy == y) { pressedStart = start; pressedEnd = joined.length }
                if (cy == y && kotlin.math.abs(cx - x) <= 2 && joined.length > start) {
                    if (start < nearStart) nearStart = start
                    if (joined.length > nearEnd) nearEnd = joined.length
                }
            }
        }
        // Some applications insert hard newlines at a fixed width smaller than the pane.
        // Require several equally wide, aligned URL-only rows and a shorter final row.
        var hardWrappedUrl: String? = null
        if (boundedPane) {
            val urlChars = Regex("^[A-Za-z0-9\\-._~:/?#\\[\\]@!$&'()*+,;=%]+$")
            for (startRow in bounds.top until bounds.bottom) {
                val raw = lines[startRow].subList(bounds.left, bounds.right).joinToString("").trimEnd()
                val indent = raw.indexOfFirst { !it.isWhitespace() }
                if (indent < 0) continue
                val first = raw.substring(indent)
                if (!(first.startsWith("https://") || first.startsWith("http://")) || !urlChars.matches(first)) continue

                // Reassemble screen-edge physical wraps before measuring hard-line widths.
                val logical = mutableListOf<String>()
                val spans = mutableListOf<Pair<Int, Int>>()
                var cy = startRow
                while (cy < bounds.bottom) {
                    val part = StringBuilder()
                    while (cy < bounds.bottom) {
                        val rowText = lines[cy].subList(bounds.left, bounds.right).joinToString("").trimEnd()
                        if (rowText.length <= indent || rowText.take(indent).any { !it.isWhitespace() }) break
                        val fragment = rowText.substring(indent)
                        if (!urlChars.matches(fragment) || (cy != startRow && (fragment.startsWith("https://") || fragment.startsWith("http://")))) break
                        part.append(fragment)
                        spans.add(cy to rowText.length)
                        cy++
                        if (rowText.length < bounds.right - bounds.left) break
                    }
                    if (part.isEmpty()) break
                    logical.add(part.toString())
                }
                if (logical.size < 3) continue
                val width = logical.first().length
                var fullRows = 1
                while (fullRows < logical.size && logical[fullRows].length == width) fullRows++
                if (fullRows < 2 || fullRows >= logical.size || logical[fullRows].length >= width) continue
                val value = logical.take(fullRows + 1).joinToString("")
                val includedRows = logical.take(fullRows + 1).sumOf { it.length }
                var consumed = 0
                val pressedInUrl = spans.any { (spanRow, rowEnd) ->
                    val length = rowEnd - indent
                    val inside = consumed < includedRows && spanRow == y && x - bounds.left in indent until rowEnd
                    consumed += length
                    inside
                }
                if (pressedInUrl) {
                    val whole = UrlFinder.find(value).singleOrNull()
                    if (whole != null && whole.first == 0 && whole.last == value.lastIndex) hardWrappedUrl = value
                }
            }
        }

        val joinedText = joined.toString()
        val foundUrls = UrlFinder.find(joinedText)
        val exactMatch = if (pressedStart < 0 || pressedEnd <= pressedStart) null else
            foundUrls.firstOrNull { pressedStart <= it.last && pressedEnd > it.first }
        // When wide/emoji glyphs to the left of the press (e.g. sidebar icons) differ by 1-2 cells
        // between libghostty and UnicodeWidth, allow matching a URL within +-2 cells on the same row.
        val hasWideBefore = (0 until x).any { cx ->
            val cell = at(cx, y)
            cell.isNotEmpty() && UnicodeWidth.width(cell.codePointAt(0)) >= 2
        }
        val match = exactMatch ?: if (hasWideBefore && nearStart < nearEnd) {
            foundUrls.firstOrNull { nearStart <= it.last && nearEnd > it.first }
        } else null
        // A soft-wrapped final screen row explicitly says the content continues off-screen.
        val truncated = outerSoftWrap && bounds.bottom == rows && isWrapped(rows - 1) && match?.last == joined.lastIndex
        val ordinaryUrl = match?.let { joined.substring(it.first, it.last + 1) }
        // This specific observed flow needs all of its visible authorization fields.
        val authCandidate = hardWrappedUrl ?: ordinaryUrl
        val authPath = authCandidate?.let { Regex("^https?://[^/?#]+(/[^?#]*)?\\?").find(it)?.groupValues?.get(1) }
        val observedAuth = authCandidate != null && authPath?.endsWith("/authorize") == true &&
            Regex("(?:[?&])code=true(?:&|$)").containsMatchIn(authCandidate) &&
            Regex("(?:[?&])client_id=").containsMatchIn(authCandidate)
        val incompleteAuth = observedAuth && (
            listOf("redirect_uri", "scope", "code_challenge", "code_challenge_method", "state").any { name ->
                !Regex("(?:[?&])$name=[^&#]+").containsMatchIn(authCandidate!!)
            } || Regex("%(?![0-9A-Fa-f]{2})").containsMatchIn(authCandidate!!)
        )
        val url = if (truncated || incompleteAuth) null else hardWrappedUrl ?: ordinaryUrl
        val copyText = CopyText.unwrap((bounds.top until bounds.bottom).map { lines[it].subList(bounds.left, bounds.right).joinToString("") }, bounds.right - bounds.left)
        val mediaLink = if (pressedStart >= 0 && pressedEnd > pressedStart) {
            MediaLinkFinder.findAt(joined.toString(), pressedStart, pressedEnd)
        } else null
        val paneMediaLinks = buildList {
            if (mediaLink != null) add(mediaLink)
            for (candidate in MediaLinkFinder.findAll(copyText)) {
                if (none { it.normalizedPath == candidate.normalizedPath }) add(candidate)
                if (size >= 3) break
            }
        }
        return PressedTerminalContent(text, url, copyText, mediaLink, paneMediaLinks)
    }
}
