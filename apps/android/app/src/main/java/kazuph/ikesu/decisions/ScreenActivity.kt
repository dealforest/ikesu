package kazuph.ikesu.decisions

import android.app.Activity
import android.app.AlertDialog
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Typeface
import android.net.Uri
import android.os.Bundle
import android.provider.OpenableColumns
import android.text.InputType
import android.util.Base64
import android.view.GestureDetector
import android.view.Gravity
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.ScaleGestureDetector
import android.view.View
import android.view.WindowManager
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import io.github.sagernet.libghostty.GhosttyCursorStyle
import io.github.sagernet.libghostty.GhosttyTerminalSession
import io.github.sagernet.libghostty.GhosttyTerminalView
import org.json.JSONObject

/** What the screen does with a message from a PC. */
internal enum class ScreenRoute { HANDLE, CLOSE_STRAY, RELEASE, IGNORE }

/** A message from the shown PC is handled, except a screen_opened that answers no screen_open sent to it. A screen
 *  opened on any other PC (one switched away from) is closed; an error from the PC still opening frees the next open. */
internal fun screenRoute(from: String, type: String, shown: String?, openingFrom: String?): ScreenRoute = when {
    from == shown && (type != "screen_opened" || from == openingFrom) -> ScreenRoute.HANDLE
    type == "screen_opened" -> ScreenRoute.CLOSE_STRAY
    type == "error" && from == openingFrom -> ScreenRoute.RELEASE
    else -> ScreenRoute.IGNORE
}

/** Size changes may only open a remote screen while the activity is started and listening, with no screen open or opening. */
internal fun shouldOpenOnSize(started: Boolean, hasListener: Boolean, screenId: Int, opening: Boolean): Boolean =
    started && hasListener && screenId < 0 && !opening

/** Automatic terminal replies use dedicated "screen_reply" only when negotiated; legacy bridges do not receive them. */
internal fun terminalReplyMessageType(supportsScreenReply: Boolean): String? =
    if (supportsScreenReply) "screen_reply" else null

/** Why a keystroke cannot currently be sent to the PC screen. */
internal enum class ScreenSendBlock { NONE, DISCONNECTED, LOCKED, SCREEN_NOT_OPEN }

internal fun screenSendBlock(connected: Boolean, operable: Boolean, screenId: Int): ScreenSendBlock = when {
    !connected -> ScreenSendBlock.DISCONNECTED
    !operable -> ScreenSendBlock.LOCKED
    screenId < 0 -> ScreenSendBlock.SCREEN_NOT_OPEN
    else -> ScreenSendBlock.NONE
}

internal fun formatScreenHeaderLabel(base: String, sourceCount: Int): String =
    if (sourceCount >= 2) "$base ▾" else base

/** Messages about the remote screen, handed from DecisionService to the open ScreenActivity on the main thread. */
object ScreenBus {
    var listener: ((source: String, message: JSONObject) -> Unit)? = null
}

/** One key of the extra-keys rows: a tap does [main]; a swipe up or a long press does [popup] (like Termux). */
data class ExtraKey(val label: String, val main: ScreenKey, val popupLabel: String? = null, val popup: ScreenKey? = null)

/** What a key does. Modifiers wait for the next key; the others send bytes right away. */
sealed class ScreenKey {
    data class Text(val text: String) : ScreenKey()
    data class Code(val keyCode: Int, val modifiers: Int = 0) : ScreenKey()
    data class Modifier(val bit: Int) : ScreenKey()
    data class Bytes(val bytes: ByteArray) : ScreenKey()
    data class Action(val run: () -> Unit) : ScreenKey()
}

/** Turns keys plus the waiting modifiers into the bytes a terminal sends (xterm and the kitty keyboard protocol). */
object KeyBytes {
    const val SHIFT = 1; const val ALT = 2; const val CTRL = 4; const val SUPER = 8

    fun text(text: String, mods: Int): ByteArray {
        if (mods == 0 || text.codePointCount(0, text.length) != 1) return text.toByteArray(Charsets.UTF_8)
        var cp = text.codePointAt(0)
        // ⌘ has no byte form of its own: send the key as CSI u with the super bit, which ikesu reads.
        if (mods and SUPER != 0) return "\u001b[${Character.toLowerCase(cp)};${1 + mods}u".toByteArray()
        if (mods and SHIFT != 0) cp = Character.toUpperCase(cp)
        var out = String(Character.toChars(cp)).toByteArray(Charsets.UTF_8)
        if (mods and CTRL != 0) {
            val c = Character.toUpperCase(cp)
            out = when {
                c in '@'.code..'_'.code -> byteArrayOf((c and 0x1f).toByte())
                cp == ' '.code -> byteArrayOf(0)
                cp == '?'.code -> byteArrayOf(0x7f)
                else -> out
            }
        }
        if (mods and ALT != 0) out = byteArrayOf(27) + out
        return out
    }

    fun fromMetaState(metaState: Int): Int {
        var mods = 0
        if (metaState and KeyEvent.META_SHIFT_ON != 0) mods = mods or SHIFT
        if (metaState and KeyEvent.META_ALT_ON != 0) mods = mods or ALT
        if (metaState and KeyEvent.META_CTRL_ON != 0) mods = mods or CTRL
        if (metaState and KeyEvent.META_META_ON != 0) mods = mods or SUPER
        return mods
    }

    fun code(keyCode: Int, mods: Int, cursorApp: Boolean): ByteArray? {
        // Legacy TAB and Ctrl+TAB share 0x09, so preserve Ctrl using CSI-u.
        if (keyCode == KeyEvent.KEYCODE_TAB && mods and CTRL != 0) return "\u001b[9;${1 + mods}u".toByteArray()
        if (mods and SUPER != 0) {
            val letter = when (keyCode) {
                KeyEvent.KEYCODE_DPAD_UP -> 'A'; KeyEvent.KEYCODE_DPAD_DOWN -> 'B'
                KeyEvent.KEYCODE_DPAD_RIGHT -> 'C'; KeyEvent.KEYCODE_DPAD_LEFT -> 'D'; else -> null
            }
            if (letter != null) return "\u001b[1;${1 + mods}$letter".toByteArray()
            val base = when (keyCode) { KeyEvent.KEYCODE_ENTER -> 13; KeyEvent.KEYCODE_TAB -> 9; KeyEvent.KEYCODE_DEL -> 127; KeyEvent.KEYCODE_ESCAPE -> 27; else -> return null }
            return "\u001b[$base;${1 + mods}u".toByteArray()
        }
        val vtMods = mods and (SHIFT or ALT or CTRL)
        val modParam = 1 + vtMods
        fun arrowOrHomeEnd(letter: Char): ByteArray = when {
            vtMods != 0 -> "\u001b[1;$modParam$letter".toByteArray()
            cursorApp -> "\u001bO$letter".toByteArray()
            else -> "\u001b[$letter".toByteArray()
        }
        fun tilde(num: Int): ByteArray =
            if (vtMods != 0) "\u001b[$num;$modParam~".toByteArray() else "\u001b[$num~".toByteArray()
        fun ss3Function(letter: Char): ByteArray =
            if (vtMods != 0) "\u001b[1;$modParam$letter".toByteArray() else "\u001bO$letter".toByteArray()

        return when (keyCode) {
            KeyEvent.KEYCODE_DPAD_UP -> arrowOrHomeEnd('A')
            KeyEvent.KEYCODE_DPAD_DOWN -> arrowOrHomeEnd('B')
            KeyEvent.KEYCODE_DPAD_RIGHT -> arrowOrHomeEnd('C')
            KeyEvent.KEYCODE_DPAD_LEFT -> arrowOrHomeEnd('D')
            KeyEvent.KEYCODE_MOVE_HOME -> arrowOrHomeEnd('H')
            KeyEvent.KEYCODE_MOVE_END -> arrowOrHomeEnd('F')
            KeyEvent.KEYCODE_INSERT -> tilde(2)
            KeyEvent.KEYCODE_FORWARD_DEL -> tilde(3)
            KeyEvent.KEYCODE_PAGE_UP -> tilde(5)
            KeyEvent.KEYCODE_PAGE_DOWN -> tilde(6)
            KeyEvent.KEYCODE_F1 -> ss3Function('P')
            KeyEvent.KEYCODE_F2 -> ss3Function('Q')
            KeyEvent.KEYCODE_F3 -> ss3Function('R')
            KeyEvent.KEYCODE_F4 -> ss3Function('S')
            KeyEvent.KEYCODE_F5 -> tilde(15)
            KeyEvent.KEYCODE_F6 -> tilde(17)
            KeyEvent.KEYCODE_F7 -> tilde(18)
            KeyEvent.KEYCODE_F8 -> tilde(19)
            KeyEvent.KEYCODE_F9 -> tilde(20)
            KeyEvent.KEYCODE_F10 -> tilde(21)
            KeyEvent.KEYCODE_F11 -> tilde(23)
            KeyEvent.KEYCODE_F12 -> tilde(24)
            KeyEvent.KEYCODE_TAB -> when (vtMods) {
                0 -> byteArrayOf('\t'.code.toByte())
                SHIFT -> "\u001b[Z".toByteArray()
                ALT -> "\u001b\t".toByteArray()
                else -> "\u001b[9;${modParam}u".toByteArray()
            }
            KeyEvent.KEYCODE_ENTER -> when (vtMods) {
                0 -> byteArrayOf(13)
                ALT -> "\u001b\r".toByteArray()
                else -> "\u001b[13;${modParam}u".toByteArray()
            }
            KeyEvent.KEYCODE_DEL -> when (vtMods) {
                0 -> byteArrayOf(0x7f)
                ALT -> byteArrayOf(27, 0x7f)
                CTRL -> byteArrayOf(0x08)
                else -> "\u001b[127;${modParam}u".toByteArray()
            }
            KeyEvent.KEYCODE_ESCAPE -> if (vtMods and ALT != 0) byteArrayOf(27, 27) else byteArrayOf(27)
            else -> null
        }
    }

