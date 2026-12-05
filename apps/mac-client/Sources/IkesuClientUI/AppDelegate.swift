import AppKit
import IkesuClientCore
import UserNotifications

public struct LaunchOptions {
    public var sessionName: String = "default"
    public var initialURL: String? = nil
    public var ikesuBin: String? = nil
    public var browserOnLeft: Bool = false
    public var engine: String = "ghostty"

    public static func parse(arguments: [String]) -> LaunchOptions {
        var opts = LaunchOptions()
        var i = 1
        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "--session":
                if i + 1 < arguments.count {
                    opts.sessionName = arguments[i + 1]
                    i += 2
                    continue
                }
            case "--url":
                if i + 1 < arguments.count {
                    opts.initialURL = arguments[i + 1]
                    i += 2
                    continue
                }
            case "--ikesu-bin":
                if i + 1 < arguments.count {
                    opts.ikesuBin = arguments[i + 1]
                    i += 2
                    continue
                }
            case "--browser-left":
                opts.browserOnLeft = true
                i += 1
                continue
            case "--engine":
                if i + 1 < arguments.count {
                    opts.engine = arguments[i + 1].lowercased()
                    i += 2
                    continue
                }
            default:
                break
            }
            i += 1
        }
        return opts
    }
}

public enum IkesuClientApplication {
    public static func run() {
        GhosttyRuntime.sanitizeProcessEnvironment()
        let options = LaunchOptions.parse(arguments: CommandLine.arguments)
        let app = NSApplication.shared
        let delegate = AppDelegate(options: options)
        app.delegate = delegate
        app.run()
    }
}

