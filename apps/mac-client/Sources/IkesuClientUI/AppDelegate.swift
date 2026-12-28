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

extension NSEvent {
    var controlTabAction: GhosttyControlTabAction? {
        guard type == .keyDown else { return nil }
        let mods = modifierFlags.intersection(.deviceIndependentFlagsMask)
        return GhosttyControlTabPolicy.action(
            keyCode: keyCode,
            hasControl: mods.contains(.control),
            hasShift: mods.contains(.shift),
            hasCommand: mods.contains(.command),
            hasOption: mods.contains(.option)
        )
    }
}

class IkesuWindow: NSWindow {
    // AppKit can dispatch Ctrl+Tab either as a key equivalent or directly as
    // keyDown. Route it before WebKit or the window's key-view loop consumes it.
    private func routeControlTab(_ event: NSEvent) -> Bool {
        guard let action = event.controlTabAction else { return false }
        if let terminal = firstResponder as? GhosttyTerminalView {
            terminal.handleControlTab(event)
            return true
        }
        guard let split = contentViewController as? MainSplitViewController,
              !split.isBrowserCollapsed, let responder = firstResponder as? NSView else { return false }
        let browser = split.browserPane
        guard responder.isDescendant(of: browser.view) || responder === browser.urlField.currentEditor() else {
            return false
        }
        browser.cycleBrowserTab(action)
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        routeControlTab(event) || super.performKeyEquivalent(with: event)
    }