    /** One SGR mouse click (press and release) at a 1-based cell. */
    /** One SGR mouse wheel notch (up shows older lines). ikesu scrolls its own history, or passes it to the app. */
    fun wheel(col: Int, row: Int, up: Boolean): ByteArray = "\u001b[<${if (up) 64 else 65};$col;${row}M".toByteArray()
    fun click(col: Int, row: Int, button: Int = 0): ByteArray = "\u001b[<$button;$col;${row}M\u001b[<$button;$col;${row}m".toByteArray()

    /** Text pasted as one block, so the program can tell it from typing. */
    fun paste(text: String): ByteArray = "\u001b[200~${text.replace("\u001b", "")}\u001b[201~".toByteArray(Charsets.UTF_8)
}

/** The whole ikesu screen of one PC, drawn at the phone's size (PROTOCOL 4). Keys go to the PC; the terminal's own
 *  automatic replies (queries, clipboard) are never sent. */
class ScreenActivity : Activity() {
    companion object {
        const val SOURCE = "source"
        /** A MainActivity intent to open over this screen (from a notification). */
        const val PANEL = "panel"
        /** F12: the key the PC side binds to showing and hiding the spaces list on the phone's screen. */
        private val SIDEBAR_KEY = "\u001b[24~".toByteArray()
        private val PREVIOUS_SPACE_KEY = "\u001b[20~".toByteArray()
        private val NEXT_SPACE_KEY = "\u001b[21~".toByteArray()
        /** The app's first page is up: the decisions and settings (MainActivity) open as a panel over it. */
        @Volatile var running = false
        private const val RED = 0xFFE53935.toInt()
        private const val GREEN = 0xFF33FF66.toInt()
        private const val DARK_GREEN = 0xFF1E9948.toInt()
        private const val PICK_FILE = 41
        private const val MAX_FILE_BYTES = 20 * 1024 * 1024
        /** The PC refuses one screen_input over 64 KB; paste in pieces below that. */
        private const val INPUT_PIECE = 48 * 1024
    }

    /** The PC shown: the one asked for, else the one shown before, else the first that can be operated. */
    private var source: String? = null
    private fun target(): DecisionSource? = source?.let { DecisionState.sources[it] }
    /** Over the terminal while the PC's screen cannot be shown: what is happening and what to do. */
    private lateinit var cover: LinearLayout
    private lateinit var coverText: TextView
    private lateinit var coverButton: TextView
    private lateinit var offlineBanner: LinearLayout
    private lateinit var offlineBannerText: TextView
    private lateinit var offlineBannerButton: TextView
    private lateinit var view: TerminalCanvas
    private lateinit var status: TextView
    /** Top right: 🔔 and how many decisions wait. A tap goes to the decisions; the 🖥️ there comes back. */
    private lateinit var bell: TextView
    private val changes = object : android.content.BroadcastReceiver() { override fun onReceive(c: Context?, i: Intent?) { markBell(); refresh() } }
    private var started = false
    private var hasRenderedScreen = false
    private val mediaOpener by lazy { MediaOpener(this) }

    private fun pickSource(): String? {
        val all = DecisionState.sources.values
        source?.let { if (it in DecisionState.sources) return it }
        return (all.firstOrNull { it.connected && it.operable } ?: all.firstOrNull { it.connected } ?: all.firstOrNull())?.id
    }

    private fun setStatusText(base: String) {
        status.text = formatScreenHeaderLabel(base, DecisionState.sources.size)
    }

    /** Shows the PC's screen when it can be operated, or keeps the last screen readable in a thin-network banner. */
    private fun refresh() {
        if (!::cover.isInitialized) return
        source = pickSource()
        val t = target()
        val name = t?.name ?: "PC"
        fun show(message: String, action: String?, run: () -> Unit) {
            offlineBanner.visibility = View.GONE
            cover.visibility = View.VISIBLE; coverText.text = message
            coverButton.visibility = if (action == null) View.GONE else View.VISIBLE
            coverButton.text = action ?: ""; coverButton.setOnClickListener { run() }
            setStatusText(name)
        }
        fun showOfflineBanner(message: String, action: String?, run: () -> Unit) {
            cover.visibility = View.GONE
            offlineBanner.visibility = View.VISIBLE
            offlineBannerText.text = message
            offlineBannerButton.visibility = if (action == null) View.GONE else View.VISIBLE
            offlineBannerButton.text = action ?: ""
            offlineBannerButton.setOnClickListener { run() }
            setStatusText("$name（閲覧のみ）")
        }
        when {
            t == null -> show("PC が登録されていません。右上の ⚙ の設定で、PC を登録してください。", "設定を開く") { openPanel("settings") }
            !t.connected && hasRenderedScreen -> showOfflineBanner("回線が切れました · 再接続中（閲覧のみ）", null) {}
            !t.connected -> show("$name に接続しています…", null) {}
            !t.operable && hasRenderedScreen -> {
                showOfflineBanner("再接続しました（閲覧のみ）", "顔・指紋で操作再開") { unlock() }
                if (resumed && !askedUnlock && t.link?.ready == true) { askedUnlock = true; unlock() }
            }
            !t.operable -> {
                show("$name の画面は、顔・指紋で開くと出ます。", "顔・指紋で開く") { unlock() }
                // The link came up after the app opened: ask once, as opening the app does.
                if (resumed && !askedUnlock && t.link?.ready == true) { askedUnlock = true; unlock() }
            }
            else -> {
                cover.visibility = View.GONE
                offlineBanner.visibility = View.GONE
                setStatusText(name)
                if (started && screenId < 0 && !opening && view.cols > 0) open(view.cols, view.rows)
            }
        }
        updateInputHint()
    }

    private fun updateInputHint() {
        val field = input ?: return
        val t = target()
        field.hint = when (screenSendBlock(t?.connected == true, t?.operable == true, screenId)) {
            ScreenSendBlock.NONE -> "ここに打って Enter で送る（空で Enter は改行を送る）"
            ScreenSendBlock.DISCONNECTED -> "再接続中（送信できません）"
            ScreenSendBlock.LOCKED -> "閲覧のみ（顔・指紋で操作再開すると送れます）"
            ScreenSendBlock.SCREEN_NOT_OPEN -> "画面を開いています…"
        }
    }

    /** The decisions ("list") or the settings ("settings") as a panel over this screen. */
    private fun openPanel(extra: String) = startActivity(Intent(this, MainActivity::class.java).putExtra(extra, true))

    /** Ends the PC's screen shown here (it stays on the PC side for other clients). */
    private fun dropScreen() {
        closeNative(); choosing = null; answeredInput = null; view.removeCallbacks(choiceTimeout)
        if (screenId >= 0) target()?.send(JSONObject().put("type", "screen_close").put("screen", screenId))
        screenId = -1; supportsScreenReply = false; opening = false; openingFrom = null; wanted = null; paneLayout = null
    }

    private fun choosePc() {
        val all = DecisionState.sources.values.toList()
        if (all.size < 2) return
        AlertDialog.Builder(this).setTitle("どの PC の画面を出すか")
            .setItems(all.map { "${it.name}${if (it.connected) "" else "（未接続）"}" }.toTypedArray()) { _, i ->
                if (all[i].id == source) return@setItems
                // Close the old PC's screen, then switch before clearing: clearing reports a new size, and that
                // opens the screen on whichever PC is chosen at that moment.
                dropScreen(); hasRenderedScreen = false; source = all[i].id
                status.text = "${all[i].name} に切り替えています…"
                view.clear(); refresh()
            }.show()
    }