final class IkesuWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown,
           let terminalView = firstResponder as? GhosttyTerminalView,
           terminalView.isControlTabEvent(event) {
            terminalView.handleControlTab(event)
            return
        }
        super.sendEvent(event)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    private let options: LaunchOptions
    private var window: NSWindow!
    private var splitVC: MainSplitViewController!
    private var titlebarControls: TitlebarControlsAccessoryViewController!
    private var terminalSurface: TerminalSurface!
    private var bridge: IkesuBridge!
    private var preferencesStore: ClientPreferencesStore!
    private var decisionDialogController: DecisionDialogWindowController!
    private var attentionState = AttentionBadgeState()
    private let appUpdater = AppUpdater()
    private var checkUpdatesMenuItem: NSMenuItem?

    init(options: LaunchOptions) {
        self.options = options
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if let iconPath = Bundle.main.path(forResource: "AppIcon", ofType: "icns"),
           let iconImage = NSImage(contentsOfFile: iconPath) {
            NSApp.applicationIconImage = iconImage
        }
        setupMenuBar()
        configureUserNotifications()

        let theme = IkesuThemeLoader.loadFromDefaultConfig()
        let urlStore = WorkspaceURLStore()
        preferencesStore = ClientPreferencesStore()
        let prefs = preferencesStore.snapshot()
        let initialBrowserCollapsed = (options.initialURL == nil)
        let initialBrowserOnLeft = options.browserOnLeft || prefs.browserOnLeft

        let browserPane = BrowserPaneViewController(
            urlStore: urlStore,
            initialURLString: options.initialURL,
            theme: theme,
            initialPageZoom: prefs.browserPageZoom
        )
        if options.engine == "swiftterm" {
            terminalSurface = SwiftTermSurface(theme: theme)
        } else {
            terminalSurface = GhosttyTerminalSurface(
                theme: theme,
                initialFontZoomSteps: prefs.terminalFontZoomSteps,
                onFontZoomStepsChanged: { [weak self] steps in
                    self?.preferencesStore.setTerminalFontZoomSteps(steps)
                }
            )
        }
        splitVC = MainSplitViewController(
            terminalSurface: terminalSurface,
            browserPane: browserPane,
            theme: theme,
            browserOnLeft: initialBrowserOnLeft,
            browserCollapsed: initialBrowserCollapsed,
            dividerRatio: prefs.dividerRatio.map { CGFloat($0) },
            preferencesStore: preferencesStore
        )
        browserPane.onPageZoomChanged = { [weak self, weak splitVC] zoom in
            splitVC?.mutateCurrentTabState { tab in
                tab.pageZoom = zoom
            }
            self?.preferencesStore.setBrowserPageZoom(zoom)
        }
        titlebarControls = TitlebarControlsAccessoryViewController(theme: theme)
        titlebarControls.onBellClicked = { [weak self] in
            self?.handleBellButtonClick()
        }
        titlebarControls.onSwapPanes = { [weak splitVC] in
            splitVC?.swapPanes()
        }
        titlebarControls.onToggleBrowser = { [weak splitVC] in
            splitVC?.toggleBrowserPane()
        }
        splitVC.onLayoutStateChanged = { [weak titlebarControls] isBrowserOnLeft, isBrowserCollapsed in
            titlebarControls?.updateState(isBrowserOnLeft: isBrowserOnLeft, isBrowserCollapsed: isBrowserCollapsed)
        }
        splitVC.onDividerRatioChanged = { [weak self] ratio in
            self?.preferencesStore.setDividerRatio(Double(ratio))
        }

        bridge = IkesuBridge(explicitBin: options.ikesuBin, sessionName: options.sessionName)
        if let ghostty = terminalSurface as? GhosttyTerminalSurface {
            ghostty.onNavigationHint = { [weak bridge] in
                bridge?.nudgeContextPoll()
            }
        }
        bridge.onActiveContextChanged = { [weak splitVC] context in
            splitVC?.switchBrowserContext(context)
        }
        bridge.onActiveTabPanesChanged = { [weak browserPane] panes in
            browserPane?.updateActiveTabPanes(panes)
        }
        bridge.onDecisionEvent = { [weak self, weak browserPane] event in
            // Inline DecisionBar handles local decisions only; multi-machine decisions are
            // presented and answered with explicit machine IDs via DecisionDialogWindowController.
            let isLocal = (event.machine?.id.isEmpty ?? true) || event.machine?.id == "local"
            if isLocal {
                browserPane?.decisionBar.applyEvent(event)
            }
            self?.decisionDialogController?.applyEvent(event)
            self?.handleDecisionEvent(event)
        }
        bridge.onBrowserEvent = { [weak splitVC] event in
            splitVC?.applyBrowserEvent(event)
        }

        GhosttyRuntime.shared.onBellRang = { [weak self] in
            self?.handleBellRang()
        }
        GhosttyRuntime.shared.onDesktopNotification = { [weak self] title, body in
            self?.handleDesktopNotification(title: title, body: body)
        }
        GhosttyRuntime.shared.onProgressReport = { [weak self] state in
            self?.updateDockProgress(state)
        }
        GhosttyRuntime.shared.onOpenURL = { [weak self, weak splitVC] rawURL, openExternally in
            if openExternally {
                if let normalized = URLNormalizer.normalize(rawURL), let url = URL(string: normalized) {
                    NSWorkspace.shared.open(url)
                } else if let url = URL(string: rawURL) ?? rawURL.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:)) {
                    NSWorkspace.shared.open(url)
                }
            } else {
                splitVC?.openURLInBrowser(rawURL, inNewTab: true)
                NSApp.activate(ignoringOtherApps: true)
                self?.window?.makeKeyAndOrderFront(nil)
            }
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        splitVC.onManualLayoutChanged = { [weak bridge, weak splitVC] isBrowserOnLeft, isBrowserCollapsed in
            let side = isBrowserOnLeft ? "left" : "right"
            let wsID = splitVC?.currentBrowserContext?.workspaceID
            var wsArgs: [String] = []
            if let wsID, !wsID.isEmpty {
                wsArgs = ["--workspace", wsID]
            }
            if isBrowserCollapsed {
                bridge?.sendBrowserCommand(subcommand: "close", args: wsArgs)
            } else {
                bridge?.sendBrowserCommand(subcommand: "open", args: ["--side", side] + wsArgs)
            }
        }
        splitVC.onManualURLOpened = { [weak bridge, weak splitVC] isBrowserOnLeft, url in
            let side = isBrowserOnLeft ? "left" : "right"
            let wsID = splitVC?.currentBrowserContext?.workspaceID
            var args = [url, "--side", side]
            if let wsID, !wsID.isEmpty {
                args += ["--workspace", wsID]
            }
            bridge?.sendBrowserCommand(subcommand: "open", args: args)
        }
        browserPane.onRequestRefreshPanes = { [weak bridge] in
            bridge?.refreshActiveTabPanes()
        }
        browserPane.onSendReviewTextToPane = { [weak bridge] paneID, text, completion in
            bridge?.sendTextToPane(paneID: paneID, text: text, completion: completion)
        }
        decisionDialogController = DecisionDialogWindowController(theme: theme)
        decisionDialogController.onFetchSpec = { [weak self] decisionID, machineID, queueRemaining, completion in
            self?.bridge.fetchDecisionSpec(
                decisionID: decisionID,
                machineID: machineID,
                queueRemaining: queueRemaining,
                completion: completion
            )
        }
        decisionDialogController.onSubmitAnswer = { [weak self, weak browserPane] decisionID, machineID, optionIDs, text in
            self?.bridge.answerDecision(decisionID: decisionID, machineID: machineID, optionIDs: optionIDs, text: text) { ok, msg in
                self?.decisionDialogController?.setSubmissionResult(
                    success: ok,
                    message: msg,
                    decisionID: decisionID,
                    machineID: machineID
                )
                browserPane?.decisionBar.setSubmissionResult(success: ok, message: msg, decisionID: decisionID)
            }
        }
        decisionDialogController.onOpenURL = { [weak self, weak splitVC] urlStr in
            splitVC?.openURLInBrowser(urlStr, inNewTab: true)
            NSApp.activate(ignoringOtherApps: true)
            self?.window?.makeKeyAndOrderFront(nil)
        }

        browserPane.decisionBar.onSubmitAnswer = { [weak self, weak browserPane] decisionID, optionIDs, text in
            self?.bridge.answerDecision(decisionID: decisionID, optionIDs: optionIDs, text: text) { ok, msg in
                browserPane?.decisionBar.setSubmissionResult(success: ok, message: msg, decisionID: decisionID)
                self?.decisionDialogController?.setSubmissionResult(success: ok, message: msg, decisionID: decisionID)
            }
        }

        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let initialSize = NSSize(
            width: floor(min(1440, visible.width * 0.94)),
            height: floor(min(900, visible.height * 0.92))
        )

        window = IkesuWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.tabbingMode = .disallowed
        window.title = "ikesu (\(options.sessionName))"
        window.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        window.titlebarAppearsTransparent = true
        window.backgroundColor = theme.chromeBG.nsColor
        window.collectionBehavior = [.fullScreenPrimary]
        window.minSize = NSSize(width: 760, height: 500)
        window.contentViewController = splitVC
        window.addTitlebarAccessoryViewController(titlebarControls)
        titlebarControls.updateState(isBrowserOnLeft: splitVC.isBrowserOnLeft, isBrowserCollapsed: splitVC.isBrowserCollapsed)
        window.setContentSize(initialSize)
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.layoutIfNeeded()

        terminalSurface.onProcessTerminated = { exitCode in
            if exitCode == 0 {
                NSApp.terminate(nil)
            }
        }

        let childEnv = IkesuBridge.sanitizedChildEnvironmentArray() + ["IKESU_DESKTOP_APP=1"]
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window.layoutIfNeeded()
            self.bridge.capturePreLaunchClientIDs()
            self.terminalSurface.start(
                executable: self.bridge.ikesuBin,
                args: ["--session", self.options.sessionName],
                environment: childEnv,
                currentDirectory: FileManager.default.homeDirectoryForCurrentUser.path
            )
            self.terminalSurface.focus()
            self.bridge.start()
            self.appUpdater.onUpdateAvailable = { [weak self] release in
                self?.checkUpdatesMenuItem?.title = "v\(release.version) にアップデート…"
            }
            self.appUpdater.startBackgroundChecks()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        appUpdater.stop()
        bridge?.stop()
        terminalSurface?.terminate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        newFrame
    }

    private func setupMenuBar() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: "ikesu")
        let updateItem = NSMenuItem(title: "アップデートを確認…", action: #selector(checkForUpdates(_:)), keyEquivalent: "")
        appMenu.addItem(updateItem)
        checkUpdatesMenuItem = updateItem
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "ikesu を終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appMenuItem.submenu = appMenu

        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(NSMenuItem(title: "ローカルファイルを開く...", action: #selector(openLocalFile(_:)), keyEquivalent: "o"))
        fileMenuItem.submenu = fileMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        editMenu.addItem(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"))
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editMenuItem.submenu = editMenu

        let viewMenuItem = NSMenuItem()
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(NSMenuItem(title: "ブラウザペインの開閉", action: #selector(toggleBrowser(_:)), keyEquivalent: "\\"))
        let swapItem = NSMenuItem(title: "左右ペインを入れ替え", action: #selector(swapPanes(_:)), keyEquivalent: "\\")
        swapItem.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(swapItem)
        viewMenu.addItem(NSMenuItem(title: "URL バーへ移動", action: #selector(focusURL(_:)), keyEquivalent: "l"))
        viewMenu.addItem(NSMenuItem(title: "端末へフォーカス", action: #selector(focusTerminal(_:)), keyEquivalent: "t"))
        viewMenu.addItem(NSMenuItem(title: "ページを再読み込み", action: #selector(reloadBrowser(_:)), keyEquivalent: "r"))
        let commentItem = NSMenuItem(title: "選択箇所にコメント", action: #selector(commentOnSelection(_:)), keyEquivalent: "m")
        commentItem.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(commentItem)
        viewMenu.addItem(NSMenuItem.separator())
        viewMenu.addItem(NSMenuItem(title: "拡大", action: #selector(zoomInActivePane(_:)), keyEquivalent: "+"))
        viewMenu.addItem(NSMenuItem(title: "縮小", action: #selector(zoomOutActivePane(_:)), keyEquivalent: "-"))
        viewMenu.addItem(NSMenuItem(title: "実際のサイズ", action: #selector(zoomResetActivePane(_:)), keyEquivalent: "0"))
        let fullScreenItem = NSMenuItem(title: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreenItem.keyEquivalentModifierMask = [.command, .control]
        viewMenu.addItem(NSMenuItem.separator())
        viewMenu.addItem(fullScreenItem)
        viewMenuItem.submenu = viewMenu

        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowMenu.addItem(NSMenuItem(title: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        windowMenu.addItem(NSMenuItem.separator())
        windowMenu.addItem(NSMenuItem(title: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: ""))
        windowMenuItem.submenu = windowMenu

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    @objc private func checkForUpdates(_ sender: Any?) {
        if let pending = appUpdater.availableUpdate {
            appUpdater.promptToInstall(pending)
        } else {
            appUpdater.checkForUpdates(interactive: true)
        }
    }

    @objc private func openLocalFile(_ sender: Any?) {
        splitVC.browserPane.openLocalFile()
    }

    @objc private func toggleBrowser(_ sender: Any?) {
        splitVC.toggleBrowserPane()
    }

    @objc private func swapPanes(_ sender: Any?) {
        splitVC.swapPanes()
    }

    @objc private func focusURL(_ sender: Any?) {
        splitVC.focusURLBar()
    }

    @objc private func focusTerminal(_ sender: Any?) {
        splitVC.focusTerminal()
    }

    @objc private func reloadBrowser(_ sender: Any?) {
        splitVC.browserPane.reloadPage()
    }

    @objc private func commentOnSelection(_ sender: Any?) {
        splitVC.browserPane.openCommentDialogForCurrentSelection()
    }

    @objc private func zoomInActivePane(_ sender: Any?) {
        splitVC.performZoomAction(.zoomIn)
    }

    @objc private func zoomOutActivePane(_ sender: Any?) {
        splitVC.performZoomAction(.zoomOut)
    }

    @objc private func zoomResetActivePane(_ sender: Any?) {
        splitVC.performZoomAction(.reset)
    }

    private func updateDockProgress(_ state: TerminalProgressState) {
        let dockTile = NSApp.dockTile
        guard state.isVisible else {
            if dockTile.contentView != nil {
                dockTile.contentView = nil
                dockTile.display()
            }
            return
        }

        let size = dockTile.size
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        let iconView = NSImageView(frame: NSRect(origin: .zero, size: size))
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown
        container.addSubview(iconView)

        let barHeight: CGFloat = max(8, size.height * 0.09)
        let barInset: CGFloat = max(10, size.width * 0.10)
        let barWidth = max(20, size.width - barInset * 2)
        let track = NSView(frame: NSRect(x: barInset, y: barInset * 0.85, width: barWidth, height: barHeight))
        track.wantsLayer = true
        track.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.88).cgColor
        track.layer?.cornerRadius = barHeight / 2
        track.layer?.borderWidth = 1
        track.layer?.borderColor = NSColor(white: 1.0, alpha: 0.25).cgColor

        let fraction: Double
        let fillColor: NSColor
        switch state {
        case .hidden:
            fraction = 0
            fillColor = .clear
        case .determinate(let f):
            fraction = f
            fillColor = .controlAccentColor
        case .error(let f):
            fraction = f ?? 1.0
            fillColor = .systemRed
        case .paused(let f):
            fraction = f ?? 1.0
            fillColor = .systemOrange
        case .indeterminate:
            fraction = 0.5
            fillColor = .controlAccentColor
        }

        let fillWidth = max(barHeight, barWidth * CGFloat(min(max(fraction, 0.0), 1.0)))
        let fillX: CGFloat = state == .indeterminate ? (barWidth - fillWidth) / 2 : 0
        let fill = NSView(frame: NSRect(x: fillX, y: 0, width: fillWidth, height: barHeight))
        fill.wantsLayer = true
        fill.layer?.backgroundColor = fillColor.cgColor
        fill.layer?.cornerRadius = barHeight / 2
        track.addSubview(fill)
        container.addSubview(track)

        dockTile.contentView = container
        dockTile.display()
    }

    // MARK: - Notifications & Attention Badge

    private var supportsUserNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    private func configureUserNotifications() {
        guard supportsUserNotifications else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            if self?.attentionState.pendingCount ?? 0 > 0 {
                self?.decisionDialogController?.present(relativeTo: self?.window)
            } else {
                self?.window?.makeKeyAndOrderFront(nil)
            }
        }
        completionHandler()
    }

    private func refreshAttentionUI() {
        titlebarControls?.updateAttention(
            pendingCount: attentionState.pendingCount,
            bellActive: attentionState.bellActive,
            tooltip: attentionState.tooltipText
        )
        NSApp.dockTile.badgeLabel = attentionState.dockBadgeLabel
    }

    @objc private func handleAppDidBecomeActive(_ notification: Notification) {
        attentionState.clearBellOnFocus()
        refreshAttentionUI()
    }

    private func handleBellButtonClick() {
        if attentionState.pendingCount > 0 {
            decisionDialogController?.present(relativeTo: window)
        } else {
            attentionState.clearBellOnFocus()
            refreshAttentionUI()
        }
    }

    private func handleBellRang() {
        attentionState.ringBell()
        refreshAttentionUI()
        if !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    private func handleDesktopNotification(title: String, body: String) {
        attentionState.ringBell()
        refreshAttentionUI()
        postUserNotification(title: title.isEmpty ? "ikesu" : title, body: body)
        if !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    private func handleDecisionEvent(_ event: DecisionWatchEvent) {
        let isNewPending = attentionState.applyDecisionEvent(event)
        refreshAttentionUI()
        guard isNewPending, let d = event.decision else { return }
        let wsLabel = d.origin?.workspaceLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let titlePrefix = (wsLabel?.isEmpty == false) ? wsLabel! : "ikesu"
        postUserNotification(title: "判断待ち: \(titlePrefix)", body: d.title)
        if !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    private func postUserNotification(title: String, body: String) {
        let safeTitle = title.isEmpty ? "ikesu" : title
        let safeBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard supportsUserNotifications else {
            postAppleScriptNotification(title: safeTitle, body: safeBody)
            return
        }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            let allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            guard allowed else {
                self?.postAppleScriptNotification(title: safeTitle, body: safeBody)
                return
            }
            let content = UNMutableNotificationContent()
            content.title = safeTitle
            content.body = safeBody
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: "ikesu-\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            center.add(request) { error in
                if error != nil {
                    self?.postAppleScriptNotification(title: safeTitle, body: safeBody)
                }
            }
        }
    }

    private func postAppleScriptNotification(title: String, body: String) {
        let escTitle = appleScriptStringLiteral(title)
        let escBody = appleScriptStringLiteral(body)
        let script = "display notification \(escBody) with title \(escTitle)"
        DispatchQueue.global(qos: .utility).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            proc.arguments = ["-e", script]
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try? proc.run()
            proc.waitUntilExit()
        }
    }

    private func appleScriptStringLiteral(_ value: String) -> String {
        let cleaned = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return "\"\(cleaned)\""
    }
}
