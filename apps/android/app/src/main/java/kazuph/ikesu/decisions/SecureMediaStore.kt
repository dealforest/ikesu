package kazuph.ikesu.decisions

import android.content.ContentValues
import android.content.Context
import android.os.Environment
import android.provider.MediaStore
import org.json.JSONObject
import java.io.File
import java.io.FileInputStream
import java.security.MessageDigest

/**
 * Stores fetched images, videos, and HTML files exclusively inside app-private storage
 * (`filesDir/secure_media`), enforces a hard 24-hour TTL and a 250 MB cap, and exports
 * to Android's Downloads/ikesu only when the user explicitly requests it.
 */
class SecureMediaStore(private val rootDir: File) {
    constructor(context: Context) : this(File(context.filesDir, DIR_NAME))

    data class VaultEntry(
        val id: String,
        val name: String,
        val mime: String,
        val kind: String,
        val size: Long,
        val storedAtMs: Long,
        val expiresAtMs: Long,
        val file: File,
    )

    companion object {
        const val DIR_NAME = "secure_media"
        const val TTL_MS = 24L * 60L * 60L * 1000L
        const val MAX_TOTAL_BYTES = 250L * 1024L * 1024L
        private const val ORPHAN_TMP_TTL_MS = 30L * 60L * 1000L

        fun cacheId(sourceId: String, cacheKey: String): String =
            sha256Hex("$sourceId\u0000$cacheKey".toByteArray(Charsets.UTF_8))

        fun sha256Hex(file: File): String {
            val digest = MessageDigest.getInstance("SHA-256")
            FileInputStream(file).use { input ->
                val buffer = ByteArray(16 * 1024)
                while (true) {
                    val read = input.read(buffer)
                    if (read <= 0) break
                    digest.update(buffer, 0, read)
                }
            }
            return digest.digest().joinToString("") { "%02x".format(it) }
        }

        private fun sha256Hex(bytes: ByteArray): String =
            MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

        fun sanitizeFilename(raw: String, fallback: String = "ikesu-file"): String {
            val base = raw.substringAfterLast('/').substringAfterLast('\\')
                .replace(Regex("[\\u0000-\\u001f\\u007f/:*?\"<>|]"), "_")
                .trim()
            return if (base.isEmpty() || base == "." || base == "..") fallback else base
        }

        fun remainingLabel(expiresAtMs: Long, nowMs: Long = System.currentTimeMillis()): String {
            val remainingMs = (expiresAtMs - nowMs).coerceAtLeast(0L)
            val totalMinutes = (remainingMs + 59_999L) / 60_000L
            val hours = totalMinutes / 60L
            return if (hours >= 1L) "あと${hours}時間で自動削除" else "あと${totalMinutes.coerceAtLeast(1L)}分で自動削除"
        }

        fun exportToDownloads(context: Context, entry: VaultEntry): Result<String> {
            if (!entry.file.isFile) return Result.failure(IllegalStateException("保存元のファイルが見つかりません"))
            val safeName = sanitizeFilename(entry.name)
            val resolver = context.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, safeName)
                put(MediaStore.Downloads.MIME_TYPE, entry.mime)
                put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/ikesu")
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: return Result.failure(IllegalStateException("ダウンロード保存先を作成できませんでした"))
            return runCatching {
                resolver.openOutputStream(uri)?.use { out ->
                    FileInputStream(entry.file).use { input -> input.copyTo(out) }
                } ?: error("ダウンロード先へ書き込めませんでした")
                values.clear()
                values.put(MediaStore.Downloads.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
                "Downloads/ikesu/$safeName"
            }.onFailure {
                runCatching { resolver.delete(uri, null, null) }
            }
        }
    }

    private fun ensureRoot(): File {
        if (!rootDir.exists()) rootDir.mkdirs()
        return rootDir
    }

    private fun dataFile(id: String) = File(ensureRoot(), "item-$id.bin")
    private fun metaFile(id: String) = File(ensureRoot(), "item-$id.json")

    fun beginPartial(requestId: String): File {
        val safe = requestId.replace(Regex("[^A-Za-z0-9_-]"), "_")
        return File(ensureRoot(), "partial-$safe.tmp")
    }

