package kazuph.ikesu.decisions

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class TerminalReplyFilterTest {
    private fun filter(s: String): String =
        String(TerminalReplyFilter.filter(s.toByteArray(Charsets.UTF_8)), Charsets.UTF_8)

    @Test fun allowsCellWindowDsrDaColorsAndKittyAck() {
        val samples = listOf(
            "\u001b[6;32;16t",
            "\u001b[4;1200;800t",
            "\u001b[0n",
            "\u001b[?62;22c",
            "\u001b[>1;10;0c",
            "\u001b]10;rgb:ffff/ffff/ffff\u0007",
            "\u001b]11;rgb:0000/0000/0000\u001b\\",
            "\u001b_Gi=1;OK\u001b\\",
        )
        for (sample in samples) {
            assertEquals(sample, filter(sample))
        }
    }

    @Test fun dropsSgrPixelMouseReportOsc52AndPlainText() {
        assertEquals("", filter("\u001b[?1016;2\$y"))
        assertEquals("", filter("\u001b]52;c;c2VjcmV0\u0007"))
        assertEquals("", filter("hello world\r\n"))
        assertEquals("", filter("\u001b[I"))
    }

    @Test fun stripsDisallowedPartsFromMixedReplyChunk() {
        val mixed = "noise\u001b[?1016;2\$y\u001b[6;32;16t\u001b]52;c;abc\u0007\u001b[4;960;640t\u001b[0n"
        assertEquals("\u001b[6;32;16t\u001b[4;960;640t\u001b[0n", filter(mixed))
    }

    @Test fun terminalReplyMessageTypeRequiresNegotiatedCapability() {
        assertEquals("screen_reply", terminalReplyMessageType(true))
        assertNull(terminalReplyMessageType(false))
    }
}
