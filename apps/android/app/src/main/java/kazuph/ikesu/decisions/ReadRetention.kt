package kazuph.ikesu.decisions

import org.json.JSONArray
import org.json.JSONObject

enum class DisconnectAction {
    SOFT_RETAIN,
    HARD_LOCK,
}

/**
 * Pure policy for deciding whether a dropped connection keeps currently displayed
 * text readable in read-only mode (while the app is in foreground) or locks immediately.
 */
object ReadRetentionPolicy {
    fun onTransportLost(inForeground: Boolean, wasOperable: Boolean): DisconnectAction =
        if (inForeground && wasOperable) DisconnectAction.SOFT_RETAIN else DisconnectAction.HARD_LOCK

    fun markOfflineReadOnly(items: JSONArray): JSONArray {
        val out = JSONArray()
        for (i in 0 until items.length()) {
            val item = items.optJSONObject(i) ?: continue
            val copy = JSONObject(item.toString())
            if (!copy.optBoolean("locked")) copy.put("offline_readonly", true)
            out.put(copy)
        }
        return out
    }

    /**
     * When the relay reconnects while the user is actively reading an unlocked decision,
     * the bridge initially pushes a locked `notice` list before biometrics run again.
     * Keep already-visible unlocked items in read-only mode until the full `snapshot` arrives.
     */
    fun mergeNoticePreservingReadOnly(current: JSONArray, incomingNoticeItems: JSONArray): JSONArray {
        val retainedById = linkedMapOf<String, JSONObject>()
        for (i in 0 until current.length()) {
            val item = current.optJSONObject(i) ?: continue
            val id = item.optString("id")
            if (id.isNotEmpty() && !item.optBoolean("locked")) {
                retainedById[id] = JSONObject(item.toString()).put("offline_readonly", true)
            }
        }
        if (retainedById.isEmpty()) return incomingNoticeItems
        val out = JSONArray()
        for (i in 0 until incomingNoticeItems.length()) {
            val noticeItem = incomingNoticeItems.optJSONObject(i) ?: continue
            val id = noticeItem.optString("id")
            val retained = retainedById[id]
            if (retained != null) {
                retained.put("notify", noticeItem.optBoolean("notify", retained.optBoolean("notify", true)))
                out.put(retained)
            } else {
                out.put(noticeItem)
            }
        }
        return out
    }
}
