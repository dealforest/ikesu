package kazuph.ikesu.decisions

data class DetectedMediaLink(
    val range: IntRange,
    val raw: String,
    val normalizedPath: String,
    val displayName: String,
    val kind: String,
)

/**
 * Extracts local image, video, and HTML paths from terminal panes or ASK text,
 * supporting file:// URLs, ~/ paths, Markdown links, backticks, and Japanese filenames.
 */
object MediaLinkFinder {
    private const val EXT = "(?:png|jpe?g|gif|webp|mp4|mov|m4v|webm|ogv|ogg|html?)"
    private val pattern = Regex(
        """(file://[^\s<>"'`]+?\.$EXT|(?:~/|/)[^\s<>"'`()\[\]{}「」『』【】、。，,;!?]+?\.$EXT)(?=$|[\s<>"'`()\[\]{}「」『』【】、。，,;!?])""",
        RegexOption.IGNORE_CASE,
    )
    private val markdownPattern = Regex(
        """!?\[[^\]\n]*\]\(\s*(?:<([^>\n]+\.$EXT)>|([^\s)]+\.$EXT))(?:\s+["'][^"'\n]*["'])?\s*\)""",
        RegexOption.IGNORE_CASE,
    )

    fun kindOf(path: String): String {
        val ext = path.substringAfterLast('.', "").lowercase()
        return when (ext) {
            "html", "htm" -> "html"
            "mp4", "mov", "m4v", "webm", "ogv", "ogg" -> "video"
            "png", "jpg", "jpeg", "gif", "webp" -> "image"
            else -> ""
        }
    }

    fun normalize(raw: String): String? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty() || trimmed.contains('\u0000')) return null
        val path = if (trimmed.startsWith("file://", ignoreCase = true)) {
            val rest = trimmed.substring(7)
            val withoutHost = when {
                rest.startsWith("localhost/", ignoreCase = true) -> rest.substring("localhost".length)
                rest.startsWith("/") -> rest
                else -> return null
            }
            runCatching { java.net.URLDecoder.decode(withoutHost, "UTF-8") }.getOrNull() ?: return null
        } else {
            trimmed
        }
        if (!(path.startsWith("/") || path.startsWith("~/"))) return null
        return if (kindOf(path).isNotEmpty()) path else null
    }

    fun findAll(text: String): List<DetectedMediaLink> {
        if (text.isEmpty()) return emptyList()
        val found = mutableListOf<DetectedMediaLink>()
        val covered = mutableListOf<IntRange>()

        for (match in markdownPattern.findAll(text)) {
            val raw = (match.groupValues[1].ifEmpty { match.groupValues[2] }).trim()
            val normalized = normalize(raw) ?: continue
            val kind = kindOf(normalized)
            found += DetectedMediaLink(
                range = match.range,
                raw = raw,
                normalizedPath = normalized,
                displayName = normalized.substringAfterLast('/').ifEmpty { normalized },
                kind = kind,
            )
            covered += match.range
        }

        for (match in pattern.findAll(text)) {
            if (covered.any { it.first <= match.range.last && match.range.first <= it.last }) continue
            val raw = match.value
            val normalized = normalize(raw) ?: continue
            val kind = kindOf(normalized)
            found += DetectedMediaLink(
                range = match.range,
                raw = raw,
                normalizedPath = normalized,
                displayName = normalized.substringAfterLast('/').ifEmpty { normalized },
                kind = kind,
            )
        }
        return found.sortedBy { it.range.first }.distinctBy { it.normalizedPath }
    }

    fun findAt(text: String, startOffset: Int, endOffset: Int): DetectedMediaLink? {
        if (startOffset < 0 || endOffset <= startOffset) return null
        return findAll(text).firstOrNull { startOffset <= it.range.last && endOffset > it.range.first }
    }
}
