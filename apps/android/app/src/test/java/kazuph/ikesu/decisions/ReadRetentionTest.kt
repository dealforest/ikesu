package kazuph.ikesu.decisions

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ReadRetentionTest {
    @Test
    fun retainsTextWhenForegroundAndOperableOtherwiseLocks() {
        assertEquals(DisconnectAction.SOFT_RETAIN, ReadRetentionPolicy.onTransportLost(inForeground = true, wasOperable = true))
        assertEquals(DisconnectAction.HARD_LOCK, ReadRetentionPolicy.onTransportLost(inForeground = false, wasOperable = true))
        assertEquals(DisconnectAction.HARD_LOCK, ReadRetentionPolicy.onTransportLost(inForeground = true, wasOperable = false))
    }

    @Test
    fun mergeNoticePreservesUnlockedBodyWhileRemovingResolvedDecisions() {
        val current = JSONArray()
            .put(JSONObject().put("id", "pc~d1").put("raw_title", "報告1").put("body", "詳しい本文").put("locked", false))
            .put(JSONObject().put("id", "pc~d2").put("raw_title", "完了済み").put("body", "消える").put("locked", false))
        val notice = JSONArray()
            .put(JSONObject().put("id", "pc~d1").put("raw_title", "報告1").put("locked", true).put("notify", false))
            .put(JSONObject().put("id", "pc~d3").put("raw_title", "新規").put("locked", true).put("notify", true))

        val merged = ReadRetentionPolicy.mergeNoticePreservingReadOnly(current, notice)
        assertEquals(2, merged.length())
        val first = merged.getJSONObject(0)
        assertEquals("pc~d1", first.getString("id"))
        assertEquals("詳しい本文", first.getString("body"))
        assertFalse(first.getBoolean("locked"))
        assertTrue(first.getBoolean("offline_readonly"))
        assertFalse(first.getBoolean("notify"))

        val second = merged.getJSONObject(1)
        assertEquals("pc~d3", second.getString("id"))
        assertTrue(second.getBoolean("locked"))
    }
}
