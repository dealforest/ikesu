package kazuph.ikesu.decisions

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class TerminalPressTest {
    private fun screen(vararg lines: String, wraps: BooleanArray? = null): TerminalScreenData {
        val width = lines.maxOf { line ->
            var w = 0
            var off = 0
            while (off < line.length) {
                val cp = line.codePointAt(off)
                w += maxOf(0, UnicodeWidth.width(cp))
                off += Character.charCount(cp)
            }
            w
        }
        val rows = lines.map { line ->
            val cells = MutableList(width) { "" }
            var x = 0
            var last = -1
            var off = 0
            while (off < line.length) {
                val cp = line.codePointAt(off)
                val count = Character.charCount(cp)
                val w = UnicodeWidth.width(cp)
                val glyph = line.substring(off, off + count)
                if (w <= 0) {
                    if (last >= 0) cells[last] += glyph
                } else {
                    if (x >= width) break
                    cells[x] = glyph
                    last = x
                    x += w
                }
                off += count
            }
            cells
        }
        return TerminalScreenData(width, lines.size, rows, wraps ?: BooleanArray(lines.size))
    }

    @Test fun paneIsolationAndUrls() {
        val lines = arrayOf("┌ %1 left ───────┐┌ %2 right ──────┐", "│https://a.co/x  ││https://b.co/y  │", "│more text       ││other           │", "└────────────────┘└────────────────┘")
        val b = screen(*lines)
        val result = TerminalPress.read(b, 5, 2)
        assertEquals("https://a.co/x\nmore text", result.text)
        assertEquals("https://a.co/x", result.url)
        assertNull(TerminalPress.read(b, 3, 3).url)
    }

    @Test fun wrappedUrls() {
        val lines = arrayOf("┌ %1 test ───────────┐", "│https://one.co  abc │", "│https://example.com/│", "│path?q=1            │", "└────────────────────┘")
        val b = screen(*lines)
        assertEquals("https://example.com/path?q=1", TerminalPress.read(b, 3, 4).url)
        assertEquals("https://one.co", TerminalPress.read(b, 4, 2).url)
    }

    @Test fun separateUrlsAndSafeFallback() {
        val lines = arrayOf("https://a.co https://b.co")
        val b = screen(*lines)
        assertEquals("https://a.co", TerminalPress.read(b, 3, 1).url)
        assertEquals("https://b.co", TerminalPress.read(b, 18, 1).url)
        assertNull(TerminalPress.read(b, 13, 1).url)
        assertEquals("https://b.co", TerminalPress.read(b, 18, 1).text)
    }

    @Test fun wideAndCombiningCells() {
        val b = TerminalScreenData.fromText("漢\uD83D\uDE00e\u0301", 12, 1)
        assertEquals("漢\uD83D\uDE00e\u0301", TerminalPress.read(b, 1, 1).text)
    }

    @Test fun fullScreenTuiDoesNotShiftRowsOnSidebarEmojiWidthOverflow() {
        // Simulate a 4-row, 36-col viewport where row 1 has an emoji that causes
        // UnicodeWidth to exceed cols by 1 cell. Row 3's URL must still be at row 3.
        val text = listOf(
            "🎏 HQ     │┌ %1 main ──────────────┐",
            "⭐ fav    ││hello                  │",
            "💼 work   ││https://example.com/ok │",
            "          │└───────────────────────┘",
        ).joinToString("\n")
        val snap = TerminalScreenData.fromText(text, 36, 4)
        val pressed = TerminalPress.read(snap, 16, 3)
        assertEquals("https://example.com/ok", pressed.url)
    }

    @Test fun multipleUrlsInOnePaneLine() {
        val lines = arrayOf("┌ %1 test ────────────────────┐", "│https://a.co https://b.co    │", "└─────────────────────────────┘")
        val b = screen(*lines)
        assertEquals("https://a.co", TerminalPress.read(b, 4, 2).url)
        assertEquals("https://b.co", TerminalPress.read(b, 19, 2).url)
        assertNull(TerminalPress.read(b, 14, 2).url)
    }

    @Test fun sharedBordersAndWrappedLink() {
        val leftWidth = 20
        val rightWidth = 17
        fun header(title: String, width: Int) = " %$title ".padEnd(width, '─')
        val lines = arrayOf(
            "┌" + header("1 left", leftWidth) + "┬" + header("2 right", rightWidth) + "┐",
            "│" + "https://example.com/" + "│" + "other pane".padEnd(rightWidth) + "│",
            "│" + "tail?q=1".padEnd(leftWidth) + "│" + "other row".padEnd(rightWidth) + "│",
            "│" + "ordinary text".padEnd(leftWidth) + "│" + "other text".padEnd(rightWidth) + "│",
            "└" + "─".repeat(leftWidth) + "┴" + "─".repeat(rightWidth) + "┘",
        )
        val b = screen(*lines)
        val result = TerminalPress.read(b, 3, 3)
        assertEquals("https://example.com/tail?q=1", result.url)
        assertEquals("https://example.com/\ntail?q=1\nordinary text", result.text)
        assertEquals("other pane\nother row\nother text", TerminalPress.read(b, 25, 2).text)
    }

    private fun longUrl(): String = "https://example.test/?data=" + "%AB".repeat(164)

    @Test fun eightRowsWithMissingHeaderAndSharedWall() {
        val url = longUrl()
        val parts = url.chunked(70)
        assertEquals(8, parts.size)
        val lines = parts.mapIndexed { index, part ->
            "│" + part.padEnd(70) + "│" + "neighbor $index".padEnd(18) + "│"
        }.toTypedArray()
        val b = screen(*lines)
        for (row in listOf(4, 8)) {
            val result = TerminalPress.read(b, 3, row)
            assertEquals(url, result.url)
            assertEquals(parts.joinToString("\n"), result.text)
        }
        assertEquals((0..7).joinToString("\n") { "neighbor $it" },
            TerminalPress.read(b, 74, 4).text)
    }

    @Test fun eightRowsWithMissingFooter() {
        val parts = longUrl().chunked(70)
        val header = "┌" + " %33 pane ".padEnd(70, '─') + "┐"
        val lines = (listOf(header) + parts.map { "│" + it.padEnd(70) + "│" }).toTypedArray()
        val b = screen(*lines)
        assertEquals(longUrl(), TerminalPress.read(b, 3, 5).url)
        assertEquals(longUrl(), TerminalPress.read(b, 3, 9).url)
    }

    @Test fun actualScreenSoftWrapAndOffscreenEnd() {
        val b = TerminalScreenData.fromText(longUrl(), 70, 8)
        assertEquals(longUrl(), TerminalPress.read(b, 2, 4).url)
        assertEquals(longUrl(), TerminalPress.read(b, 2, 8).url)
        val cropped = TerminalScreenData.fromText(longUrl(), 70, 7)
        assertNull(TerminalPress.read(cropped, 2, 4).url)
    }

    @Test fun consecutiveStandaloneUrlsRemainSeparate() {
        val first = "https://example.test/" + "a".repeat(49)
        assertEquals(70, first.length)
        val second = "https://other.test/next"
        val lines = arrayOf("│" + first + "│", "│" + second.padEnd(70) + "│")
        val b = screen(*lines)
        assertEquals(first, TerminalPress.read(b, 4, 1).url)
        assertEquals(second, TerminalPress.read(b, 4, 2).url)
    }

    @Test fun ghosttyTextProducesScreenEdgeWrap() {
        val b = TerminalScreenData.fromText(longUrl(), 70, 8)
        assertEquals(longUrl(), TerminalPress.read(b, 2, 4).url)
        assertEquals(longUrl(), TerminalPress.read(b, 2, 8).url)
    }

    @Test fun completeFrameEightRowsStillReturnsWholePane() {
        val parts = longUrl().chunked(70)
        val lines = (listOf("┌" + " %33 pane ".padEnd(70, '─') + "┐") +
            parts.map { "│" + it.padEnd(70) + "│" } + listOf("└" + "─".repeat(70) + "┘")).toTypedArray()
        val b = screen(*lines)
        val result = TerminalPress.read(b, 2, 9)
        assertEquals(longUrl(), result.url)
        assertEquals(parts.joinToString("\n"), result.text)
    }

    private fun authorizationUrl(): String {
        val prefix = "https://auth.example.test/oauth/cli/authorize?code=true&client_id=".padEnd(70, 'x')
        val middle = "&redirect_uri=https%3A%2F%2Fclient.example.test%2Fcallback%3Fa%3D1%26b%3D2" +
            "&scope=openid%20profile&code_challenge=" + "Z".repeat(43) +
            "&code_challenge_method=S256&state="
        return (prefix + middle).padEnd(497, 's')
    }

    private fun wideFrame(content: List<String>): Array<String> =
        (listOf("┌" + " %33 auth ".padEnd(90, '─') + "┬" + " %34 next ".padEnd(20, '─') + "┐") +
            content.map { "│" + it.padEnd(90) + "│" + "neighbor.example".padEnd(20) + "│" } +
            listOf("└" + "─".repeat(90) + "┴" + "─".repeat(20) + "┘")).toTypedArray()

    @Test fun hardNewlinesReconstructAllAuthorizationParameters() {
        val url = authorizationUrl()
        val pieces = url.chunked(70)
        assertEquals(listOf(70, 70, 70, 70, 70, 70, 70, 7), pieces.map { it.length })
        val b = screen(*wideFrame(pieces))
        for (row in listOf(2, 5, 9)) {
            assertEquals(url, TerminalPress.read(b, 2, row).url)
        }
        assertEquals(url, TerminalPress.read(b, 8, 9).url)
        assertEquals(null, TerminalPress.read(b, 94, 4).url)
        assertEquals(null, TerminalPress.read(b, 80, 4).url)
    }

    @Test fun authorizationFirstLineAloneIsNotOpened() {
        val b = screen(*wideFrame(listOf(authorizationUrl().take(70), "")))
        assertNull(TerminalPress.read(b, 3, 2).url)
    }

    @Test fun unrelatedProseAndSeparateUrlsAreNotAppended() {
        val url = "https://example.test/normal?x=1"
        val b = screen(*wideFrame(listOf(url, "ordinary prose follows here", "https://other.test/", "another unrelated sentence")))
        assertEquals(url, TerminalPress.read(b, 3, 2).url)
        assertEquals("https://other.test/", TerminalPress.read(b, 3, 4).url)
        assertNull(TerminalPress.read(b, 3, 3).url)
    }

    @Test fun ordinaryAuthorizationLinkWithoutRedirectIsAllowed() {
        val url = "https://auth.example.test/oauth/cli/authorize?response_type=code&client_id=demo"
        val b = screen(*wideFrame(listOf(url, "")))
        assertEquals(url, TerminalPress.read(b, 3, 2).url)
    }

    @Test fun incompleteAuthorizationWithShortVisibleContinuationIsNotOpened() {
        val prefix = authorizationUrl().take(70)
        val b = screen(*wideFrame(listOf(prefix, "x".repeat(70), "tail")))
        assertNull(TerminalPress.read(b, 3, 2).url)
        assertNull(TerminalPress.read(b, 3, 4).url)
    }

    @Test fun twoFullRowsThenOrdinarySentenceDoNotJoin() {
        val first = "https://example.test/" + "x".repeat(49)
        val b = screen(*wideFrame(listOf(first, "a".repeat(70), "ordinary prose here")))
        assertEquals(first, TerminalPress.read(b, 3, 2).url)
        assertNull(TerminalPress.read(b, 3, 4).url)
    }

    @Test fun narrowPaneReflowsEachHardLineAndKeepsPressedCells() {
        val parts = authorizationUrl().chunked(70)
        val physical = parts.flatMap { it.chunked(42) }
        val lines = (listOf("┌" + " %33 auth ".padEnd(42, '─') + "┐") +
            physical.map { "│" + it.padEnd(42) + "│" } + listOf("└" + "─".repeat(42) + "┘")).toTypedArray()
        val b = screen(*lines)
        for (row in listOf(2, 3, 8, 15, 16)) {
            assertEquals(authorizationUrl(), TerminalPress.read(b, 2, row).url)
        }
    }

    @Test fun missingEndAfterRedirectDoesNotOpenKnownFlow() {
        val partial = authorizationUrl().chunked(70).take(4)
        val b = screen(*wideFrame(partial))
        for (row in listOf(2, 4, 5)) assertNull(TerminalPress.read(b, 3, row).url)
        val shortPartial = authorizationUrl().substringBefore("&state=") + "&state="
        val partialBuffer = screen(*wideFrame(shortPartial.chunked(70)))
        assertNull(TerminalPress.read(partialBuffer, 3, 2).url)
    }

    @Test fun knownFlowGuardDoesNotDependOnLineWidth() {
        val first = authorizationUrl().take(68)
        val b = screen(*wideFrame(listOf(first, "")))
        assertNull(TerminalPress.read(b, 3, 2).url)
    }

    @Test fun incompleteEncodedSuffixIsNotOpened() {
        val partial = authorizationUrl().take(490) + "%A"
        val b = screen(*wideFrame(partial.chunked(70)))
        assertNull(TerminalPress.read(b, 3, 2).url)
    }

    @Test fun differentHardLineWidthAlsoReconstructs() {
        val b = screen(*wideFrame(authorizationUrl().chunked(58)))
        assertEquals(authorizationUrl(), TerminalPress.read(b, 3, 3).url)
    }

    @Test fun knownFlowGuardDoesNotApplyToOtherPathsOrCodeValues() {
        val urls = listOf("https://auth.example.test/oauth/cli/notauthorize?code=true&client_id=demo",
            "https://auth.example.test/oauth/cli/authorize?code=false&client_id=demo")
        val b = screen(*wideFrame(urls))
        urls.forEachIndexed { i, url ->
            assertEquals(url, TerminalPress.read(b, 3, i + 2).url)
        }
    }

    @Test fun pcPaneLayoutFindsAVisibleLinkWithoutBorders() {
        val width = 54
        val url = authorizationUrl()
        val pieces = url.chunked(width)
        val lines = (listOf("outside the pane".padEnd(width) + "another") +
            pieces.map { it.padEnd(width) + "neighbor" } +
            listOf("ordinary text".padEnd(width) + "neighbor")).toTypedArray()
        val cols = lines.maxOf { it.length }
        val rows = lines.size
        val b = screen(*lines)
        val layout = TerminalPaneLayout.decode(JSONObject("""
            {"kind":"panes","cols":$cols,"rows":$rows,"panes":[
                {"id":33,"x":0,"y":1,"w":$width,"h":${rows - 1}},
                {"id":34,"x":$width,"y":1,"w":8,"h":${rows - 1}}]}
        """.trimIndent()))

        assertNull(TerminalPress.read(b, 7, 5).url)
        for (row in listOf(2, 5, pieces.size + 1)) {
            val result = TerminalPress.read(b, 7, row, layout)
            assertEquals(url, result.url)
            assertEquals((pieces + "ordinary text").joinToString("\n"), result.text)
        }
        assertNull(TerminalPress.read(b, 7, 1, layout).url)
        assertEquals("", TerminalPress.read(b, 7, 1, layout).text)
        assertEquals("", TerminalPress.read(screen(*lines.dropLast(1).toTypedArray()), 7, 5, layout).text)
        assertNull(TerminalPress.read(b, width + 2, 5, layout).url)
    }

    @Test fun extractsLocalHtmlAndImagePathsFromPane() {
        val lines = wideFrame(listOf(
            "Report saved: /Users/kazuph/Downloads/ikesu-report.html",
            "Screenshot: ~/Desktop/check_screen.png",
        ))
        val b = screen(*lines)
        val pressedHtml = TerminalPress.read(b, 22, 2)
        assertEquals("/Users/kazuph/Downloads/ikesu-report.html", pressedHtml.mediaLink?.normalizedPath)
        assertEquals("html", pressedHtml.mediaLink?.kind)
        assertEquals(2, pressedHtml.paneMediaLinks.size)
        assertEquals("~/Desktop/check_screen.png", pressedHtml.paneMediaLinks[1].normalizedPath)
    }
}
