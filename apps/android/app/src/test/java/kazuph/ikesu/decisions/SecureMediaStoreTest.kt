package kazuph.ikesu.decisions

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File
import kotlin.io.path.createTempDirectory

class SecureMediaStoreTest {
    @Test
    fun storesVerifiesSha256AndExpiresAfter24Hours() {
        val dir = createTempDirectory("ikesu-sms-").toFile()
        try {
            val store = SecureMediaStore(dir)
            val t0 = 1_700_000_000_000L
            val content = "<!doctype html><html><body>ok</body></html>".toByteArray()
            val partial = store.beginPartial("req1")
            partial.writeBytes(content)
            val expectedSha = SecureMediaStore.sha256Hex(partial)
            val id = SecureMediaStore.cacheId("pc1", "path:/tmp/report.html")

            val entry = store.commit(id, partial, "../dir/レポート.html", "text/html", "html", expectedSha, nowMs = t0)
            assertEquals("レポート.html", entry.name)
            assertTrue(entry.file.isFile)
            assertNotNull(store.getValid(id, nowMs = t0 + 1000L))
            assertEquals("あと23時間で自動削除", SecureMediaStore.remainingLabel(entry.expiresAtMs, nowMs = t0 + 1800_000L))

            // Expired at exact 24h boundary -> deleted on lookup and prune
            assertNull(store.getValid(id, nowMs = t0 + SecureMediaStore.TTL_MS))
            assertTrue(!entry.file.exists())
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun rejectsMismatchedSha256AndCleansUpTempFile() {
        val dir = createTempDirectory("ikesu-sms-bad-").toFile()
        try {
            val store = SecureMediaStore(dir)
            val partial = store.beginPartial("reqBad")
            partial.writeBytes("abc".toByteArray())
            try {
                store.commit("id1", partial, "a.png", "image/png", "image", "0".repeat(64), nowMs = 1000L)
                fail("expected SHA-256 mismatch to throw")
            } catch (expected: IllegalStateException) {
                assertTrue(expected.message!!.contains("整合性"))
            }
            assertTrue(!partial.exists())
            assertNull(store.getValid("id1", nowMs = 1000L))
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun pruneRemovesExpiredEntriesAndStaleTemps() {
        val dir = createTempDirectory("ikesu-sms-prune-").toFile()
        try {
            val store = SecureMediaStore(dir)
            val t0 = 10_000_000L
            val p1 = store.beginPartial("old")
            p1.writeBytes(byteArrayOf(1, 2, 3))
            store.commit("k1", p1, "1.png", "image/png", "image", null, nowMs = t0)

            val p2 = store.beginPartial("fresh")
            p2.writeBytes(byteArrayOf(4, 5, 6))
            store.commit("k2", p2, "2.png", "image/png", "image", null, nowMs = t0 + 100_000L)

            val orphan = File(dir, "partial-orphan.tmp").apply { writeText("x"); setLastModified(t0) }
            val removed = store.pruneExpired(nowMs = t0 + SecureMediaStore.TTL_MS + 1000L)
            assertTrue(removed >= 2)
            assertTrue(!orphan.exists())
            assertNull(store.getValid("k1", nowMs = t0 + SecureMediaStore.TTL_MS + 1000L))
            assertNotNull(store.getValid("k2", nowMs = t0 + SecureMediaStore.TTL_MS + 1000L))
        } finally {
            dir.deleteRecursively()
        }
    }
}
