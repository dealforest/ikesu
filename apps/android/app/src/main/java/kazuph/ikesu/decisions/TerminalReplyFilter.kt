package kazuph.ikesu.decisions

import java.io.ByteArrayOutputStream

/**
 * Allows only safe, expected terminal query replies from `libghostty-vt` back to the PC PTY:
 * - CSI 6;H;Wt / CSI 4;H;Wt (cell/window pixel geometry -> triggers Kitty Graphics Koi)
 * - CSI 0n / CSI row;col R (DSR OK -> Koi frame output fence, cursor position)
 * - CSI ?...c / CSI >...c (DA1 / DA2)
 * - OSC 10;... / OSC 11;... (foreground/background color query responses)
 * - APC G... ST (Kitty graphics protocol acknowledgements)
 *
 * Explicitly drops DECRQM (`CSI ? 1016 ; ... $ y`) so `ikesu` stays in 1-based cell mouse mode matching
 * [KeyBytes.click] and [KeyBytes.wheel], as well as clipboard/OSC 52 or arbitrary raw bytes.
 */
internal object TerminalReplyFilter {
    private val allowedCSI = listOf(
        Regex("^[46];[0-9]+;[0-9]+t$"),
        Regex("^0n$"),
        Regex("^[0-9]+;[0-9]+R$"),
        Regex("^(\\?|>)([0-9]+)(;[0-9]+)*c$"),
    )

    fun filter(bytes: ByteArray): ByteArray {
        if (bytes.isEmpty()) return ByteArray(0)
        val out = ByteArrayOutputStream(bytes.size)
        var i = 0
        while (i < bytes.size) {
            if (bytes[i].toInt() and 0xFF != 0x1B || i + 1 >= bytes.size) {
                i++
                continue
            }
            val kind = bytes[i + 1].toInt() and 0xFF
            when (kind) {
                '['.code -> {
                    val start = i
                    var j = i + 2
                    while (j < bytes.size) {
                        val b = bytes[j].toInt() and 0xFF
                        if (b in 0x40..0x7E) break
                        if (b !in 0x20..0x3F) {
                            j = -1
                            break
                        }
                        j++
                    }
                    if (j in (i + 2) until bytes.size) {
                        val body = String(bytes, i + 2, j - (i + 2) + 1, Charsets.US_ASCII)
                        if (allowedCSI.any { it.matches(body) }) {
                            out.write(bytes, start, j - start + 1)
                        }
                        i = j + 1
                    } else {
                        i++
                    }
                }
                ']'.code, '_'.code -> {
                    val start = i
                    val term = findStringTerminator(bytes, i + 2)
                    if (term != null) {
                        val (endExclusive, contentEnd) = term
                        val body = String(bytes, i + 2, contentEnd - (i + 2), Charsets.UTF_8)
                        val allowed = if (kind == ']'.code) {
                            body.startsWith("10;") || body.startsWith("11;")
                        } else {
                            body.startsWith("G")
                        }
                        if (allowed) {
                            out.write(bytes, start, endExclusive - start)
                        }
                        i = endExclusive
                    } else {
                        i++
                    }
                }
                else -> i++
            }
        }
        return out.toByteArray()
    }

    /** Returns (endExclusive, contentEnd) where terminator is BEL (0x07) or ST (ESC \). */
    private fun findStringTerminator(bytes: ByteArray, from: Int): Pair<Int, Int>? {
        var j = from
        while (j < bytes.size) {
            val b = bytes[j].toInt() and 0xFF
            if (b == 0x07) return (j + 1) to j
            if (b == 0x1B && j + 1 < bytes.size && (bytes[j + 1].toInt() and 0xFF) == '\\'.code) {
                return (j + 2) to j
            }
            j++
        }
        return null
    }
}
