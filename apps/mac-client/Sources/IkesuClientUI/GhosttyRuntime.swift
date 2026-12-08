import AppKit
import Foundation
import GhosttyKit
import IkesuClientCore

@MainActor
final class GhosttyRuntime {
    static let shared = GhosttyRuntime()

    private(set) var app: ghostty_app_t?
    private var config: ghostty_config_t?
    private var initialized = false
    private var overlayConfigURL: URL?

    var onBellRang: (() -> Void)?
    var onDesktopNotification: ((_ title: String, _ body: String) -> Void)?
    var onOpenURL: ((_ rawURL: String, _ openExternally: Bool) -> Void)?
    var onProgressReport: ((_ state: TerminalProgressState) -> Void)?
    var lastMouseClickHadShift: Bool = false

    private init() {}

    deinit {
        NotificationCenter.default.removeObserver(self)
        if let app {
            ghostty_app_free(app)
        }
        if let config {
            ghostty_config_free(config)
        }
        if let overlayConfigURL {
            try? FileManager.default.removeItem(at: overlayConfigURL)
        }
    }

    nonisolated static func sanitizeProcessEnvironment() {
        for key in ["IKESU_PANE_ID", "IKESU_SOCKET_PATH", "IKESU_SESSION", "IKESU_BIN_PATH"] {
            unsetenv(key)
        }
    }

    func prepare(
        theme: IkesuTheme,
        executable: String,
        args: [String],
        extraEnv: [String: String] = [:]
    ) -> ghostty_app_t? {
        Self.sanitizeProcessEnvironment()

        if !initialized {
            let result = ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv)
            if result != GHOSTTY_SUCCESS {
                NSLog("IkesuClient: ghostty_init failed with code %d", result)
                return nil
            }
            initialized = true
        }

        guard let newConfig = buildConfig(theme: theme, executable: executable, args: args, extraEnv: extraEnv) else {
            return nil
        }

        if let existingApp = app {
            ghostty_app_update_config(existingApp, newConfig)
            if let oldConfig = config {
                ghostty_config_free(oldConfig)
            }
            config = newConfig
            return existingApp
        }

        var runtimeCfg = ghostty_runtime_config_s(
            userdata: Unmanaged.passUnretained(self).toOpaque(),
            supports_selection_clipboard: true,
            wakeup_cb: { userdata in
                guard let userdata else { return }
                let runtime = Unmanaged<GhosttyRuntime>.fromOpaque(userdata).takeUnretainedValue()
                DispatchQueue.main.async {
                    runtime.tick()
                }
            },
            action_cb: { appPtr, target, action in
                GhosttyRuntime.handleAction(appPtr: appPtr, target: target, action: action)
            },
            read_clipboard_cb: { userdata, location, state in
                GhosttyRuntime.handleReadClipboard(userdata: userdata, location: location, state: state)
            },
            confirm_read_clipboard_cb: { userdata, stringPtr, state, _ in
                GhosttyRuntime.handleConfirmReadClipboard(userdata: userdata, stringPtr: stringPtr, state: state)
            },
            write_clipboard_cb: { userdata, location, contentPtr, len, _ in
                GhosttyRuntime.handleWriteClipboard(userdata: userdata, location: location, contentPtr: contentPtr, len: len)
            },
            close_surface_cb: { userdata, _ in
                GhosttyRuntime.handleCloseSurface(userdata: userdata)
            }
        )

        guard let createdApp = ghostty_app_new(&runtimeCfg, newConfig) else {
            ghostty_config_free(newConfig)
            NSLog("IkesuClient: ghostty_app_new failed")
            return nil
        }

        config = newConfig
        app = createdApp
        ghostty_app_set_focus(createdApp, NSApp.isActive)

        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(keyboardSelectionDidChange),
            name: NSTextInputContext.keyboardSelectionDidChangeNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(applicationDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(applicationDidResignActive),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )

