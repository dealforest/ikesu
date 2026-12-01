package kazuph.ikesu.decisions

import android.app.Activity
import android.app.AlertDialog
import android.app.Dialog
import android.graphics.BitmapFactory
import android.widget.Toast
import java.io.File

/**
 * Shared helper for opening images, videos, and HTML files on demand into app-private storage
 * (`SecureMediaStore`), showing a progress dialog while downloading, and providing an explicit
 * top-right Download action into Android's Downloads/ikesu directory.
 */
class MediaOpener(
    private val activity: Activity,
    private val onAfterViewerClosed: () -> Unit = {},
) {
    private var progressDialog: AlertDialog? = null
    private var activeRequestId: String? = null
    private var activeDialog: Dialog? = null

    fun dismissAll() {
        activeRequestId?.let { DecisionState.cancelMediaFetch(it) }
        activeRequestId = null
        progressDialog?.dismiss()
        progressDialog = null
        activeDialog?.dismiss()
        activeDialog = null
    }

    fun openDecisionMedia(sourceId: String, decisionPublicId: String, key: String, name: String) {
        val store = SecureMediaStore(activity)
        val cacheId = SecureMediaStore.cacheId(sourceId, "decision:$decisionPublicId:$key")
        val cached = store.getValid(cacheId)
        if (cached != null) {
            showVaultEntry(cached)
            return
        }
        startFetch(sourceId, cacheId, name) { listener ->
            DecisionState.fetchDecisionMedia(sourceId, cacheId, decisionPublicId, key, listener)
        }
    }

    fun openLocalPath(sourceId: String, path: String, displayName: String) {
        val store = SecureMediaStore(activity)
        val cacheId = SecureMediaStore.cacheId(sourceId, "path:$path")
        val cached = store.getValid(cacheId)
        if (cached != null) {
            showVaultEntry(cached)
            return
        }
        startFetch(sourceId, cacheId, displayName) { listener ->
            DecisionState.fetchLocalMedia(sourceId, cacheId, path, listener)
        }
    }

    private fun startFetch(
        sourceId: String,
        cacheId: String,
        displayName: String,
        launch: (DecisionState.MediaFetchListener) -> String?,
    ) {
        if (activity.isFinishing || activity.isDestroyed) return
        val source = DecisionState.sources[sourceId]
        if (source == null || !source.connected || !source.operable) {
            Toast.makeText(activity, "顔・指紋で開いて接続中にすると取得できます", Toast.LENGTH_LONG).show()
            return
        }
        activeRequestId?.let { DecisionState.cancelMediaFetch(it) }
        progressDialog?.dismiss()

        val dialog = AlertDialog.Builder(activity)
            .setTitle("安全に取得中")
            .setMessage("$displayName\nアプリ専用領域へダウンロードしています…")
            .setNegativeButton("キャンセル") { _, _ ->
                activeRequestId?.let { DecisionState.cancelMediaFetch(it) }
                activeRequestId = null
            }
            .setOnCancelListener {
                activeRequestId?.let { DecisionState.cancelMediaFetch(it) }
                activeRequestId = null
            }
            .show()
        progressDialog = dialog

        val reqId = launch(object : DecisionState.MediaFetchListener {
            override fun onProgress(receivedBytes: Long, totalBytes: Long) {
                if (activity.isFinishing || activity.isDestroyed) return
                val pct = if (totalBytes > 0) " (${((receivedBytes * 100) / totalBytes).coerceIn(0, 100)}%)" else ""
                dialog.setMessage("$displayName\nアプリ専用領域へダウンロード中$pct")
            }

            override fun onReady(entry: SecureMediaStore.VaultEntry) {
                activeRequestId = null
                progressDialog?.dismiss()
                progressDialog = null
                if (!activity.isFinishing && !activity.isDestroyed) showVaultEntry(entry)
            }

            override fun onError(message: String) {
                activeRequestId = null
                progressDialog?.dismiss()
                progressDialog = null
                if (!activity.isFinishing && !activity.isDestroyed) {
                    Toast.makeText(activity, "開けませんでした: $message", Toast.LENGTH_LONG).show()
                }
            }
        })
        if (reqId == null) {
            progressDialog?.dismiss()
            progressDialog = null
            Toast.makeText(activity, "通信中のPCに接続できませんでした", Toast.LENGTH_LONG).show()
        } else {
            activeRequestId = reqId
        }
    }

    fun showVaultEntry(entry: SecureMediaStore.VaultEntry) {
        if (activity.isFinishing || activity.isDestroyed) return
        activeDialog?.dismiss()
        val exportAction: () -> Unit = {
            SecureMediaStore.exportToDownloads(activity, entry)
                .onSuccess { dest -> Toast.makeText(activity, "保存しました: $dest", Toast.LENGTH_LONG).show() }
                .onFailure { err -> Toast.makeText(activity, "保存できませんでした: ${err.message}", Toast.LENGTH_LONG).show() }
        }
        val opened: Dialog = when (entry.kind) {
            "html" -> HtmlViewerDialog(activity, entry) { exportAction() }
            "video" -> VideoViewerDialog(activity, entry.id, entry.file, onDownload = exportAction)
            else -> {
                val bitmap = decodeBoundedBitmap(entry.file)
                if (bitmap == null) {
                    Toast.makeText(activity, "画像を開けませんでした", Toast.LENGTH_LONG).show()
                    return
                }
                ImageViewerDialog(
                    activity,
                    bitmap,
                    expiresAtMs = entry.expiresAtMs,
                    onDownload = exportAction,
                    onVolumeUpClose = onAfterViewerClosed,
                )
            }
        }
        opened.setOnDismissListener {
            if (activeDialog === opened) activeDialog = null
            onAfterViewerClosed()
        }
        activeDialog = opened
        opened.show()
    }

    private fun decodeBoundedBitmap(file: File): android.graphics.Bitmap? = runCatching {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.absolutePath, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
        var sample = 1
        while (bounds.outWidth / sample > 2048 || bounds.outHeight / sample > 2048) sample *= 2
        BitmapFactory.decodeFile(file.absolutePath, BitmapFactory.Options().apply { inSampleSize = sample })
    }.getOrNull()
}