    private fun markBell() {
        if (!::bell.isInitialized) return
        val waiting = DecisionState.decisions.length()
        bell.text = if (waiting > 0) "🔔 $waiting" else "🔔"
        bell.setTextColor(if (waiting > 0) Color.WHITE else GREEN)
        bell.background = if (waiting > 0) android.graphics.drawable.GradientDrawable().apply {
            setColor(RED); cornerRadius = 6 * resources.displayMetrics.density
        } else keyBackground(false, resources.displayMetrics.density)
    }
    private var screenId = -1
    private var supportsScreenReply = false
    /** A screen_open is on its way; size changes wait for screen_opened instead of opening a second screen. */
    private var opening = false
    /** The PC the pending screen_open went to; a screen_opened from any other PC is closed, not shown. */
    private var openingFrom: String? = null
    private var wanted: Pair<Int, Int>? = null
    private var mods = 0
    private val modifierViews = mutableMapOf<Int, TextView>()
    private val voice by lazy { VoiceRecorder(this) }
    private var transcribing = false
    private var micView: TextView? = null
    private var input: android.widget.EditText? = null
    /** The photo or file picker is in front: keep the PC's screen open, so the same space is still shown on return. */
    private var picking = false
    /** ikesu's menus and dialogs, shown as Android lists and dialogs (its ui.native_menus signal). */
    private var scanner = NativeUiScanner()
    private var paneLayout: TerminalPaneLayout? = null
    private var native: AlertDialog? = null
    private var nativeShown: String? = null
    /** A menu row being chosen one step at a time (see MenuKeys.step), found again by its words in each new signal. */
    private class Choice(val title: String, val label: String, val detail: String)
    private var choosing: Choice? = null
    private var lastMenu: JSONObject? = null
    private val choiceTimeout = Runnable { if (choosing != null) { choosing = null; nativeShown = null; lastMenu?.let { showNative(it) } } }
    /** An input dialog answered with this text: its signals while ikesu types the text in are not shown again. */
    private var answeredInput: Pair<String, String>? = null
    /** A file read while the screen was (re)opening, sent once screen_opened arrives. */
    private var pendingFile: Pair<String, String>? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.setFlags(WindowManager.LayoutParams.FLAG_SECURE, WindowManager.LayoutParams.FLAG_SECURE)
        running = true
        // Recordings left by a killed process are never sent.
        cacheDir.listFiles { file -> file.name.startsWith("voice") && file.name.endsWith(".m4a") }?.forEach { it.delete() }
        if (android.os.Build.VERSION.SDK_INT >= 33 && checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) != android.content.pm.PackageManager.PERMISSION_GRANTED)
            requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 1)
        startForegroundService(Intent(this, DecisionService::class.java))
        source = askedSource(intent)
        source = pickSource()
        val name = target()?.name ?: "PC"
        val dp = resources.displayMetrics.density
        val screenSp = getSharedPreferences("ui", MODE_PRIVATE).getFloat("screenTextSp", 13f)
        view = TerminalCanvas(this, screenSp, keys = { bytes -> sendKeyBytes(bytes) }, onTerminalReply = { bytes -> sendTerminalReply(bytes) }, onTap = { col, row -> send(KeyBytes.click(col, row)) },
            onLongPress = { col, row -> longPressMenu(col, row) }, onWheel = { col, row, up, n -> send(ByteArray(0).let { var b = it; repeat(n) { b += KeyBytes.wheel(col, row, up) }; b }) },
            onTextSize = { sp -> getSharedPreferences("ui", MODE_PRIVATE).edit().putFloat("screenTextSp", sp).apply() })
        bell = TextView(this).apply {
            textSize = 18f; gravity = Gravity.CENTER; setPadding((12 * dp).toInt(), 0, (12 * dp).toInt(), 0)
            contentDescription = "判断待ち"
            setOnClickListener { openPanel("list") }
        }
        val gear = TextView(this).apply {
            text = "⚙"; textSize = 20f; setTextColor(GREEN); gravity = Gravity.CENTER; setPadding((12 * dp).toInt(), 0, (12 * dp).toInt(), 0)
            contentDescription = "設定"; background = keyBackground(false, dp)
            setOnClickListener { openPanel("settings") }
        }
        markBell()
        status = TextView(this).apply { text = formatScreenHeaderLabel(name, DecisionState.sources.size); setOnClickListener { choosePc() }; setTextColor(GREEN); textSize = 18f; setPadding((12 * dp).toInt(), (6 * dp).toInt(), (20 * dp).toInt(), (6 * dp).toInt()) }

        // The owner's Termux layout (dotfiles/.termux/termux.properties), plus ⇧, ⌘, the ikesu prefix, voice, files and the keyboard.
        val rows = listOf(
            listOf(ExtraKey("⇧", ScreenKey.Modifier(KeyBytes.SHIFT)), ExtraKey("⌘", ScreenKey.Modifier(KeyBytes.SUPER)),
                ExtraKey("^T", ScreenKey.Bytes(byteArrayOf(20))),
                ExtraKey("貼付", ScreenKey.Action { pasteClipboard() }), ExtraKey("📎", ScreenKey.Action { pickFile() }),
                ExtraKey("🎤", ScreenKey.Action { toggleVoice() })),
            listOf(ExtraKey("ESC", ScreenKey.Code(KeyEvent.KEYCODE_ESCAPE), "exit", ScreenKey.Bytes("exit\r".toByteArray())), ExtraKey("|", ScreenKey.Text("|"), "PGUP", ScreenKey.Code(KeyEvent.KEYCODE_PAGE_UP)),
                ExtraKey("$", ScreenKey.Text("$"), "PGDN", ScreenKey.Code(KeyEvent.KEYCODE_PAGE_DOWN)), ExtraKey("/", ScreenKey.Text("/"), "clear", ScreenKey.Text("/clear")),
                ExtraKey("#", ScreenKey.Text("#")), ExtraKey("↑", ScreenKey.Code(KeyEvent.KEYCODE_DPAD_UP), "new", ScreenKey.Bytes(byteArrayOf(20))),
                ExtraKey("@", ScreenKey.Text("@")), ExtraKey("\\", ScreenKey.Text("\\")), ExtraKey("BKSP", ScreenKey.Code(KeyEvent.KEYCODE_DEL))),
            listOf(ExtraKey("TAB", ScreenKey.Code(KeyEvent.KEYCODE_TAB), "S-TAB", ScreenKey.Code(KeyEvent.KEYCODE_TAB, KeyBytes.SHIFT)),
                ExtraKey("CTRL", ScreenKey.Modifier(KeyBytes.CTRL), "^C", ScreenKey.Bytes(byteArrayOf(3))), ExtraKey("ALT", ScreenKey.Modifier(KeyBytes.ALT)),
                ExtraKey("!", ScreenKey.Text("!")), ExtraKey("←", ScreenKey.Code(KeyEvent.KEYCODE_DPAD_LEFT), "prev", ScreenKey.Bytes(byteArrayOf(16))),
                ExtraKey("↓", ScreenKey.Code(KeyEvent.KEYCODE_DPAD_DOWN)), ExtraKey("→", ScreenKey.Code(KeyEvent.KEYCODE_DPAD_RIGHT), "next", ScreenKey.Bytes(byteArrayOf(14))),
                ExtraKey("~", ScreenKey.Text("~"), "^", ScreenKey.Text("^")), ExtraKey("⏎", ScreenKey.Code(KeyEvent.KEYCODE_ENTER), "\\⏎", ScreenKey.Bytes("\\\r".toByteArray()))),
        )
        val keys = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setBackgroundColor(Color.BLACK); setPadding((2 * dp).toInt(), (2 * dp).toInt(), (2 * dp).toInt(), (2 * dp).toInt()) }
        // Every row spans the same 9-column grid, so the keys line up (a 6-key row gets 1.5 columns each).
        for (row in rows) {
            val line = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; weightSum = 9f }
            for (key in row) line.addView(keyView(key, dp), LinearLayout.LayoutParams(0, (40 * dp).toInt(), 9f / row.size).apply { setMargins((1.5f * dp).toInt(), (1.5f * dp).toInt(), (1.5f * dp).toInt(), (1.5f * dp).toInt()) })
            keys.addView(line, LinearLayout.LayoutParams(-1, -2))
        }
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL; setBackgroundColor(Color.BLACK)
            addView(LinearLayout(this@ScreenActivity).apply {
                orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL
                // The PC's ikesu hides its spaces list on the phone (the PC side sets this up); ≡ shows and hides it (F12).
                addView(TextView(this@ScreenActivity).apply {
                    text = "≡"; textSize = 22f; setTextColor(GREEN); gravity = Gravity.CENTER
                    contentDescription = "スペース一覧"; background = keyBackground(false, dp)
                    setOnClickListener { send(SIDEBAR_KEY) }
                }, LinearLayout.LayoutParams((48 * dp).toInt(), (40 * dp).toInt()).apply { setMargins((8 * dp).toInt(), (2 * dp).toInt(), 0, (2 * dp).toInt()) })
                addView(status, LinearLayout.LayoutParams(0, -2, 1f))
                addView(bell, LinearLayout.LayoutParams(-2, (40 * dp).toInt()).apply { setMargins(0, (2 * dp).toInt(), (6 * dp).toInt(), (2 * dp).toInt()) })
                addView(gear, LinearLayout.LayoutParams(-2, (40 * dp).toInt()).apply { setMargins(0, (2 * dp).toInt(), (8 * dp).toInt(), (2 * dp).toInt()) })
            }, LinearLayout.LayoutParams(-1, -2))
            offlineBanner = LinearLayout(this@ScreenActivity).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setBackgroundColor(0xFF3B2404.toInt())
                visibility = View.GONE
                setPadding((12 * dp).toInt(), (6 * dp).toInt(), (12 * dp).toInt(), (6 * dp).toInt())
                offlineBannerText = TextView(this@ScreenActivity).apply {
                    textSize = 14f; setTextColor(0xFFFFCC33.toInt())
                }
                addView(offlineBannerText, LinearLayout.LayoutParams(0, -2, 1f))
                offlineBannerButton = TextView(this@ScreenActivity).apply {
                    textSize = 14f; setTextColor(Color.BLACK); setTypeface(typeface, Typeface.BOLD)
                    background = android.graphics.drawable.GradientDrawable().apply { setColor(GREEN); cornerRadius = 6 * dp }
                    setPadding((10 * dp).toInt(), (6 * dp).toInt(), (10 * dp).toInt(), (6 * dp).toInt())
                    visibility = View.GONE
                }
                addView(offlineBannerButton, LinearLayout.LayoutParams(-2, -2).apply { marginStart = (8 * dp).toInt() })
            }
            addView(offlineBanner, LinearLayout.LayoutParams(-1, -2))
            addView(FrameLayout(this@ScreenActivity).apply {
                addView(view, FrameLayout.LayoutParams(-1, -1))
                cover = LinearLayout(this@ScreenActivity).apply {
                    orientation = LinearLayout.VERTICAL; setBackgroundColor(Color.BLACK); visibility = View.GONE
                    setPadding((20 * dp).toInt(), (40 * dp).toInt(), (20 * dp).toInt(), 0)
                    isClickable = true
                    coverText = TextView(this@ScreenActivity).apply { textSize = 22f; setTextColor(GREEN) }
                    addView(coverText, LinearLayout.LayoutParams(-1, -2))
                    coverButton = TextView(this@ScreenActivity).apply {
                        textSize = 22f; setTextColor(Color.BLACK); gravity = Gravity.CENTER
                        background = android.graphics.drawable.GradientDrawable().apply { setColor(GREEN); cornerRadius = 12 * dp }
                    }
                    addView(coverButton, LinearLayout.LayoutParams(-1, (60 * dp).toInt()).apply { topMargin = (24 * dp).toInt() })
                }
                addView(cover, FrameLayout.LayoutParams(-1, -1))
            }, LinearLayout.LayoutParams(-1, 0, 1f))
            addView(inputLine(dp), LinearLayout.LayoutParams(-1, -2).apply { setMargins((4 * dp).toInt(), (2 * dp).toInt(), (4 * dp).toInt(), (2 * dp).toInt()) })
            addView(keys, LinearLayout.LayoutParams(-1, -2))
        }
        // targetSdk 35 draws under the status bar, navigation bar and keyboard: keep the screen inside them.
        root.setOnApplyWindowInsetsListener { v, insets ->
            val bars = insets.getInsets(android.view.WindowInsets.Type.systemBars() or android.view.WindowInsets.Type.displayCutout())
            val ime = insets.getInsets(android.view.WindowInsets.Type.ime())
            v.setPadding(bars.left, bars.top, bars.right, maxOf(bars.bottom, ime.bottom))
            insets
        }
        setContentView(root)
        view.onSize = { cols, rows2 -> sizeChanged(cols, rows2) }
        receivePanelRequest(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent); setIntent(intent)
        askedSource(intent)?.let { asked -> if (asked != source) { dropScreen(); hasRenderedScreen = false; source = asked; view.clear(); refresh() } }
        receivePanelRequest(intent)
    }

    /** The PC asked for by [intent]. This screen is the launcher, so any app can start it: extras it cannot read
     *  (another type, a broken parcel) are ignored instead of ending the app. */
    private fun askedSource(intent: Intent): String? = runCatching { intent.getStringExtra(SOURCE) }.getOrNull()

    /** A notification's decision opens as a panel over this screen. Only the known values are carried over to a new
     *  intent of our own: never the received one, and never anything another app put in it. */
    private fun receivePanelRequest(intent: Intent) {
        // getParcelableExtra(name, class) needs Android 13; the app runs from Android 12.
        @Suppress("DEPRECATION") val panel = runCatching { intent.getParcelableExtra<android.os.Parcelable>(PANEL) }.getOrNull() as? Intent
        runCatching { intent.removeExtra(PANEL) }
        if (panel == null) return
        val request = runCatching {
            Intent(this, MainActivity::class.java).apply {
                panel.getStringExtra("decision")?.let { putExtra("decision", it) }
                if (panel.getBooleanExtra("list", false)) putExtra("list", true)
                if (panel.getBooleanExtra("settings", false)) putExtra("settings", true)
                // The debug-only text size (TextScale.fromIntent) also survives the trip, within its range.
                if ((applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0 && panel.hasExtra("text_scale"))
                    putExtra("text_scale", TextScale.clamp(panel.getFloatExtra("text_scale", 1f)))
            }
        }.getOrNull() ?: return
        startActivity(request)
    }

    private var resumed = false
    private var askedUnlock = false
    private fun unlock() = Unlock.run(this) { m -> Toast.makeText(this, m, Toast.LENGTH_LONG).show() }
    override fun onResume() {
        super.onResume()
        resumed = true
        // Opening the app asks for a face or fingerprint before showing what the PCs sent.
        askedUnlock = DecisionState.lockedLinks().isNotEmpty()
        unlock()
    }
    override fun onPause() { resumed = false; super.onPause() }

    private val voiceDown = VoiceDownKey()
    private val volume = VolumeNav(
        up = { runVolumeAction(VolumeNav.UP, held = false) },
        down = { runVolumeAction(VolumeNav.DOWN, held = false) },
        confirm = { runVolumeAction(VolumeNav.DOWN, held = true) },
        back = { runVolumeAction(VolumeNav.UP, held = true) })

    private fun runVolumeAction(key: Int, held: Boolean) {
        val action = ScreenVolumeKeys.action(key, held, paneLayout?.spacesOpen)
        when (action) {
            ScreenVolumeKeys.Action.SPACES -> send(SIDEBAR_KEY)
            ScreenVolumeKeys.Action.PREVIOUS -> send(PREVIOUS_SPACE_KEY)
            ScreenVolumeKeys.Action.NEXT -> send(NEXT_SPACE_KEY)
            ScreenVolumeKeys.Action.VOLUME_UP -> getSystemService(android.media.AudioManager::class.java)
                .adjustSuggestedStreamVolume(android.media.AudioManager.ADJUST_RAISE,
                    android.media.AudioManager.USE_DEFAULT_STREAM_TYPE, android.media.AudioManager.FLAG_SHOW_UI)
            ScreenVolumeKeys.Action.DOWN -> when (voiceDown.press(voice.recording, transcribing)) {
                VoiceDownKey.Action.STOP_RECORDING -> toggleVoice()
                VoiceDownKey.Action.ENTER -> send(byteArrayOf(13))
                VoiceDownKey.Action.NOTHING -> {}
            }
            ScreenVolumeKeys.Action.VOICE -> toggleVoice()
            ScreenVolumeKeys.Action.DECISIONS -> if (voice.recording) toggleVoice() else openPanel("list")
            ScreenVolumeKeys.Action.NOTHING -> {}
        }
    }
    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        // A physical Ctrl+Tab is for the PC even if the local text input has focus.
        if (screenId >= 0 && event.keyCode == KeyEvent.KEYCODE_TAB && event.isCtrlPressed) {
            if (event.action == KeyEvent.ACTION_DOWN) {
                KeyBytes.code(event.keyCode, KeyBytes.fromMetaState(event.metaState), false)?.let { send(it) }
            }
            return true
        }
        return super.dispatchKeyEvent(event)
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean {
        if (volume.keyDown(keyCode, event.repeatCount == 0)) { event.startTracking(); return true }
        return super.onKeyDown(keyCode, event)
    }
    override fun onKeyLongPress(keyCode: Int, event: KeyEvent): Boolean = volume.keyLongPress(keyCode) || super.onKeyLongPress(keyCode, event)
    override fun onKeyUp(keyCode: Int, event: KeyEvent): Boolean = volume.keyUp(keyCode) || super.onKeyUp(keyCode, event)

    /** A key: the main label in the middle, and its swipe-up / long-press alternative small in the top-right corner. */
    private fun keyView(key: ExtraKey, dp: Float): TextView = object : TextView(this) {
        private val corner = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG).apply { color = DARK_GREEN; textSize = 9f * resources.displayMetrics.scaledDensity; textAlign = android.graphics.Paint.Align.RIGHT }
        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            key.popupLabel?.let { canvas.drawText(it, width - 3 * dp, corner.textSize + 1 * dp, corner) }
        }
    }.apply {
        text = key.label; isSingleLine = true
        gravity = Gravity.CENTER; setTextColor(GREEN); textSize = 15f
        background = keyBackground(false, dp)
        if (key.main is ScreenKey.Modifier) modifierViews[key.main.bit] = this
        if (key.label == "🎤") micView = this
        // Long press shows a bubble above the key with what the swipe up would type; sliding up while holding types it.
        // Letting go without sliding up types nothing. A quick swipe up types it at once, as before.
        // 1回のタッチで打つのは1回だけ。上へはじいて代わりのキー（exit など）を打った後は、指が動いても離しても打たない。
        val swipe = KeySwipe(key.popup != null, 24 * dp); var bubble: android.widget.PopupWindow? = null
        fun hideBubble() { bubble?.dismiss(); bubble = null }
        fun markBubble() {
            (bubble?.contentView as? TextView)?.apply { setTextColor(if (swipe.up) Color.BLACK else GREEN); background = keyBackground(swipe.up, dp) }
        }
        val longPress = Runnable {
            if (key.popupLabel == null || bubble != null) return@Runnable
            val label = TextView(this@ScreenActivity).apply {
                text = "↑ ${key.popupLabel}"; textSize = 18f; gravity = Gravity.CENTER
                setPadding((14 * dp).toInt(), (8 * dp).toInt(), (14 * dp).toInt(), (8 * dp).toInt())
            }
            bubble = android.widget.PopupWindow(label, -2, -2, false).apply { isClippingEnabled = false }
            label.measure(0, 0)
            val at = IntArray(2); this.getLocationInWindow(at)
            bubble?.showAtLocation(this, Gravity.NO_GRAVITY, at[0] + (width - label.measuredWidth) / 2, at[1] - label.measuredHeight - (6 * dp).toInt())
            markBubble()
        }
        // 長押しの別の動きが無い文字・キーは、押している間くり返す（BKSP を押し続けると消え続ける）。
        if (KeyRepeat.repeats(key)) {
            val again = object : Runnable { override fun run() { press(key.main); postDelayed(this, KeyRepeat.INTERVAL_MS) } }
            setOnTouchListener { v, event ->
                when (event.actionMasked) {
                    MotionEvent.ACTION_DOWN -> { v.isPressed = true; press(key.main); v.postDelayed(again, KeyRepeat.DELAY_MS) }
                    MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> { v.removeCallbacks(again); v.isPressed = false }
                }
                true
            }
            return@apply
        }
        setOnTouchListener { v, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> { swipe.down(event.y); v.postDelayed(longPress, 350); v.isPressed = true }
                MotionEvent.ACTION_MOVE -> {
                    val (changed, now) = swipe.move(event.y, bubble != null)
                    if (changed) markBubble()
                    // A quick swipe up without waiting for the bubble types the alternative right away, once.
                    if (now != null) { v.removeCallbacks(longPress); v.isPressed = false; press(key.popup!!) }
                }
                MotionEvent.ACTION_UP -> {
                    v.removeCallbacks(longPress); v.isPressed = false
                    val shown = bubble != null
                    hideBubble()
                    when (swipe.release(shown)) {
                        KeySwipe.Press.ALTERNATIVE -> press(key.popup!!)
                        KeySwipe.Press.MAIN -> press(key.main)
                        null -> {}
                    }
                }
                MotionEvent.ACTION_CANCEL -> { swipe.cancel(); v.removeCallbacks(longPress); v.isPressed = false; hideBubble() }
            }
            true
        }
    }

    /** One input line, as in Termux: Enter sends what was typed (without Enter); Enter on an empty line sends Enter.
     *  The phone's own keyboard works here, Japanese conversion included. */
    private fun inputLine(dp: Float): android.widget.EditText = android.widget.EditText(this).apply {
        hint = "ここに打って Enter で送る（空で Enter は改行を送る）"; setHintTextColor(DARK_GREEN); setTextColor(GREEN); textSize = 16f
        isSingleLine = true; imeOptions = EditorInfo.IME_ACTION_SEND or EditorInfo.IME_FLAG_NO_FULLSCREEN
        inputType = InputType.TYPE_CLASS_TEXT
        setPadding((10 * dp).toInt(), (8 * dp).toInt(), (10 * dp).toInt(), (8 * dp).toInt())
        background = android.graphics.drawable.GradientDrawable().apply { setColor(Color.BLACK); setStroke((1.5f * dp).toInt(), DARK_GREEN); cornerRadius = 6 * dp }
        fun submit() {
            val typed = text.toString()
            if (typed.isEmpty()) {
                val enter = KeyBytes.code(KeyEvent.KEYCODE_ENTER, mods, false) ?: return
                if (send(enter, userInitiated = true) && mods != 0) takeMods()
            } else {
                if (sendKeyBytes(typed.toByteArray(Charsets.UTF_8), userInitiated = true)) setText("")
            }
        }
        setOnEditorActionListener { _, action, event ->
            if (action == EditorInfo.IME_ACTION_SEND || action == EditorInfo.IME_ACTION_DONE || event?.keyCode == KeyEvent.KEYCODE_ENTER) {
                if (event == null || event.action == KeyEvent.ACTION_DOWN) submit()
                true
            } else false
        }
        // With ⌘ / CTRL / ALT / ⇧ waiting, the next letter is a shortcut (⌘J, ^C…): send it at once with the
        // modifier and keep it out of the line.
        addTextChangedListener(object : android.text.TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) {}
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) {
                if (mods == 0 || s == null || count <= 0 || before != 0) return
                val added = s.subSequence(start, start + count).toString()
                if (added.codePointCount(0, added.length) != 1 || added[0].code < 0x20) return
                post {
                    val e = editableText
                    if (start + count <= e.length && e.subSequence(start, start + count).toString() == added) e.delete(start, start + count)
                }
                send(KeyBytes.text(added, takeMods()))
            }
            override fun afterTextChanged(s: android.text.Editable?) {}
        })
        input = this
    }

    private fun keyBackground(active: Boolean, dp: Float) = android.graphics.drawable.GradientDrawable().apply {
        setColor(if (active) GREEN else Color.BLACK); setStroke((1.2f * dp).toInt(), DARK_GREEN); cornerRadius = 5 * dp
    }

    private fun press(key: ScreenKey) {
        when (key) {
            is ScreenKey.Modifier -> { mods = mods xor key.bit; markModifiers() }
            is ScreenKey.Text -> sendKeyBytes(KeyBytes.text(key.text, takeMods()))
            is ScreenKey.Code -> KeyBytes.code(key.keyCode, takeMods() or key.modifiers, false)?.let { send(it) }
            is ScreenKey.Bytes -> { takeMods(); send(key.bytes) }
            is ScreenKey.Action -> key.run()
        }
    }

    private fun takeMods(): Int { val taken = mods; if (taken != 0) { mods = 0; markModifiers() }; return taken }

    private fun markModifiers() {
        val dp = resources.displayMetrics.density
        for ((bit, v) in modifierViews) { val on = mods and bit != 0; v.background = keyBackground(on, dp); v.setTextColor(if (on) Color.BLACK else GREEN) }
    }

    /** Bytes typed on the soft keyboard: one printable character takes the waiting modifiers. */
    /** "Saved on the PC" as a phone notification, so the status line does not keep saying it. */
    private fun notifySaved(path: String) {
        val manager = getSystemService(android.app.NotificationManager::class.java)
        manager.createNotificationChannel(android.app.NotificationChannel("files", "PC に送ったファイル", android.app.NotificationManager.IMPORTANCE_DEFAULT))
        manager.notify(path.hashCode(), android.app.Notification.Builder(this, "files").setSmallIcon(kazuph.ikesu.R.drawable.ic_notification)
            .setContentTitle("${target()?.name ?: "PC"} に保存しました").setContentText(path)
            .setStyle(android.app.Notification.BigTextStyle().bigText(path)).setColor(GREEN)
            .setVisibility(android.app.Notification.VISIBILITY_PRIVATE).setAutoCancel(true).build())
    }

    private fun sendKeyBytes(bytes: ByteArray, userInitiated: Boolean = false): Boolean {
        val text = String(bytes, Charsets.UTF_8)
        val withMod = mods != 0 && text.codePointCount(0, text.length) == 1 && text[0].code >= 0x20
        val payload = if (withMod) KeyBytes.text(text, mods) else bytes
        val sent = send(payload, userInitiated = userInitiated)
        if (sent && withMod) takeMods()
        return sent
    }

    /** Closing from here is not the person cancelling: drop the dismiss listener first, because Android runs it later. */
    private fun closeNative() { native?.setOnDismissListener(null); native?.dismiss(); native = null; nativeShown = null }

    /** Moves ikesu's selection one row toward the row being chosen, or chooses it. False when the signal is not for it. */
    private fun advanceChoice(signal: JSONObject): Boolean {
        val choice = choosing ?: return false
        if (signal.optString("kind") != "menu" || signal.optString("title") != choice.title) return false
        val raw = signal.optJSONArray("items") ?: return false
        val items = (0 until raw.length()).map { raw.optJSONObject(it) ?: JSONObject() }
        val target = items.indexOfFirst { !it.optBoolean("separator") && it.optString("label") == choice.label && it.optString("detail") == choice.detail }
        val keys = MenuKeys.step(items.map { it.optBoolean("separator") to it.optBoolean("disabled") }, signal.optInt("sel", -1), target) ?: return false
        if (keys.size == 1 && keys[0].toInt() == 13) { choosing = null; view.removeCallbacks(choiceTimeout) }
        else { view.removeCallbacks(choiceTimeout); view.postDelayed(choiceTimeout, 3000) }
        send(keys)
        return true
    }

    /** One open ikesu menu or dialog at a time. Choosing sends the same keys a keyboard would (↑/↓ Enter, Esc). */
    private fun showNative(signal: JSONObject) {
        val text = signal.toString()
        if (text == nativeShown) return
        val kind = signal.optString("kind")
        if (kind == "menu") lastMenu = signal
        if (advanceChoice(signal)) return
        if (choosing != null) { choosing = null; view.removeCallbacks(choiceTimeout) }
        answeredInput?.let { (title, typed) ->
            if (kind == "dialog" && signal.optString("title") == title && signal.optString("input") != typed) return
            answeredInput = null
        }
        closeNative()
        val dp = resources.displayMetrics.density
        when (signal.optString("kind")) {
            "menu" -> {
                val raw = signal.optJSONArray("items") ?: org.json.JSONArray()
                val items = (0 until raw.length()).map { raw.optJSONObject(it) ?: JSONObject() }
                val flags = items.map { it.optBoolean("separator") to it.optBoolean("disabled") }
                val sel = signal.optInt("sel", -1)
                val list = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
                val rows = mutableListOf<Pair<Int, View>>()
                items.forEachIndexed { index, item ->
                    if (item.optBoolean("separator")) {
                        list.addView(View(this).apply { setBackgroundColor(DARK_GREEN) }, LinearLayout.LayoutParams(-1, (1 * dp).toInt()).apply { setMargins(0, (6 * dp).toInt(), 0, (6 * dp).toInt()) })
                        return@forEachIndexed
                    }
                    val disabled = item.optBoolean("disabled")
                    val row = TextView(this).apply {
                        val extra = listOf(item.optString("detail"), item.optString("status")).filter { it.isNotEmpty() }.joinToString("  ")
                        this.text = if (extra.isEmpty()) item.optString("label") else "${item.optString("label")}\n$extra"
                        textSize = 20f; setTextColor(if (disabled) DARK_GREEN else GREEN)
                        minHeight = (56 * dp).toInt(); gravity = Gravity.CENTER_VERTICAL
                        setPadding((16 * dp).toInt(), (8 * dp).toInt(), (16 * dp).toInt(), (8 * dp).toInt())
                        background = keyBackground(index == sel, dp).also { if (index == sel) setTextColor(Color.BLACK) }
                        if (!disabled) setOnClickListener {
                            choosing = Choice(signal.optString("title"), item.optString("label"), item.optString("detail"))
                            closeNative()
                            if (!advanceChoice(signal)) choosing = null
                        }
                    }
                    list.addView(row, LinearLayout.LayoutParams(-1, -2).apply { setMargins(0, (3 * dp).toInt(), 0, (3 * dp).toInt()) })
                    rows += index to row
                }
                val body = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding((16 * dp).toInt(), (8 * dp).toInt(), (16 * dp).toInt(), 0) }
                if (signal.optBoolean("filterable")) {
                    // Narrow the list here; choosing still moves ikesu's own selection, so its filter stays untouched.
                    body.addView(android.widget.EditText(this).apply {
                        hint = "絞り込み"; setTextColor(GREEN); setHintTextColor(DARK_GREEN); textSize = 18f; isSingleLine = true
                        addTextChangedListener(object : android.text.TextWatcher {
                            override fun beforeTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) {}
                            override fun onTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) {
                                val q = s?.toString()?.lowercase().orEmpty()
                                rows.forEach { (i, v) -> v.visibility = if (q.isEmpty() || items[i].optString("label").lowercase().contains(q) || items[i].optString("detail").lowercase().contains(q)) View.VISIBLE else View.GONE }
                            }
                            override fun afterTextChanged(s: android.text.Editable?) {}
                        })
                    })
                }
                body.addView(android.widget.ScrollView(this).apply { addView(list) })
                native = AlertDialog.Builder(this).setTitle(signal.optString("title").ifEmpty { "メニュー" }).setView(body)
                    .setNegativeButton("閉じる", null)
                    .setOnDismissListener { nativeShown = null; send(byteArrayOf(27)) }.show().apply { setCanceledOnTouchOutside(true) }
            }
            "dialog" -> {
                val lines = signal.optJSONArray("lines")
                val message = (listOf(signal.optString("detail")) + (0 until (lines?.length() ?: 0)).map { lines!!.optString(it) }).filter { it.isNotEmpty() }.joinToString("\n")
                val field = if (signal.isNull("input") || !signal.has("input")) null else android.widget.EditText(this).apply {
                    setText(signal.optString("input")); setSelection(text.length); textSize = 18f; setTextColor(GREEN); isSingleLine = true
                }
                var answered = false
                // A progress box (no_buttons) takes no input: no buttons, no dismiss, no Esc.
                val noButtons = signal.optBoolean("no_buttons")
                val builder = AlertDialog.Builder(this).setTitle(signal.optString("title")).setMessage(message.ifEmpty { null })
                if (!noButtons) builder.setPositiveButton(signal.optString("confirm").ifEmpty { "OK" }) { _, _ ->
                        answered = true
                        // An input dialog: clear ikesu's field (Ctrl+U), type the edited text, then Enter.
                        if (field != null) {
                            val typed = field.text.toString().replace(Regex("[\\r\\n]"), " ")
                            answeredInput = signal.optString("title") to typed
                            send(byteArrayOf(21) + typed.toByteArray(Charsets.UTF_8) + byteArrayOf(13))
                        } else send(byteArrayOf(13))
                    }
                if (!signal.optBoolean("continue_only") && !noButtons) builder.setNegativeButton(signal.optString("cancel").ifEmpty { "やめる" }) { _, _ -> answered = true; send(byteArrayOf(27)) }
                field?.let { builder.setView(it) }
                builder.setCancelable(!noButtons)
                native = builder.setOnDismissListener { nativeShown = null; if (!answered && !noButtons) send(byteArrayOf(27)) }.show().apply { setCanceledOnTouchOutside(!signal.optBoolean("continue_only") && !noButtons) }
            }
            else -> return
        }
        nativeShown = text
    }

    private fun longPressMenu(col: Int, row: Int) {
        val content = view.screenSnapshot(preserveRowIndex = paneLayout != null)?.let { TerminalPress.read(it, col, row, paneLayout) }
        showTerminalLongPressMenu(this, content, listOf(
            "ダブルクリック" to { send(KeyBytes.click(col, row) + KeyBytes.click(col, row)) },
            "クリック（1回）" to { send(KeyBytes.click(col, row)) },
            "右クリック" to { send(KeyBytes.click(col, row, 2)) },
            "貼り付け" to { pasteClipboard() },
            "写真を送る（カメラロール）" to { pickPhoto() },
            "ファイルを送る（ファイラー）" to { pickDocument() },
            "キーボードを出す" to { input?.let { it.requestFocus(); (getSystemService(INPUT_METHOD_SERVICE) as InputMethodManager).showSoftInput(it, 0) } },
        ), onOpenMedia = { link ->
            val srcId = target()?.id
            if (srcId == null) Toast.makeText(this, "接続先の PC が見つかりません", Toast.LENGTH_SHORT).show()
            else mediaOpener.openLocalPath(srcId, link.normalizedPath, link.displayName)
        })
    }

    private fun pasteClipboard() {
        val text = (getSystemService(CLIPBOARD_SERVICE) as ClipboardManager).primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this)?.toString()
        if (text.isNullOrEmpty()) { Toast.makeText(this, "クリップボードが空です", Toast.LENGTH_SHORT).show(); return }
        val bytes = KeyBytes.paste(text)
        var start = 0
        while (start < bytes.size) { val end = minOf(bytes.size, start + INPUT_PIECE); send(bytes.copyOfRange(start, end)); start = end }
    }

    // ---- 画像・ファイル: PC に保存され、そのパスが画面に打たれる（PROTOCOL 4） ----
    /** 📎: choose between the camera roll and the file picker each time. */
    private fun pickFile() {
        AlertDialog.Builder(this).setItems(arrayOf("写真（カメラロール）", "ファイル（ファイラー）")) { _, which -> if (which == 0) pickPhoto() else pickDocument() }.show()
    }

    /** Straight to the photos: the system photo picker (no storage permission needed). */
    private fun pickPhoto() {
        val picker = Intent(android.provider.MediaStore.ACTION_PICK_IMAGES).setType("*/*")
            .putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("image/*", "video/*"))
        // Android 12 without the photo picker: the regular image chooser.
        val fallback = Intent(Intent.ACTION_GET_CONTENT).addCategory(Intent.CATEGORY_OPENABLE).setType("image/*")
        picking = true
        startActivityForResult(if (picker.resolveActivity(packageManager) != null) picker else fallback, PICK_FILE)
    }

    private fun pickDocument() {
        picking = true
        startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*"), PICK_FILE)
    }

    @Deprecated("Activity result API is not used in this app")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == PICK_FILE) picking = false
        if (requestCode != PICK_FILE || resultCode != RESULT_OK) return
        val uri = data?.data ?: return
        sendFile(uri)
    }

    private fun sendFile(uri: Uri) {
        val name = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null } ?: "file"
        status.text = "「$name」を送っています…"
        Thread {
            val result = runCatching {
                contentResolver.openInputStream(uri)!!.use { input ->
                    val bytes = input.readNBytes(MAX_FILE_BYTES + 1)
                    require(bytes.size <= MAX_FILE_BYTES) { "20 MB までのファイルを選んでください" }
                    // Encode here, off the screen's thread.
                    Base64.encodeToString(bytes, Base64.NO_WRAP)
                }
            }
            runOnUiThread {
                result.onSuccess { data ->
                    // Choosing the file sent the app to the background, which closed the screen; it is reopening now.
                    if (screenId < 0) { pendingFile = name to data; status.text = "画面が開いたら「$name」を送ります…" }
                    else sendFileNow(name, data)
                }.onFailure { error -> status.text = error.message ?: "ファイルを読めませんでした" }
            }
        }.start()
    }

    private fun sendFileNow(name: String, data: String) {
        val target = target() ?: return
        target.send(JSONObject().put("type", "screen_file").put("screen", screenId).put("beat", target.beat).put("name", name).put("data", data))
        status.text = "「$name」を送っています…"
    }

    // ---- 音声: 話した内容を文字にして、画面に打つ（Enter は押さない） ----
    private fun toggleVoice() {
        if (transcribing) return
        if (voice.recording) {
            val audio = voice.stop() ?: run { Toast.makeText(this, "録音できませんでした", Toast.LENGTH_LONG).show(); markMic(); return }
            transcribing = true; markMic(); status.text = "文字にしています…"
            val settings = SpeechSettings(this)
            Thread {
                val result = runCatching { Transcriber.transcribe(settings, audio) }
                audio.delete()
                runOnUiThread {
                    transcribing = false; markMic()
                    result.onSuccess { text ->
                        if (text.isEmpty()) { voiceDown.textDone(false); status.text = "声を聞き取れませんでした" }
                        // Line breaks would press Enter and control characters would act as keys: type plain text only.
                        else {
                            val cleaned = text.replace(Regex("[\\r\\n\\t]+"), " ").replace(Regex("\\p{Cntrl}"), "")
                            if (send(cleaned.toByteArray(Charsets.UTF_8), userInitiated = true)) {
                                // 文字にしている間に音量の下を押していたら、打ち終えてから Enter を1回押す。
                                // 文字と同時に届くと貼り付けとして読まれることがあるので、少し間をあけて押す。
                                if (voiceDown.textDone(true)) status.postDelayed({ send(byteArrayOf(13)) }, 200)
                                setStatusText(target()?.name ?: "PC")
                            } else {
                                voiceDown.textDone(false)
                                input?.let { field ->
                                    val combined = (field.text?.toString() ?: "") + cleaned
                                    field.setText(combined)
                                    field.setSelection(combined.length)
                                }
                            }
                        }
                    }.onFailure { error -> voiceDown.textDone(false); status.text = error.message ?: "文字起こしに失敗しました" }
                }
            }.start()
            return
        }
        if (SpeechSettings.endpoint(SpeechSettings(this).url).isFailure) { Toast.makeText(this, "接続設定で、音声の文字起こしの接続先を入れてください", Toast.LENGTH_LONG).show(); return }
        if (checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) != android.content.pm.PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(android.Manifest.permission.RECORD_AUDIO), 3); return
        }
        try { voice.start(); status.text = "録音中…" } catch (error: Exception) { Toast.makeText(this, "録音を始められませんでした: ${error.message}", Toast.LENGTH_LONG).show() }
        markMic()
    }

    private var micPulse: android.animation.ObjectAnimator? = null
    /** The 🎤 key itself shows the microphone: red and blinking while recording, yellow while turning it into text. */
    private fun markMic() {
        val mic = micView ?: return
        val dp = resources.displayMetrics.density
        micPulse?.cancel(); micPulse = null; mic.alpha = 1f
        when {
            voice.recording -> {
                mic.background = android.graphics.drawable.GradientDrawable().apply { setColor(RED); cornerRadius = 6 * dp }
                micPulse = android.animation.ObjectAnimator.ofFloat(mic, "alpha", 1f, 0.35f).apply {
                    duration = 600; repeatMode = android.animation.ValueAnimator.REVERSE; repeatCount = android.animation.ValueAnimator.INFINITE; start()
                }
            }
            transcribing -> mic.background = android.graphics.drawable.GradientDrawable().apply { setColor(0xFFFFCC33.toInt()); cornerRadius = 6 * dp }
            else -> mic.background = keyBackground(false, dp)
        }
    }

    override fun onStart() {
        super.onStart()
        DecisionState.enterForeground()
        registerReceiver(changes, android.content.IntentFilter(DecisionService.CHANGED), RECEIVER_NOT_EXPORTED)
        markBell()
        ScreenBus.listener = { from, message ->
            when (screenRoute(from, message.optString("type"), source, openingFrom)) {
                ScreenRoute.HANDLE -> handle(message)
                ScreenRoute.CLOSE_STRAY, ScreenRoute.RELEASE -> stray(from, message)
                ScreenRoute.IGNORE -> {}
            }
        }
        // Coming back after the unlock ended: do not keep showing the old screen.
        if (screenId < 0) { opening = false; openingFrom = null; wanted = null }
        started = true
        if (target()?.operable != true && !hasRenderedScreen) { dropScreen(); view.clear() }
        refresh()
    }

    override fun onDestroy() {
        mediaOpener.dismissAll()
        if (::view.isInitialized) view.destroy()
        running = false
        super.onDestroy()
    }

    // Leaving the screen closes it on the PC (PROTOCOL 4). Coming back opens a new one.
    override fun onStop() {
        // Choosing a photo or file is part of using this screen: closing it would start a new ikesu client on return,
        // which shows its first space instead of the one being used.
        runCatching { unregisterReceiver(changes) }
        if (picking) {
            DecisionState.leaveForeground {}
            super.onStop()
            return
        }
        started = false
        hasRenderedScreen = false
        ScreenBus.listener = null
        dropScreen()
        view.clear()
        if (voice.recording) { voice.cancel(); markMic() }
        DecisionState.leaveForeground {
            startService(Intent(this, DecisionService::class.java).setAction(DecisionService.BACKGROUND_LOCK))
        }
        super.onStop()
    }

    /** The answer to a screen_open from a PC that is no longer shown here. An opened screen is closed so it does not
     *  stay open on that PC; then the shown PC gets its own screen_open. */
    private fun stray(from: String, message: JSONObject) {
        if (message.optString("type") == "screen_opened") {
            DecisionState.sources[from]?.send(JSONObject().put("type", "screen_close").put("screen", message.optInt("screen")))
        }
        if (from == openingFrom) { opening = false; openingFrom = null; refresh() }
    }

    private fun open(cols: Int, rows: Int) {
        val target = target()
        if (target == null || !target.operable) { status.text = "顔・指紋で開いてから、画面を開いてください"; return }
        if (opening) return
        opening = target.send(JSONObject().put("type", "screen_open").put("cols", cols).put("rows", rows))
        openingFrom = if (opening) target.id else null
    }

    private fun sizeChanged(cols: Int, rows: Int) {
        if (screenId >= 0) target()?.send(JSONObject().put("type", "screen_resize").put("screen", screenId).put("cols", cols).put("rows", rows))
        else if (opening) wanted = cols to rows
        else if (shouldOpenOnSize(started, ScreenBus.listener != null, screenId, opening)) open(cols, rows)
    }

    private fun handle(message: JSONObject) {
        when (message.optString("type")) {
            "screen_opened" -> {
                if (!opening) return
                opening = false; openingFrom = null; screenId = message.optInt("screen")
                supportsScreenReply = message.optBoolean("terminal_reply", false)
                scanner = NativeUiScanner(); lastMenu = null; paneLayout = null
                setStatusText(target()?.name ?: "PC")
                updateInputHint()
                // The size changed while opening (the keyboard, for example): send the latest one.
                wanted?.let { (c, r) -> if (c != message.optInt("cols") || r != message.optInt("rows")) sizeChanged(c, r) }
                wanted = null
                pendingFile?.let { (name, data) -> pendingFile = null; sendFileNow(name, data) }
            }
            "screen_data" -> if (message.optInt("screen") == screenId) {
                hasRenderedScreen = true
                val bytes = Base64.decode(message.optString("data"), Base64.NO_WRAP)
                val result = scanner.scan(bytes)
                view.feed(result.screen)
                result.signals.forEach {
                    if (it.optString("kind") == "panes") paneLayout = TerminalPaneLayout.decode(it)
                    else showNative(it)
                }
            }
            "screen_closed" -> if (message.optInt("screen") == screenId) { hasRenderedScreen = false; screenId = -1; supportsScreenReply = false; paneLayout = null; view.clear(); Toast.makeText(this, "PC 側で画面が閉じました", Toast.LENGTH_LONG).show(); refresh() }
            "screen_file_saved" -> { setStatusText(target()?.name ?: "PC"); notifySaved(message.optString("path")) }
            "connection_lost" -> {
                if (isFinishing) return
                closeNative(); choosing = null; answeredInput = null; view.removeCallbacks(choiceTimeout)
                screenId = -1; supportsScreenReply = false; opening = false; openingFrom = null; wanted = null
                askedUnlock = false
                refresh()
            }
            "operate_expired" -> { if (isFinishing) return; askedUnlock = false; hasRenderedScreen = false; screenId = -1; dropScreen(); view.clear(); Toast.makeText(this, "接続が切れたか、顔・指紋で開いた時間が切れました", Toast.LENGTH_LONG).show(); refresh() }
            "error" -> { opening = false; openingFrom = null; status.text = "PC 側: ${message.optString("message")}" }
        }
    }

    private fun send(bytes: ByteArray, userInitiated: Boolean = false): Boolean {
        if (bytes.isEmpty()) return false
        val target = target()
        val block = screenSendBlock(target?.connected == true, target?.operable == true, screenId)
        if (block != ScreenSendBlock.NONE) {
            if (userInitiated) {
                when (block) {
                    ScreenSendBlock.DISCONNECTED -> Toast.makeText(this, "回線が切れています。再接続後に送り直してください", Toast.LENGTH_SHORT).show()
                    ScreenSendBlock.LOCKED -> {
                        Toast.makeText(this, "閲覧のみです。顔・指紋で操作再開してから送ってください", Toast.LENGTH_SHORT).show()
                        if (resumed && target?.link?.ready == true) unlock()
                    }
                    ScreenSendBlock.SCREEN_NOT_OPEN -> {
                        Toast.makeText(this, "画面を再接続中です。少し待って送り直してください", Toast.LENGTH_SHORT).show()
                        refresh()
                    }
                    ScreenSendBlock.NONE -> {}
                }
            }
            return false
        }
        val sent = target!!.send(JSONObject().put("type", "screen_input").put("screen", screenId).put("beat", target.beat)
            .put("data", Base64.encodeToString(bytes, Base64.NO_WRAP)))
        if (!sent && userInitiated) Toast.makeText(this, "送信できませんでした。接続を確認して送り直してください", Toast.LENGTH_SHORT).show()
        return sent
    }

    private fun sendTerminalReply(bytes: ByteArray) {
        if (bytes.isEmpty()) return
        val msgType = terminalReplyMessageType(supportsScreenReply) ?: return
        val target = target() ?: return
        if (screenSendBlock(target.connected, target.operable, screenId) != ScreenSendBlock.NONE) return
        target.send(JSONObject().put("type", msgType).put("screen", screenId).put("beat", target.beat)
            .put("data", Base64.encodeToString(bytes, Base64.NO_WRAP)))
    }
}