    fun getValid(id: String, nowMs: Long = System.currentTimeMillis()): VaultEntry? {
        val meta = readEntry(id) ?: run {
            deleteEntry(id)
            return null
        }
        if (nowMs >= meta.expiresAtMs || !meta.file.isFile) {
            deleteEntry(id)
            return null
        }
        return meta
    }

    fun commit(
        id: String,
        partialFile: File,
        name: String,
        mime: String,
        kind: String,
        expectedSha256: String? = null,
        nowMs: Long = System.currentTimeMillis(),
    ): VaultEntry {
        if (!partialFile.isFile) throw IllegalStateException("受信ファイルが見つかりません")
        if (!expectedSha256.isNullOrBlank()) {
            val actual = sha256Hex(partialFile)
            if (!actual.equals(expectedSha256, ignoreCase = true)) {
                partialFile.delete()
                throw IllegalStateException("ファイルの整合性検証に失敗しました")
            }
        }
        val dest = dataFile(id)
        val meta = metaFile(id)
        if (dest.exists()) dest.delete()
        if (!partialFile.renameTo(dest)) {
            partialFile.copyTo(dest, overwrite = true)
            partialFile.delete()
        }
        val safeName = sanitizeFilename(name)
        val storedAt = nowMs
        val expiresAt = nowMs + TTL_MS
        val size = dest.length()
        val json = JSONObject()
            .put("id", id)
            .put("name", safeName)
            .put("mime", mime)
            .put("kind", kind)
            .put("size", size)
            .put("storedAtMs", storedAt)
            .put("expiresAtMs", expiresAt)
        val tmpMeta = File(ensureRoot(), "item-$id.json.tmp")
        tmpMeta.writeText(json.toString(), Charsets.UTF_8)
        if (!tmpMeta.renameTo(meta)) {
            meta.writeText(json.toString(), Charsets.UTF_8)
            tmpMeta.delete()
        }
        pruneExpired(nowMs)
        return VaultEntry(id, safeName, mime, kind, size, storedAt, expiresAt, dest)
    }

    fun pruneExpired(nowMs: Long = System.currentTimeMillis()): Int {
        if (!rootDir.exists()) return 0
        var removed = 0
        val files = rootDir.listFiles() ?: return 0
        // Remove orphaned temporary files older than 30 minutes.
        for (file in files) {
            if (file.name.endsWith(".tmp") && nowMs - file.lastModified() >= ORPHAN_TMP_TTL_MS) {
                if (file.delete()) removed++
            }
        }
        val valid = mutableListOf<VaultEntry>()
        val ids = files.mapNotNull { file ->
            when {
                file.name.startsWith("item-") && file.name.endsWith(".json") ->
                    file.name.removePrefix("item-").removeSuffix(".json")
                file.name.startsWith("item-") && file.name.endsWith(".bin") ->
                    file.name.removePrefix("item-").removeSuffix(".bin")
                else -> null
            }
        }.toSet()

        for (id in ids) {
            val entry = readEntry(id)
            if (entry == null || !entry.file.isFile || nowMs >= entry.expiresAtMs) {
                if (deleteEntry(id)) removed++
            } else {
                valid += entry
            }
        }
        var totalBytes = valid.sumOf { it.size }
        if (totalBytes > MAX_TOTAL_BYTES) {
            for (oldest in valid.sortedBy { it.storedAtMs }) {
                if (totalBytes <= MAX_TOTAL_BYTES) break
                if (deleteEntry(oldest.id)) {
                    removed++
                    totalBytes -= oldest.size
                }
            }
        }
        return removed
    }

    private fun readEntry(id: String): VaultEntry? = runCatching {
        val meta = File(rootDir, "item-$id.json")
        val data = File(rootDir, "item-$id.bin")
        if (!meta.isFile || !data.isFile) return null
        val json = JSONObject(meta.readText(Charsets.UTF_8))
        VaultEntry(
            id = json.getString("id"),
            name = json.getString("name"),
            mime = json.getString("mime"),
            kind = json.getString("kind"),
            size = data.length(),
            storedAtMs = json.getLong("storedAtMs"),
            expiresAtMs = json.getLong("expiresAtMs"),
            file = data,
        )
    }.getOrNull()

    private fun deleteEntry(id: String): Boolean {
        val dataDeleted = File(rootDir, "item-$id.bin").delete()
        val metaDeleted = File(rootDir, "item-$id.json").delete()
        return dataDeleted || metaDeleted
    }
}