        return createdApp
    }

    func tick() {
        guard let app else { return }
        ghostty_app_tick(app)
    }

    @objc private func keyboardSelectionDidChange(_ notification: Notification) {
        guard let app else { return }
        ghostty_app_keyboard_changed(app)
    }

    @objc private func applicationDidBecomeActive(_ notification: Notification) {
        guard let app else { return }
        ghostty_app_set_focus(app, true)
    }

    @objc private func applicationDidResignActive(_ notification: Notification) {
        guard let app else { return }
        ghostty_app_set_focus(app, false)
    }

    private func buildConfig(
        theme: IkesuTheme,
        executable: String,
        args: [String],
        extraEnv: [String: String] = [:]
    ) -> ghostty_config_t? {
        guard let cfg = ghostty_config_new() else {
            return nil
        }
        ghostty_config_load_default_files(cfg)

        let terminfoCandidate = "/Applications/Ghostty.app/Contents/Resources/terminfo"
        let hasAppTerminfo = FileManager.default.fileExists(atPath: terminfoCandidate)
        let overlayText = GhosttyConfigOverlayBuilder.build(
            theme: theme,
            executable: executable,
            args: args,
            termName: "xterm-ghostty",
            terminfoDir: hasAppTerminfo ? terminfoCandidate : nil,
            extraEnv: extraEnv
        )

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-ghostty-\(ProcessInfo.processInfo.processIdentifier).conf")
        do {
            try overlayText.write(to: tempURL, atomically: true, encoding: .utf8)
            overlayConfigURL = tempURL
            tempURL.path.withCString { ptr in
                ghostty_config_load_file(cfg, ptr)
            }
        } catch {
            NSLog("IkesuClient: failed writing ghostty overlay config: %@", error.localizedDescription)
        }

        ghostty_config_finalize(cfg)

        let diagCount = ghostty_config_diagnostics_count(cfg)
        for i in 0..<diagCount {
            let diag = ghostty_config_get_diagnostic(cfg, i)
            if let msg = diag.message {
                NSLog("IkesuClient: ghostty config diagnostic: %s", msg)
            }
        }
        return cfg
    }

    private static func surfaceView(from target: ghostty_target_s) -> GhosttyTerminalView? {
        guard target.tag == GHOSTTY_TARGET_SURFACE,
              let surface = target.target.surface,
              let ud = ghostty_surface_userdata(surface) else {
            return nil
        }
        return Unmanaged<GhosttyTerminalView>.fromOpaque(ud).takeUnretainedValue()
    }

    private static func handleAction(
        appPtr: ghostty_app_t?,
        target: ghostty_target_s,
        action: ghostty_action_s
    ) -> Bool {
        switch action.tag {
        case GHOSTTY_ACTION_RENDER:
            if target.tag == GHOSTTY_TARGET_SURFACE, let surface = target.target.surface {
                ghostty_surface_draw(surface)
                return true
            }
            return false

        case GHOSTTY_ACTION_SET_TITLE:
            guard let ptr = action.action.set_title.title else { return true }
            let title = String(cString: ptr)
            if let view = surfaceView(from: target) {
                DispatchQueue.main.async {
                    view.handleTitleChange(title)
                }
            }
            return true

        case GHOSTTY_ACTION_MOUSE_SHAPE:
            let shape = action.action.mouse_shape
            if let view = surfaceView(from: target) {
                DispatchQueue.main.async {
                    view.applyCursorShape(shape)
                }
            }
            return true

        case GHOSTTY_ACTION_MOUSE_VISIBILITY:
            let hidden = action.action.mouse_visibility == GHOSTTY_MOUSE_HIDDEN
            DispatchQueue.main.async {
                NSCursor.setHiddenUntilMouseMoves(hidden)
            }
            return true

        case GHOSTTY_ACTION_OPEN_URL:
            let open = action.action.open_url
            guard let ptr = open.url, open.len > 0 else { return false }
            let data = Data(bytes: ptr, count: Int(open.len))
            guard let raw = String(data: data, encoding: .utf8), !raw.isEmpty else {
                return false
            }
            DispatchQueue.main.async {
                let openExternally = GhosttyRuntime.shared.lastMouseClickHadShift
                if let handler = GhosttyRuntime.shared.onOpenURL {
                    handler(raw, openExternally)
                } else if let url = URL(string: raw) ?? raw.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:)) {
                    NSWorkspace.shared.open(url)
                }
            }
            return true

        case GHOSTTY_ACTION_RING_BELL:
            DispatchQueue.main.async {
                GhosttyRuntime.shared.onBellRang?()
            }
            return true

        case GHOSTTY_ACTION_DESKTOP_NOTIFICATION:
            let dn = action.action.desktop_notification
            let title = dn.title.map { String(cString: $0) } ?? ""
            let body = dn.body.map { String(cString: $0) } ?? ""
            DispatchQueue.main.async {
                GhosttyRuntime.shared.onDesktopNotification?(title, body)
            }
            return true

        case GHOSTTY_ACTION_SHOW_CHILD_EXITED:
            let code = Int32(bitPattern: action.action.child_exited.exit_code)
            if let view = surfaceView(from: target) {
                DispatchQueue.main.async {
                    view.notifyProcessExited(exitCode: code)
                }
            }
            return true

        case GHOSTTY_ACTION_MOUSE_OVER_LINK:
            let link = action.action.mouse_over_link
            var urlString: String?
            if let ptr = link.url, link.len > 0 {
                let data = Data(bytes: ptr, count: Int(link.len))
                if let decoded = String(data: data, encoding: .utf8), !decoded.isEmpty {
                    urlString = decoded
                }
            }
            if let view = surfaceView(from: target) {
                DispatchQueue.main.async {
                    view.updateHoveredLink(urlString)
                }
            }
            return true

        case GHOSTTY_ACTION_PROGRESS_REPORT:
            let pr = action.action.progress_report
            let progressState = TerminalProgressState(rawState: Int32(pr.state.rawValue), progress: pr.progress)
            let view = surfaceView(from: target)
            DispatchQueue.main.async {
                view?.updateProgressReport(progressState)
                GhosttyRuntime.shared.onProgressReport?(progressState)
            }
            return true

        case GHOSTTY_ACTION_CELL_SIZE,
             GHOSTTY_ACTION_SCROLLBAR,
             GHOSTTY_ACTION_PWD,
             GHOSTTY_ACTION_RENDERER_HEALTH,
             GHOSTTY_ACTION_COLOR_CHANGE,
             GHOSTTY_ACTION_SIZE_LIMIT,
             GHOSTTY_ACTION_INITIAL_SIZE,
             GHOSTTY_ACTION_QUIT_TIMER,
             GHOSTTY_ACTION_PROMPT_TITLE,
             GHOSTTY_ACTION_SET_TAB_TITLE:
            return true

        default:
            return false
        }
    }

    private static func pasteboard(for location: ghostty_clipboard_e) -> NSPasteboard? {
        switch location {
        case GHOSTTY_CLIPBOARD_STANDARD, GHOSTTY_CLIPBOARD_SELECTION:
            return NSPasteboard.general
        default:
            return nil
        }
    }

    private static func handleReadClipboard(
        userdata: UnsafeMutableRawPointer?,
        location: ghostty_clipboard_e,
        state: UnsafeMutableRawPointer?
    ) -> Bool {
        guard let userdata else { return false }
        let view = Unmanaged<GhosttyTerminalView>.fromOpaque(userdata).takeUnretainedValue()
        guard let surface = view.surface,
              let pb = pasteboard(for: location) else {
            return false
        }
        let fileURLs = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        let plainText = pb.string(forType: .string)
        let imagePNGData: () -> Data? = {
            if let png = pb.data(forType: .png), !png.isEmpty {
                return png
            }
            if let tiff = pb.data(forType: .tiff),
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]),
               !png.isEmpty {
                return png
            }
            return nil
        }
        guard let str = TerminalClipboardResolver.resolvePasteText(
            fileURLs: fileURLs,
            plainText: plainText,
            imagePNGData: imagePNGData
        ) else {
            return false
        }
        str.withCString { ptr in
            ghostty_surface_complete_clipboard_request(surface, ptr, state, false)
        }
        return true
    }

    private static func handleConfirmReadClipboard(
        userdata: UnsafeMutableRawPointer?,
        stringPtr: UnsafePointer<CChar>?,
        state: UnsafeMutableRawPointer?
    ) {
        guard let userdata, let stringPtr else { return }
        let view = Unmanaged<GhosttyTerminalView>.fromOpaque(userdata).takeUnretainedValue()
        guard let surface = view.surface else { return }
        ghostty_surface_complete_clipboard_request(surface, stringPtr, state, true)
    }

    private static func handleWriteClipboard(
        userdata: UnsafeMutableRawPointer?,
        location: ghostty_clipboard_e,
        contentPtr: UnsafePointer<ghostty_clipboard_content_s>?,
        len: Int
    ) {
        guard let contentPtr, len > 0, let pb = pasteboard(for: location) else { return }
        var plainText: String?
        for i in 0..<len {
            let item = contentPtr[i]
            guard let mimePtr = item.mime, let dataPtr = item.data else { continue }
            let mime = String(cString: mimePtr)
            if mime == "text/plain" || plainText == nil {
                plainText = String(cString: dataPtr)
            }
        }
        guard let plainText else { return }
        pb.declareTypes([.string], owner: nil)
        pb.setString(plainText, forType: .string)
    }

    private static func handleCloseSurface(userdata: UnsafeMutableRawPointer?) {
        guard let userdata else { return }
        let view = Unmanaged<GhosttyTerminalView>.fromOpaque(userdata).takeUnretainedValue()
        DispatchQueue.main.async {
            view.notifyProcessExited(exitCode: 0)
        }
    }
}
