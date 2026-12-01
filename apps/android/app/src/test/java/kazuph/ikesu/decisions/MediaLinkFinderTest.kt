package kazuph.ikesu.decisions

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

class MediaLinkFinderTest {
    @Test
    fun extractsImagesVideosAndHtmlPathsIncludingFileUrlsTildeAndMarkdown() {
        val text = """
            結果はこちら /Users/kazuph/Downloads/検証レポート.html。
            画像: `~/Desktop/screen_1.png`
            動画は [デモ動画](file:///Users/kazuph/tmp/%E5%8B%95%E7%94%BB.mp4) です。
            通常のテキスト /Users/kazuph/notes.txt は無視する。
        """.trimIndent()

        val found = MediaLinkFinder.findAll(text)
        assertEquals(3, found.size)
        assertEquals("/Users/kazuph/Downloads/検証レポート.html", found[0].normalizedPath)
        assertEquals("html", found[0].kind)
        assertEquals("~/Desktop/screen_1.png", found[1].normalizedPath)
        assertEquals("image", found[1].kind)
        assertEquals("/Users/kazuph/tmp/動画.mp4", found[2].normalizedPath)
        assertEquals("video", found[2].kind)
        assertEquals("動画.mp4", found[2].displayName)
    }

    @Test
    fun findAtMatchesPressedCharacterRangeOnly() {
        val line = "確認: /Users/kazuph/out/report.html と /Users/kazuph/out/shot.png"
        val htmlIndex = line.indexOf("report.html")
        val hit = MediaLinkFinder.findAt(line, htmlIndex, htmlIndex + 1)
        assertNotNull(hit)
        assertEquals("/Users/kazuph/out/report.html", hit!!.normalizedPath)
        assertNull(MediaLinkFinder.findAt(line, 0, 2))
    }
}