/** Draws a libghostty-vt terminal fed with bytes from the PC (including Kitty Graphics Koi), and turns touches and the soft keyboard into input. */
class TerminalCanvas(
    context: Context,
    textSp: Float,
    private val keys: (ByteArray) -> Unit,
    private val onTerminalReply: (ByteArray) -> Unit,
    private val onTap: (col: Int, row: Int) -> Unit,
    private val onLongPress: (col: Int, row: Int) -> Unit,
    private val onWheel: (col: Int, row: Int, up: Boolean, notches: Int) -> Unit,
    private val onTextSize: (Float) -> Unit,
) : FrameLayout(context) {
    private var sp = textSp.coerceIn(MIN_SP, MAX_SP)
    private var session: GhosttyTerminalSession? = null
    private val ghosttyView = GhosttyTerminalView(context).apply {
        setBackgroundColor(Color.BLACK)
        isFocusable = false
        isFocusableInTouchMode = false
        showImeOnTap = false
        urlDetectionEnabled = false
        typeface = Typeface.MONOSPACE
        fontSizeRangeSp = MIN_SP..MAX_SP
        fontSizeSp = sp
    }
    var cols = 0; private set
    var rows = 0; private set
    private var lastCellW = 0
    private var lastCellH = 0
    var onSize: ((Int, Int) -> Unit)? = null

    companion object { const val MIN_SP = 7f; const val MAX_SP = 28f }

    private fun postMain(block: () -> Unit) {
        if (android.os.Looper.myLooper() == android.os.Looper.getMainLooper()) block() else post(block)
    }

    private fun attachFreshSession() {
        val old = session
        val fresh = GhosttyTerminalSession(
            context,
            GhosttyTerminalSession.Options(
                columns = maxOf(cols, 20),
                rows = maxOf(rows, 10),
                maxScrollbackLines = 2000,
                reportedVersion = "ghostty 1.3.1",
                terminfoName = "xterm-ghostty",
                defaultCursorStyle = GhosttyCursorStyle.BLOCK,
                defaultCursorBlink = false,
            ),
        ).apply {
            systemClipboardWriteEnabled = false
            transport = object : GhosttyTerminalSession.Transport {
                override fun sendInput(data: ByteArray) {
                    val filtered = TerminalReplyFilter.filter(data)
                    if (filtered.isNotEmpty()) postMain { onTerminalReply(filtered) }
                }

                override fun sendResize(columns: Int, rows: Int, widthPixels: Int, heightPixels: Int) {
                    val newCols = columns.coerceIn(20, 300)
                    val newRows = rows.coerceIn(10, 200)
                    val size = ghosttyView.cellSize
                    val cellW = if (columns > 0) (widthPixels / columns).coerceAtLeast(1) else size.widthPx.toInt().coerceAtLeast(1)
                    val cellH = if (rows > 0) (heightPixels / rows).coerceAtLeast(1) else size.heightPx.coerceAtLeast(1)
                    postMain {
                        val gridChanged = newCols != this@TerminalCanvas.cols || newRows != this@TerminalCanvas.rows
                        val cellChanged = cellW != lastCellW || cellH != lastCellH
                        this@TerminalCanvas.cols = newCols
                        this@TerminalCanvas.rows = newRows
                        lastCellW = cellW
                        lastCellH = cellH
                        if (gridChanged) {
                            onSize?.invoke(this@TerminalCanvas.cols, this@TerminalCanvas.rows)
                        } else if (cellChanged) {
                            onTerminalReply("\u001b[6;${cellH};${cellW}t".toByteArray(Charsets.US_ASCII))
                        }
                    }
                }

                override fun close() {}
            }
        }
        session = fresh
        ghosttyView.session = fresh
        old?.close()
    }

    // One tap is one click, as with a mouse (a tap on the space already shown opens its menu, so a tap must not
    // be two clicks). Two quick taps are a double-click: a second tap rarely lands on the same cell on a phone,
    // so its click goes to the first tap's cell.
    private var tapped: Pair<Int, Int>? = null
    private val gestures = GestureDetector(context, object : GestureDetector.SimpleOnGestureListener() {
        override fun onDown(e: MotionEvent) = true
        override fun onSingleTapUp(e: MotionEvent): Boolean { tapped = cell(e); tapped?.let { (c, r) -> onTap(c, r) }; return true }
        override fun onDoubleTapEvent(e: MotionEvent): Boolean {
            if (e.actionMasked == MotionEvent.ACTION_UP) (tapped ?: cell(e))?.let { (c, r) -> onTap(c, r) }
            return true
        }
        override fun onLongPress(e: MotionEvent) { cell(e)?.let { (c, r) -> onLongPress(c, r) } }
        // Dragging up and down scrolls, as in Termux: the finger moving down shows older lines. ikesu scrolls
        // MouseScrollLines (3) lines per wheel notch, so one notch per three rows keeps the text under the finger.
        override fun onScroll(e1: MotionEvent?, e2: MotionEvent, dx: Float, dy: Float): Boolean {
            flinger.forceFinished(true)
            wheelAt = cell(e1 ?: e2)
            drag(-dy)
            return true
        }
        override fun onFling(e1: MotionEvent?, e2: MotionEvent, vx: Float, vy: Float): Boolean {
            wheelAt = cell(e1 ?: e2)
            flinger.fling(0, 0, 0, vy.toInt(), 0, 0, -1_000_000, 1_000_000)
            flungY = 0
            postOnAnimation(flingStep)
            return true
        }
    })
    private var wheelAt: Pair<Int, Int>? = null
    private var dragged = 0f
    private val flinger = android.widget.OverScroller(context)
    private var flungY = 0
    private val flingStep = object : Runnable {
        override fun run() {
            if (!flinger.computeScrollOffset()) return
            drag((flinger.currY - flungY).toFloat()); flungY = flinger.currY
            postOnAnimation(this)
        }
    }

    /** [dy] pixels of finger movement (positive = down) turned into whole wheel notches. */
    private fun drag(dy: Float) {
        val (c, r) = wheelAt ?: return
        val notch = ghosttyView.cellSize.heightPx * 3f
        dragged += dy
        val notches = (dragged / notch).toInt()
        if (notches == 0) return
        dragged -= notches * notch
        // One message per touch event, however many notches it moved.
        onWheel(c, r, notches > 0, kotlin.math.abs(notches))
    }
    // Pinch in and out changes the text size; the column and row count follow on release.
    private var pinch = 1f
    private var pinchX = 0f
    private var pinchY = 0f
    private val scaler = ScaleGestureDetector(context, object : ScaleGestureDetector.SimpleOnScaleGestureListener() {
        override fun onScaleBegin(detector: ScaleGestureDetector): Boolean { pinch = 1f; pinchX = detector.focusX; pinchY = detector.focusY; return true }
        override fun onScale(detector: ScaleGestureDetector): Boolean {
            pinch = (pinch * detector.scaleFactor).coerceIn(MIN_SP / sp, MAX_SP / sp)
            ghosttyView.pivotX = pinchX
            ghosttyView.pivotY = pinchY
            ghosttyView.scaleX = pinch
            ghosttyView.scaleY = pinch
            return true
        }
        override fun onScaleEnd(detector: ScaleGestureDetector) {
            val next = (sp * pinch).coerceIn(MIN_SP, MAX_SP)
            pinch = 1f
            ghosttyView.scaleX = 1f
            ghosttyView.scaleY = 1f
            if (kotlin.math.abs(next - sp) >= 0.25f) {
                sp = next
                ghosttyView.fontSizeSp = next
                onTextSize(sp)
            }
        }
    })

    init {
        setBackgroundColor(Color.BLACK)
        isFocusable = true
        isFocusableInTouchMode = true
        clipChildren = true
        addView(ghosttyView, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
        attachFreshSession()
    }

    override fun onInterceptTouchEvent(ev: MotionEvent): Boolean = true

    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (event.actionMasked == MotionEvent.ACTION_DOWN) { flinger.forceFinished(true); dragged = 0f }
        scaler.onTouchEvent(event)
        if (!scaler.isInProgress) gestures.onTouchEvent(event)
        return true
    }

    private fun cell(e: MotionEvent): Pair<Int, Int>? {
        if (cols <= 0 || rows <= 0) return null
        val size = ghosttyView.cellSize
        if (size.widthPx <= 0f || size.heightPx <= 0) return null
        val col = ((e.x - ghosttyView.paddingLeft) / size.widthPx).toInt().coerceIn(0, cols - 1) + 1
        val row = ((e.y - ghosttyView.paddingTop) / size.heightPx.toFloat()).toInt().coerceIn(0, rows - 1) + 1
        return col to row
    }

    fun feed(bytes: ByteArray) { session?.feedOutput(bytes) }

    internal fun screenSnapshot(preserveRowIndex: Boolean = false): TerminalScreenData? {
        if (cols <= 0 || rows <= 0) return null
        val text = session?.screenText() ?: return null
        return TerminalScreenData.fromText(text, cols, rows, preserveRowIndex = preserveRowIndex)
    }

    /** Forgets what was drawn (so nothing of the PC stays visible), keeping a fresh session sized to the view. */
    fun clear() {
        cols = 0
        rows = 0
        lastCellW = 0
        lastCellH = 0
        attachFreshSession()
    }

    fun destroy() {
        val old = session
        session = null
        ghosttyView.session = null
        old?.close()
    }





    fun showKeyboard() {
        requestFocus()
        (context.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager).showSoftInput(this, InputMethodManager.SHOW_IMPLICIT)
    }

    override fun onCheckIsTextEditor(): Boolean = true

    override fun onCreateInputConnection(outAttrs: EditorInfo): InputConnection {
        // Plain keys without suggestions: every letter goes to the terminal as soon as it is typed.
        outAttrs.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD
        outAttrs.imeOptions = EditorInfo.IME_FLAG_NO_FULLSCREEN or EditorInfo.IME_FLAG_NO_EXTRACT_UI
        return object : BaseInputConnection(this, false) {
            override fun commitText(text: CharSequence, newCursorPosition: Int): Boolean {
                if (text.isNotEmpty()) keys(text.toString().replace('\n', '\r').toByteArray(Charsets.UTF_8))
                return true
            }
            override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean {
                repeat(beforeLength.coerceAtLeast(1)) { keys(byteArrayOf(0x7f)) }
                return true
            }
            override fun sendKeyEvent(event: KeyEvent): Boolean {
                if (event.action == KeyEvent.ACTION_DOWN) onKeyDown(event.keyCode, event)
                return true
            }
        }
    }

    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean {
        when (keyCode) {
            KeyEvent.KEYCODE_TAB -> KeyBytes.code(keyCode, KeyBytes.fromMetaState(event.metaState), false)?.let { keys(it) }
            KeyEvent.KEYCODE_ENTER -> keys(byteArrayOf(13))
            KeyEvent.KEYCODE_DEL -> keys(byteArrayOf(0x7f))
            KeyEvent.KEYCODE_BACK -> return super.onKeyDown(keyCode, event)
            else -> {
                val code = KeyBytes.code(keyCode, KeyBytes.fromMetaState(event.metaState), false)
                if (code != null) keys(code)
                else event.unicodeChar.takeIf { it != 0 }?.let { keys(String(Character.toChars(it)).toByteArray(Charsets.UTF_8)) }
                    ?: return super.onKeyDown(keyCode, event)
            }
        }
        return true
    }
}
