package kazuph.ikesu.decisions

import android.annotation.SuppressLint
import android.app.Dialog
import android.content.Context
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.view.Gravity
import android.view.ViewGroup
import android.view.WindowManager
import android.webkit.CookieManager
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import java.io.ByteArrayInputStream
import java.io.FileInputStream

/**
 * Sandboxed full-screen viewer for locally fetched HTML reports (e.g. Slack HTML).
 * Blocks all external network requests, file:// URLs, cookies, and storage APIs,
 * keeps FLAG_SECURE enabled, and provides a top-right Download button.
 */
class HtmlViewerDialog(
    context: Context,
    private val entry: SecureMediaStore.VaultEntry,
    private val onDownload: (SecureMediaStore.VaultEntry) -> Unit,
) : Dialog(context, android.R.style.Theme_Black_NoTitleBar_Fullscreen) {
    private val webView: WebView

    companion object {
        private const val SANDBOX_ORIGIN = "https://ikesu-local.invalid"
        private const val SANDBOX_URL = "$SANDBOX_ORIGIN/index.html"
        private const val CSP =
            "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; media-src data:; font-src data:;"
    }

    @SuppressLint("SetJavaScriptEnabled")
    @Suppress("DEPRECATION")
    private fun configureWebView(view: WebView) {
        CookieManager.getInstance().setAcceptCookie(false)
        view.settings.apply {
            javaScriptEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            allowFileAccessFromFileURLs = false
            allowUniversalAccessFromFileURLs = false
            domStorageEnabled = false
            databaseEnabled = false
            saveFormData = false
            setSupportMultipleWindows(false)
            cacheMode = WebSettings.LOAD_NO_CACHE
            mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            builtInZoomControls = true
            displayZoomControls = false
            useWideViewPort = true
            loadWithOverviewMode = true
        }
        view.webViewClient = object : WebViewClient() {
            override fun shouldInterceptRequest(view: WebView?, request: WebResourceRequest?): WebResourceResponse {
                val url = request?.url?.toString()
                if (url == SANDBOX_URL) {
                    return runCatching {
                        WebResourceResponse(
                            "text/html",
                            "utf-8",
                            200,
                            "OK",
                            mapOf("Content-Security-Policy" to CSP),
                            FileInputStream(entry.file),
                        )
                    }.getOrElse { emptyForbidden() }
                }
                return emptyForbidden()
            }

            override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?): Boolean {
                Toast.makeText(context, "安全表示のため外部リンクは開きません", Toast.LENGTH_SHORT).show()
                return true
            }
        }
    }

    private fun emptyForbidden(): WebResourceResponse =
        WebResourceResponse("text/plain", "utf-8", 403, "Forbidden", emptyMap(), ByteArrayInputStream(ByteArray(0)))

    init {
        val dp = context.resources.displayMetrics.density
        val green = 0xFF33FF66.toInt()
        val dim = 0xFF94A3B8.toInt()

        fun actionButton(label: String, filled: Boolean = false) = TextView(context).apply {
            text = label
            textSize = 15f
            setTextColor(if (filled) Color.BLACK else green)
            setTypeface(typeface, Typeface.BOLD)
            background = GradientDrawable().apply {
                setColor(if (filled) green else 0xFF111827.toInt())
                setStroke((1.5f * dp).toInt(), green)
                cornerRadius = 8 * dp
            }
            val h = (12 * dp).toInt()
            val v = (8 * dp).toInt()
            setPadding(h, v, h, v)
        }

        val root = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.BLACK)
        }
        val topBar = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(0xFF0B1120.toInt())
            val pad = (10 * dp).toInt()
            setPadding(pad, (12 * dp).toInt(), pad, pad)
        }
        val close = actionButton("✕").apply { setOnClickListener { dismiss() } }
        val titleWrap = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding((10 * dp).toInt(), 0, (10 * dp).toInt(), 0)
            addView(TextView(context).apply {
                text = entry.name
                textSize = 14f
                setTextColor(Color.WHITE)
                setTypeface(typeface, Typeface.BOLD)
                maxLines = 1
                ellipsize = android.text.TextUtils.TruncateAt.END
            })
            addView(TextView(context).apply {
                text = "専用領域 · ${SecureMediaStore.remainingLabel(entry.expiresAtMs)}"
                textSize = 11f
                setTextColor(dim)
                maxLines = 1
            })
        }
        val download = actionButton("⬇ 保存", filled = true).apply {
            setOnClickListener { onDownload(entry) }
        }
        topBar.addView(close)
        topBar.addView(titleWrap, LinearLayout.LayoutParams(0, -2, 1f))
        topBar.addView(download)

        webView = WebView(context)
        configureWebView(webView)
        root.addView(topBar, LinearLayout.LayoutParams(-1, -2))
        root.addView(webView, LinearLayout.LayoutParams(-1, 0, 1f))
        setContentView(root, ViewGroup.LayoutParams(-1, -1))
        window?.setFlags(WindowManager.LayoutParams.FLAG_SECURE, WindowManager.LayoutParams.FLAG_SECURE)
        window?.setBackgroundDrawableResource(android.R.color.black)
        webView.loadUrl(SANDBOX_URL)
    }

    override fun onStop() {
        webView.stopLoading()
        webView.loadUrl("about:blank")
        webView.clearCache(true)
        webView.destroy()
        super.onStop()
    }
}