    // Keep the focus border on the side that takes the keys. AppKit also moves
    // the first responder without makeFirstResponder (a hidden view), so watch it too.
    private var responderObservation: NSKeyValueObservation?

    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing backingStoreType: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: style, backing: backingStoreType, defer: flag)
        responderObservation = observe(\.firstResponder) { window, _ in
            window.refreshFocusHighlight()
        }
    }

    private func refreshFocusHighlight() {
        (contentViewController as? MainSplitViewController)?.refreshFocusHighlight()
    }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let result = super.makeFirstResponder(responder)
        refreshFocusHighlight()
        return result
    }

    override func becomeKey() {
        super.becomeKey()
        refreshFocusHighlight()
    }

    override func resignKey() {
        super.resignKey()
        refreshFocusHighlight()
    }

    override func sendEvent(_ event: NSEvent) {
        guard !routeControlTab(event) else { return }
        // Handling a press can last until the release and move the panes (a
        // drag of the divider), so where it landed is asked first.
        let split = event.type == .leftMouseDown ? contentViewController as? MainSplitViewController : nil
        let inBrowser = split?.browserPaneContains(event.locationInWindow) ?? false
        super.sendEvent(event)
        if inBrowser { split?.giveKeysToClickedBrowser() }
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
    private var yunomiMarkdownMenuItem: NSMenuItem?
    private let yunomiManager = YunomiSessionManager()
    private var commandKeyOverlay: CommandKeyOverlayController?
    private var keyListMenuItem: NSMenuItem?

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
        preferencesStore = ClientPreferencesStore()
        setupMenuBar()

        let theme = IkesuThemeLoader.loadFromDefaultConfig()
        let urlStore = WorkspaceURLStore()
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
            LinkOpenLog.log("user.toggle_browser", ["source": .id("titlebar")])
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
        bridge.browserScope = prefs.browserScope
        splitVC.browserOpenPublisher = BrowserOpenPublisher(instance: bridge.desktopAppInstance)
        bridge.onLiveTabsPolled = { [weak splitVC] tabs in
            splitVC?.liveTabs = tabs
        }
        bridge.onActiveContextChanged = { [weak splitVC] context in
            splitVC?.switchBrowserContext(context)
        }
        browserPane.trackPlayback(instance: bridge.desktopAppInstance)
        bridge.onActiveTabPanesChanged = { [weak browserPane] panes in
            browserPane?.updateActiveTabPanes(panes)
        }
        bridge.onDecisionEvent = { [weak self] event in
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
        GhosttyRuntime.shared.onOpenURL = { [weak self, weak splitVC] rawURL, openExternally, sourcePaneID in
            let preferences = self?.preferencesStore.snapshot()
            guard let destination = LinkClickDestination.resolve(
                rawURL,
                openExternally: openExternally,
                openMarkdownWithYunomi: preferences?.openMarkdownWithYunomi ?? false,
                openFileLinksExternally: preferences?.openFileLinksExternally ?? false,
                fileExists: FileManager.default.fileExists(atPath:)
            ) else {
                LinkOpenLog.log("app.open_url", ["branch": .id("invalid_url"), "url": .link(rawURL), "pane": .id(sourcePaneID)])
                return
            }

            switch destination {
            case .external(let url):
                LinkOpenLog.log("app.open_url", ["branch": .id(openExternally ? "external" : "external_file"), "url": .link(rawURL), "pane": .id(sourcePaneID)])
                NSWorkspace.shared.open(url)
            case .yunomi(let path):
                guard let self else { return }
                let targetPaneID = sourcePaneID ?? self.bridge?.activeFocusedPaneID
                let ikesuBin = self.bridge?.ikesuBin ?? self.options.ikesuBin ?? "ikesu"
                let sessionName = self.bridge?.sessionName ?? self.options.sessionName
                LinkOpenLog.log("app.open_url", ["branch": .id("yunomi_markdown"), "url": .link(rawURL), "path": .link(path), "pane": .id(sourcePaneID), "target_pane": .id(targetPaneID)])
                NSApp.activate(ignoringOtherApps: true)
                self.window?.makeKeyAndOrderFront(nil)
                self.yunomiManager.openMarkdown(
                    filePath: path,
                    paneID: targetPaneID,
                    ikesuBin: ikesuBin,
                    sessionName: sessionName
                ) { [weak splitVC] yunomiURL in
                    LinkOpenLog.log("app.yunomi_result", ["yunomi_url": .link(yunomiURL), "fallback": .bool(yunomiURL == nil), "split": .bool(splitVC != nil)])
                    splitVC?.openURLInBrowser(yunomiURL ?? rawURL, inNewTab: true)
                }
            case .browser(let url):
                LinkOpenLog.log("app.open_url", ["branch": .id("browser"), "url": .link(rawURL), "pane": .id(sourcePaneID), "split": .bool(splitVC != nil)])
                splitVC?.openURLInBrowser(url, inNewTab: true)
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
        decisionDialogController.onSubmitAnswer = { [weak self] decisionID, machineID, optionIDs, text in
            self?.bridge.answerDecision(decisionID: decisionID, machineID: machineID, optionIDs: optionIDs, text: text) { ok, msg in
                self?.decisionDialogController?.setSubmissionResult(
                    success: ok,
                    message: msg,
                    decisionID: decisionID,
                    machineID: machineID
                )
            }
        }
        decisionDialogController.onOpenURL = { [weak self, weak splitVC] urlStr in
            splitVC?.openURLInBrowser(urlStr, inNewTab: true)
            NSApp.activate(ignoringOtherApps: true)
            self?.window?.makeKeyAndOrderFront(nil)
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
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { [weak self] in
            self?.configureUserNotifications()
        }

        terminalSurface.onProcessTerminated = { exitCode in
            if exitCode == 0 {
                NSApp.terminate(nil)
            }
        }

        let childEnv = IkesuBridge.sanitizedChildEnvironmentArray() + ["IKESU_DESKTOP_APP=1", "IKESU_DESKTOP_APP_INSTANCE=\(bridge.desktopAppInstance)"]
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
            let ikesuBin = self.bridge.ikesuBin
            // With the app's variable set, ikesu lists the ⌘ keys it gives
            // actions inside Ikesu.app, as the client in the terminal uses them.
            var environment = IkesuBridge.sanitizedChildEnvironmentDict()
            environment["IKESU_DESKTOP_APP"] = "1"
            self.commandKeyOverlay = CommandKeyOverlayController(window: self.window, loader: IkesuKeysLoader {
                IkesuKeysLoader.runIkesu(ikesuBin: ikesuBin, environment: environment)
            }, sendToTerminal: (self.terminalSurface as? GhosttyTerminalSurface).map { ghostty in
                // Only Ghostty can pass the raw APC escape sequence verbatim;
                // with SwiftTerm the sheet keeps every ⌘ key.
                { [weak ghostty] text in ghostty?.sendEscapeSequence(text) }
            }, keyListItem: self.keyListMenuItem)
            self.appUpdater.onUpdateAvailable = { [weak self] release in
                self?.checkUpdatesMenuItem?.title = "v\(release.version) にアップデート…"
            }
            self.appUpdater.startBackgroundChecks()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        yunomiManager.shutdownAll()
        appUpdater.stop()
        bridge?.stop()
        splitVC?.browserOpenPublisher = nil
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
        fileMenu.addItem(NSMenuItem.separator())
        fileMenu.addItem(NSMenuItem(title: "新しいブラウザタブ", action: #selector(openNewBrowserTab(_:)), keyEquivalent: "t"))
        let reopenTabItem = NSMenuItem(title: "閉じたタブをもう一度開く", action: #selector(reopenClosedBrowserTab(_:)), keyEquivalent: "t")
        reopenTabItem.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(reopenTabItem)
        fileMenu.addItem(NSMenuItem(title: "ブラウザのタブを閉じる", action: #selector(closeBrowserTabOrWindow(_:)), keyEquivalent: "w"))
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
        let browserScopeItem = NSMenuItem(
            title: "ブラウザを端末タブごとに分ける", action: #selector(toggleBrowserScope(_:)), keyEquivalent: ""
        )
        browserScopeItem.state = preferencesStore.snapshot().browserScope == .tab ? .on : .off
        viewMenu.addItem(browserScopeItem)
        let swapItem = NSMenuItem(title: "左右ペインを入れ替え", action: #selector(swapPanes(_:)), keyEquivalent: "\\")
        swapItem.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(swapItem)
        viewMenu.addItem(NSMenuItem(title: "URL バーへ移動", action: #selector(focusURL(_:)), keyEquivalent: "l"))
        let focusTerminalItem = NSMenuItem(title: "端末へフォーカス", action: #selector(focusTerminal(_:)), keyEquivalent: "t")
        focusTerminalItem.keyEquivalentModifierMask = [.command, .option]
        viewMenu.addItem(focusTerminalItem)
        viewMenu.addItem(NSMenuItem(title: "ページを再読み込み", action: #selector(reloadBrowser(_:)), keyEquivalent: "r"))
        let commentItem = NSMenuItem(title: "選択箇所にコメント", action: #selector(commentOnSelection(_:)), keyEquivalent: "m")
        commentItem.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(commentItem)
        // The title bar's bell, from the keyboard.
        let decisionsItem = NSMenuItem(title: "判断待ちの一覧を開く", action: #selector(openDecisionList(_:)), keyEquivalent: "a")
        decisionsItem.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(decisionsItem)
        let keyListItem = NSMenuItem(title: "キーの一覧", action: #selector(toggleKeyList(_:)), keyEquivalent: "/")
        viewMenu.addItem(keyListItem)
        self.keyListMenuItem = keyListItem
        let yunomiItem = NSMenuItem(
            title: "Markdown を yunomi で開く",
            action: #selector(toggleOpenMarkdownWithYunomi(_:)),
            keyEquivalent: ""
        )
        yunomiItem.state = (preferencesStore?.snapshot().openMarkdownWithYunomi ?? true) ? .on : .off
        viewMenu.addItem(yunomiItem)
        yunomiMarkdownMenuItem = yunomiItem
        let fileLinksItem = NSMenuItem(
            title: "ファイルを既定のアプリで開く",
            action: #selector(toggleOpenFileLinksExternally(_:)),
            keyEquivalent: ""
        )
        fileLinksItem.state = preferencesStore.snapshot().openFileLinksExternally ? .on : .off
        viewMenu.addItem(fileLinksItem)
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

    @objc private func openNewBrowserTab(_ sender: Any?) {
        splitVC.openNewBrowserTab()
    }

    @objc private func reopenClosedBrowserTab(_ sender: Any?) {
        _ = splitVC.reopenClosedBrowserTab()
    }

    @objc private func closeBrowserTabOrWindow(_ sender: Any?) {
        if let keyWindow = NSApp.keyWindow, keyWindow !== window {
            keyWindow.performClose(sender)
            return
        }
        let closed = splitVC.closeBrowserTabIfFocused()
        LinkOpenLog.log(closed ? "user.close_tab_or_collapse" : "user.close_tab_ignored", ["source": .id("menu_cmd_w")])
    }

    @objc private func toggleBrowser(_ sender: Any?) {
        LinkOpenLog.log("user.toggle_browser", ["source": .id("menu")])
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

    /// ⌘/: the list of every ⌘ key of ikesu and of the app, over the window.
    @objc private func toggleKeyList(_ sender: Any?) {
        commandKeyOverlay?.toggleSheet()
    }

    @objc private func openDecisionList(_ sender: Any?) {
        handleBellButtonClick()
    }

    @objc private func commentOnSelection(_ sender: Any?) {
        splitVC.browserPane.openCommentDialogForCurrentSelection()
    }

    @objc private func toggleBrowserScope(_ sender: NSMenuItem) {
        let next: BrowserScope = preferencesStore.snapshot().browserScope == .space ? .tab : .space
        preferencesStore.setBrowserScope(next)
        bridge.browserScope = next
        splitVC.publishBrowserOpen()
        sender.state = next == .tab ? .on : .off
    }

    @objc private func toggleOpenMarkdownWithYunomi(_ sender: Any?) {
        let next = !preferencesStore.snapshot().openMarkdownWithYunomi
        preferencesStore.setOpenMarkdownWithYunomi(next)
        yunomiMarkdownMenuItem?.state = next ? .on : .off
    }

    @objc private func toggleOpenFileLinksExternally(_ sender: NSMenuItem) {
        let next = !preferencesStore.snapshot().openFileLinksExternally
        preferencesStore.setOpenFileLinksExternally(next)
        sender.state = next ? .on : .off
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
        let userInfo = response.notification.request.content.userInfo
        let paneID = (userInfo["pane_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let machineID = (userInfo["machine_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        DispatchQueue.main.async { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            self?.window?.makeKeyAndOrderFront(nil)
            if let paneID, !paneID.isEmpty {
                self?.bridge.focusPane(paneID: paneID, machineID: machineID)
                self?.splitVC?.focusTerminal()
            } else if self?.attentionState.pendingCount ?? 0 > 0 {
                self?.decisionDialogController?.present(relativeTo: self?.window)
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
        let payload = DesktopNotificationPayload.parse(title: title, body: body)
        postUserNotification(
            title: payload.title,
            body: payload.body,
            paneID: payload.paneID,
            machineID: payload.machineID
        )
        if !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    private func handleDecisionEvent(_ event: DecisionWatchEvent) {
        let isNewPending = attentionState.applyDecisionEvent(event)
        refreshAttentionUI()
        guard isNewPending else { return }
        // Decision OS banners are unified through ikesu server's OSC 777 desktop notification
        // (and mac-dialog pops up directly), so avoid posting a duplicate banner here.
        if !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    private func postUserNotification(
        title: String,
        body: String,
        paneID: String? = nil,
        machineID: String? = nil
    ) {
        guard supportsUserNotifications else { return }
        let safeTitle = title.isEmpty ? "ikesu" : title
        let safeBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let center = UNUserNotificationCenter.current()

        let enqueue: () -> Void = {
            let content = UNMutableNotificationContent()
            content.title = safeTitle
            content.body = safeBody
            content.sound = .default
            var info: [AnyHashable: Any] = [:]
            if let paneID, !paneID.isEmpty {
                info["pane_id"] = paneID
            }
            if let machineID, !machineID.isEmpty {
                info["machine_id"] = machineID
            }
            if !info.isEmpty {
                content.userInfo = info
            }
            let request = UNNotificationRequest(
                identifier: "ikesu-\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            center.add(request, withCompletionHandler: nil)
        }

        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                enqueue()
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                    if granted {
                        enqueue()
                    }
                }
            default:
                break
            }
        }
    }
}
