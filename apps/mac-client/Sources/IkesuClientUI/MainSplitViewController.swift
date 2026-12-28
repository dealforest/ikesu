import AppKit
import IkesuClientCore

private final class ThemedSplitView: NSSplitView {
    var customDividerColor: NSColor

    init(dividerColor: NSColor) {
        self.customDividerColor = dividerColor
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        self.customDividerColor = .separatorColor
        super.init(coder: coder)
    }

    override var dividerColor: NSColor {
        customDividerColor
    }
}

final class TerminalContainerViewController: NSViewController {
    private let terminalSurface: TerminalSurface
    private let theme: IkesuTheme

    init(terminalSurface: TerminalSurface, theme: IkesuTheme) {
        self.terminalSurface = terminalSurface
        self.theme = theme
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = theme.terminalBG.nsColor.cgColor
        container.setContentHuggingPriority(.init(1), for: .horizontal)
        container.setContentHuggingPriority(.init(1), for: .vertical)
        container.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        container.setContentCompressionResistancePriority(.init(1), for: .vertical)

        let tv = terminalSurface.view
        tv.translatesAutoresizingMaskIntoConstraints = false
        tv.setContentHuggingPriority(.init(1), for: .horizontal)
        tv.setContentHuggingPriority(.init(1), for: .vertical)
        tv.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        tv.setContentCompressionResistancePriority(.init(1), for: .vertical)

        container.addSubview(tv)
        // Safe insets keep ikesu border and bottom-left [menu] clear of macOS rounded corners.
        NSLayoutConstraint.activate([
            tv.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            tv.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            tv.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
            tv.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12)
        ])
        self.view = container
    }
}

final class MainSplitViewController: NSViewController, NSSplitViewDelegate {
    let terminalSurface: TerminalSurface
    let browserPane: BrowserPaneViewController
    let theme: IkesuTheme
    let splitView: NSSplitView
    private let preferencesStore: ClientPreferencesStore?

    private struct PendingWorkspaceBrowserUpdate {
        var open: Bool?
        var browserOnLeft: Bool?
        var url: String?
        var action: String?
        var reloadSeq: UInt64 = 0
    }

    private(set) var terminalContainerVC: TerminalContainerViewController!
    private(set) var isBrowserOnLeft: Bool
    private var dividerRatio: CGFloat
    private(set) var isBrowserCollapsed: Bool
    private var pendingWorkspaceBrowserUpdates: [String: PendingWorkspaceBrowserUpdate] = [:]
    private(set) var currentBrowserContext: BrowserTabContext?
    private var inMemoryTabStates: [String: TabBrowserState] = [:]
    private var isApplyingLayout = false
    private var lastAppliedSize: NSSize = .zero
    private var appliedBrowserRevisions: [String: UInt64] = [:]
    private var snapshotRevision: UInt64 = 0
    private var onBrowserLayoutRestored: ((_ workspaceID: String, _ open: Bool) -> Void)?
    private var lastAppliedReloadSeq: UInt64 = 0

    var onLayoutStateChanged: ((_ isBrowserOnLeft: Bool, _ isBrowserCollapsed: Bool) -> Void)?
    var onBrowserLayoutCommand: ((_ isBrowserOnLeft: Bool, _ isBrowserCollapsed: Bool) -> Void)?
    var onManualURLOpened: ((_ isBrowserOnLeft: Bool, _ url: String) -> Void)?
    var onDividerRatioChanged: ((CGFloat) -> Void)?

    private let minTerminalWidth: CGFloat = 360
    private let minBrowserWidth: CGFloat = 320

    init(
        terminalSurface: TerminalSurface,
        browserPane: BrowserPaneViewController,
        theme: IkesuTheme = IkesuThemeLoader.palette(named: "tokyo-night"),
        browserOnLeft: Bool = false,
        browserCollapsed: Bool = false,
        dividerRatio: CGFloat? = nil,
        preferencesStore: ClientPreferencesStore? = nil
    ) {
        self.terminalSurface = terminalSurface
        self.browserPane = browserPane
        self.theme = theme
        self.splitView = ThemedSplitView(dividerColor: theme.divider.nsColor)
        self.isBrowserOnLeft = browserOnLeft
        self.isBrowserCollapsed = browserCollapsed
        self.preferencesStore = preferencesStore
        if let dividerRatio, dividerRatio.isFinite {
            self.dividerRatio = min(max(dividerRatio, 0.15), 0.85)
        } else {
            self.dividerRatio = browserOnLeft ? 0.48 : 0.52
        }
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = NSView()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.delegate = self
        splitView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(splitView)

        NSLayoutConstraint.activate([
            splitView.topAnchor.constraint(equalTo: root.topAnchor),
            splitView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            splitView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            splitView.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        terminalContainerVC = TerminalContainerViewController(terminalSurface: terminalSurface, theme: theme)
        addChild(terminalContainerVC)
        addChild(browserPane)

        let terminalView = terminalContainerVC.view
        let browserView = browserPane.view

        // Use frame-managed subviews so child Auto Layout updates (such as DecisionBarView height)
        // never trigger NSSplitViewController constraint re-solving on the horizontal divider.
        terminalView.translatesAutoresizingMaskIntoConstraints = true
        terminalView.autoresizingMask = [.width, .height]
        browserView.translatesAutoresizingMaskIntoConstraints = true
        browserView.autoresizingMask = [.width, .height]

        splitView.subviews = isBrowserCollapsed
            ? [terminalView]
            : (isBrowserOnLeft ? [browserView, terminalView] : [terminalView, browserView])

        browserPane.onContextURLChanged = { [weak self] contextKey, url in
            self?.mutateTabState(for: contextKey) { tab in
                tab.url = url
            }
        }
        browserPane.onAllTabsClosed = { [weak self] in
            LinkOpenLog.log("browser.all_tabs_closed", ["ws": .id(self?.currentBrowserContext?.workspaceID)])
            self?.collapseBrowserPane()
        }
        refreshFocusHighlight()
    }

    // MARK: - Focus border

    private let terminalFocusBorder = PaneFocusBorderView()
    private let browserFocusBorder = PaneFocusBorderView()

    /// The side the window's keys go to now (nil-safe for tests without a window).
    var responderSide: PaneFocusSide {
        guard let responder = view.window?.firstResponder as? NSView else { return .none }
        if responder.isDescendant(of: browserPane.view) { return .browser }
        if responder.isDescendant(of: terminalContainerVC.view) { return .terminal }
        return .none
    }

    private(set) var highlightedSide: PaneFocusSide = .none
    /// The last pane that held the keys, to give them back when AppKit drops
    /// them on the window (a focused button or viewer in the browser went away).
    private var lastKeySide: PaneFocusSide = .none
    private var takeBackScheduled = false
    /// One take-back per drop: set when it ran, cleared when a pane takes the
    /// keys again. Keeps a refused take-back from retrying forever.
    private var takeBackSpent = false
    /// How many times the browser tried to take dropped keys back (for tests).
    private(set) var takeBackAttempts = 0

    /// Puts the focus border on the side that takes the keys. Called whenever
    /// the first responder, the key window or the layout changes.
    func refreshFocusHighlight() {
        guard isViewLoaded, terminalContainerVC != nil else { return }
        let responder = responderSide
        if responder != .none {
            lastKeySide = responder
            takeBackSpent = false
        } else if lastKeySide == .browser, !isBrowserCollapsed, !takeBackScheduled, !takeBackSpent,
                  let window = view.window, BrowserPaneViewController.keysDropped(in: window) {
            // Let the browser finish what it is showing, then take the keys back
            // once, unless something else took them meanwhile.
            takeBackScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // Hold the reservation until the attempt is over: the attempt
                // itself refreshes this border.
                defer { self.takeBackScheduled = false }
                guard !self.isBrowserCollapsed, self.lastKeySide == .browser else { return }
                self.takeBackSpent = true
                self.takeBackAttempts += 1
                self.browserPane.takeBackDroppedKeys()
            }
        }
        let side = PaneFocusHighlightPolicy.highlighted(
            responderSide: responder,
            browserVisible: !isBrowserCollapsed,
            windowIsKey: view.window?.isKeyWindow ?? false
        )
        highlightedSide = side
        terminalFocusBorder.show(side == .terminal, on: terminalContainerVC.view)
        browserFocusBorder.show(side == .browser, on: browserPane.view)
    }

    /// A click in the browser pane gives it the keys, also where nothing takes
    /// them by itself: around a fitted picture, on the bars and on buttons.
    func giveKeysToClickedBrowser() {
        guard !isBrowserCollapsed, responderSide != .browser else { return }
        browserPane.focusBrowserContent()
    }

    func browserPaneContains(_ point: NSPoint) -> Bool {
        let pane = browserPane.view
        guard !isBrowserCollapsed, pane.window === view.window, let hit = view.window?.contentView?.superview?.hitTest(point) else { return false }
        return hit.isDescendant(of: pane)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if splitView.bounds.size != lastAppliedSize {
            applyFrames()
        }
    }

    private var leftPaneView: NSView {
        isBrowserOnLeft ? browserPane.view : terminalContainerVC.view
    }

    private var rightPaneView: NSView {
        isBrowserOnLeft ? terminalContainerVC.view : browserPane.view
    }

    private var minLeftWidth: CGFloat {
        isBrowserOnLeft ? minBrowserWidth : minTerminalWidth
    }

    private var minRightWidth: CGFloat {
        isBrowserOnLeft ? minTerminalWidth : minBrowserWidth
    }

    func applyFrames() {
        defer { refreshFocusHighlight() }
        let terminalView = terminalContainerVC.view
        let browserView = browserPane.view

        let desiredSubviews: [NSView] = isBrowserCollapsed
            ? [terminalView]
            : (isBrowserOnLeft ? [browserView, terminalView] : [terminalView, browserView])
        if splitView.subviews != desiredSubviews {
            isApplyingLayout = true
            splitView.subviews = desiredSubviews
            isApplyingLayout = false
        }
        if !isBrowserCollapsed {
            browserView.isHidden = false
        }

        let bounds = splitView.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        isApplyingLayout = true
        defer {
            isApplyingLayout = false
            lastAppliedSize = bounds.size
        }

        if isBrowserCollapsed {
            terminalView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
            splitView.needsLayout = true
            splitView.layoutSubtreeIfNeeded()
            splitView.needsDisplay = true
            return
        }

        let dividerWidth = splitView.dividerThickness
        let available = max(0, bounds.width - dividerWidth)
        let leftWidth: CGFloat
        if available >= (minLeftWidth + minRightWidth) {
            let desiredWidth = floor(available * dividerRatio)
            leftWidth = min(max(desiredWidth, minLeftWidth), available - minRightWidth)
        } else {
            leftWidth = floor(available * 0.5)
        }
        let rightWidth = max(0, available - leftWidth)

        leftPaneView.frame = NSRect(x: 0, y: 0, width: leftWidth, height: bounds.height)
        rightPaneView.frame = NSRect(x: leftWidth + dividerWidth, y: 0, width: rightWidth, height: bounds.height)
        // Sync NSSplitView's internal divider view/layer so switching between two spaces
        // with different dividerRatios never leaves a ghost vertical divider inside the browser.
        splitView.setPosition(leftWidth, ofDividerAt: 0)
        leftPaneView.frame = NSRect(x: 0, y: 0, width: leftWidth, height: bounds.height)
        rightPaneView.frame = NSRect(x: leftWidth + dividerWidth, y: 0, width: rightWidth, height: bounds.height)
        splitView.needsLayout = true
        splitView.layoutSubtreeIfNeeded()
        splitView.needsDisplay = true
    }

    // MARK: - NSSplitViewDelegate

    func splitView(_ splitView: NSSplitView, shouldHideDividerAt dividerIndex: Int) -> Bool {
        isBrowserCollapsed
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        minLeftWidth
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        max(minLeftWidth, splitView.bounds.width - splitView.dividerThickness - minRightWidth)
    }

    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool {
        subview === browserPane.view
    }

    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        applyFrames()
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard !isApplyingLayout, !isBrowserCollapsed else { return }
        let available = splitView.bounds.width - splitView.dividerThickness
        guard splitView.bounds.width >= 700, available > 0 else { return }
        dividerRatio = min(max(leftPaneView.frame.width / available, 0.15), 0.85)
        lastAppliedSize = splitView.bounds.size
        mutateCurrentTabState { tab in
            tab.dividerRatio = Double(dividerRatio)
        }
        onDividerRatioChanged?(dividerRatio)
    }

    // MARK: - Browser state

    var browserOpenPublisher: BrowserOpenPublisher?
    var liveTabs: [String: Set<String>] = [:] {
        didSet { publishBrowserOpen() }
    }

    func publishBrowserOpen() {
        guard let browserOpenPublisher, let preferencesStore else { return }
        browserOpenPublisher.publish(preferencesStore.snapshot(), liveTabs: liveTabs,
                                     pending: pendingWorkspaceBrowserUpdates.compactMapValues(\.open))
    }

    func tabState(for contextKey: String) -> TabBrowserState {
        if let preferencesStore {
            return preferencesStore.tabBrowserState(for: contextKey)
        }
        return inMemoryTabStates[contextKey] ?? TabBrowserState(
            open: false,
            browserOnLeft: isBrowserOnLeft,
            url: nil,
            pageZoom: BrowserZoomPolicy.defaultZoom,
            dividerRatio: nil
        )
    }

    private func mutateTabState(for contextKey: String, _ mutate: (inout TabBrowserState) -> Void) {
        guard !contextKey.isEmpty else { return }
        if let preferencesStore {
            var openChanged = false
            preferencesStore.updateTabBrowserState(for: contextKey) { state in
                let wasOpen = state.open
                mutate(&state)
                openChanged = wasOpen != state.open
            }
            if openChanged { publishBrowserOpen() }
            return
        }
        var state = inMemoryTabStates[contextKey] ?? TabBrowserState(
            open: false,
            browserOnLeft: isBrowserOnLeft,
            url: nil,
            pageZoom: BrowserZoomPolicy.defaultZoom,
            dividerRatio: nil
        )
        mutate(&state)
        let trimmed = state.url?.trimmingCharacters(in: .whitespacesAndNewlines)
        state.url = (trimmed?.isEmpty == false) ? trimmed : nil
        state.pageZoom = BrowserZoomPolicy.clamped(state.pageZoom)
        state.dividerRatio = ClientPreferences.clampedDividerRatio(state.dividerRatio)
        inMemoryTabStates[contextKey] = state
    }

    func mutateCurrentTabState(_ mutate: (inout TabBrowserState) -> Void) {
        guard let context = currentBrowserContext else { return }
        mutateTabState(for: context.key, mutate)
    }

    func connectBrowser(to bridge: IkesuBridge) {
        bridge.onActiveContextChanged = { [weak self] in self?.switchBrowserContext($0) }
        bridge.onBrowserEvent = { [weak self] in self?.applyBrowserEvent($0) }
        onBrowserLayoutRestored = { [weak bridge] ws, open in
            bridge?.syncBrowserLayout(workspaceID: ws, open: open)
        }
        onBrowserLayoutCommand = { [weak self, weak bridge] left, collapsed in
            guard let ws = self?.currentBrowserContext?.workspaceID, !ws.isEmpty else { return }
            var args = ["--workspace", ws]
            if !collapsed { args += ["--side", left ? "left" : "right"] }
            bridge?.sendBrowserCommand(subcommand: collapsed ? "close" : "open", args: args)
        }
        onManualURLOpened = { [weak self, weak bridge] left, url in
            guard let ws = self?.currentBrowserContext?.workspaceID, !ws.isEmpty else { return }
            bridge?.sendBrowserCommand(subcommand: "open", args: [url, "--side", left ? "left" : "right", "--workspace", ws])
        }
    }

    func switchBrowserContext(_ context: BrowserTabContext) {
        let previousScope = currentBrowserContext?.scope
        let previousWorkspace = currentBrowserContext?.workspaceID
        let previousKey = currentBrowserContext?.key
        let wasCollapsed = isBrowserCollapsed
        currentBrowserContext = context
        let pending = pendingWorkspaceBrowserUpdates.removeValue(forKey: context.workspaceID)
        if let pending {
            mutateTabState(for: context.key) { tab in
                if let open = pending.open { tab.open = open }
                if let left = pending.browserOnLeft { tab.browserOnLeft = left }
                if let url = pending.url, !url.isEmpty, pending.action == "open" || pending.action == "url" {
                    tab.url = url
                }
            }
        }
        if previousKey == context.key && previousScope == context.scope && pending == nil { return }
        let state = tabState(for: context.key)

        if let storedRatio = state.dividerRatio, storedRatio.isFinite {
            dividerRatio = CGFloat(min(max(storedRatio, 0.15), 0.85))
        } else {
            dividerRatio = state.browserOnLeft ? 0.48 : 0.52
        }

        let targetCollapsed = !state.open
        let targetLeft = state.browserOnLeft
        let layoutChanged = (isBrowserCollapsed != targetCollapsed) || (isBrowserOnLeft != targetLeft)

        if previousWorkspace != context.workspaceID || pending != nil || wasCollapsed != targetCollapsed {
            LinkOpenLog.log("split.switch_context", [
                "from_ws": .id(previousWorkspace), "to_ws": .id(context.workspaceID),
                "from_key": .id(previousKey), "to_key": .id(context.key),
                "was_collapsed": .bool(wasCollapsed), "collapsed": .bool(targetCollapsed),
                "restored_open": .bool(state.open),
                "reason": .id(pending != nil ? "pending" : (wasCollapsed != targetCollapsed ? "tab_state" : "workspace_change")),
                "pending_open": .bool(pending?.open), "pending_action": .id(pending?.action),
                "pending_url": .link(pending?.url),
            ])
        }

        isBrowserCollapsed = targetCollapsed
        isBrowserOnLeft = targetLeft

        isApplyingLayout = true
        if isBrowserCollapsed {
            if splitView.subviews != [terminalContainerVC.view] {
                splitView.subviews = [terminalContainerVC.view]
            }
        } else {
            let desired = isBrowserOnLeft
                ? [browserPane.view, terminalContainerVC.view]
                : [terminalContainerVC.view, browserPane.view]
            if splitView.subviews != desired {
                splitView.subviews = desired
            }
        }
        isApplyingLayout = false

        applyFrames()
        if isBrowserCollapsed && layoutChanged {
            terminalSurface.focus()
        }
        onLayoutStateChanged?(isBrowserOnLeft, isBrowserCollapsed)

        browserPane.activateContext(
            context,
            savedURL: state.url,
            pageZoom: state.pageZoom,
            isVisible: state.open
        )

        if let pending {
            if let url = pending.url, !url.isEmpty, pending.action == "open" || pending.action == "url" {
                if state.open || pending.action == "url" {
                    browserPane.openURL(url, inNewTab: pending.action == "open", persistToWorkspace: false)
                }
            }
            if pending.reloadSeq > lastAppliedReloadSeq {
                lastAppliedReloadSeq = pending.reloadSeq
                if state.open { browserPane.reloadPage() }
            }
        }
        // The previous view may belong to a different space. Check the
        // destination against its own confirmed state on the command queue.
        onBrowserLayoutRestored?(context.workspaceID, state.open)
    }

    // MARK: - Actions

    private func activateVisibleBrowserForCurrentContext() {
        guard !isBrowserCollapsed, let context = currentBrowserContext else { return }
        let state = tabState(for: context.key)
        browserPane.activateContext(
            context,
            savedURL: state.url,
            pageZoom: state.pageZoom,
            isVisible: true
        )
    }

    func setBrowserLayout(open: Bool, browserOnLeft: Bool) {
        let targetCollapsed = !open
        let sideChanged = (isBrowserOnLeft != browserOnLeft)
        let collapseChanged = (isBrowserCollapsed != targetCollapsed)
        guard sideChanged || collapseChanged else { return }

        if sideChanged {
            isBrowserOnLeft = browserOnLeft
            dividerRatio = min(max(1.0 - dividerRatio, 0.15), 0.85)
            mutateCurrentTabState { tab in
                tab.dividerRatio = Double(dividerRatio)
            }
            onDividerRatioChanged?(dividerRatio)
        }
        isBrowserCollapsed = targetCollapsed

        isApplyingLayout = true
        if isBrowserCollapsed {
            splitView.subviews = [terminalContainerVC.view]
        } else {
            splitView.subviews = isBrowserOnLeft ? [browserPane.view, terminalContainerVC.view] : [terminalContainerVC.view, browserPane.view]
        }
        isApplyingLayout = false

        applyFrames()
        if isBrowserCollapsed {
            terminalSurface.focus()
        }
        onLayoutStateChanged?(isBrowserOnLeft, isBrowserCollapsed)
    }

    func applyBrowserEvent(_ event: BrowserWatchEvent) {
        // Other windows' layout reports update the bridge's server cache
        // only. Never turn them into a visible or pending tab command.
        guard event.action != "sync" else { return }
        let state = event.browser
        let workspace = state.workspaceID ?? ""
        let lastAppliedBrowserRevision = max(snapshotRevision, appliedBrowserRevisions[workspace] ?? 0)
        if event.event == "snapshot" {
            LinkOpenLog.log("server.browser_event", [
                "event": .id("snapshot"), "ws": .id(state.workspaceID), "open": .bool(state.open),
                "rev": .int(state.revision), "applied_rev": .int(lastAppliedBrowserRevision),
                "current_ws": .id(currentBrowserContext?.workspaceID),
            ])
            snapshotRevision = max(snapshotRevision, state.revision)
            lastAppliedReloadSeq = max(lastAppliedReloadSeq, state.reloadSeq)
            return
        }
        if state.revision > 0 && state.revision < lastAppliedBrowserRevision {
            LinkOpenLog.log("server.browser_event.skip", [
                "reason": .id("stale_revision"), "rev": .int(state.revision),
                "applied_rev": .int(lastAppliedBrowserRevision), "ws": .id(state.workspaceID),
            ])
            return
        }
        LinkOpenLog.log("server.browser_event", [
            "event": .id(event.event), "action": .id(event.action), "ws": .id(state.workspaceID),
            "open": .bool(state.open), "rev": .int(state.revision),
            "applied_rev": .int(lastAppliedBrowserRevision),
            "current_ws": .id(currentBrowserContext?.workspaceID),
        ])
        if state.revision > 0 {
            appliedBrowserRevisions[workspace] = state.revision
        }

        let effectiveURL: String
        if let targetWS = state.workspaceID, !targetWS.isEmpty, let byWS = state.workspaceURLs {
            effectiveURL = byWS[targetWS] ?? ""
        } else {
            effectiveURL = state.url
        }

        let action = event.action ?? ""
        // Side and reload carry a snapshot, not an instruction to open or close.
        let requestedOpen: Bool? = action == "side" || action == "reload" ? nil : state.open
        let requestedLeft: Bool? = action == "reload" ? nil : state.side.lowercased() == "left"

        if let targetWS = state.workspaceID, !targetWS.isEmpty {
            let currentWS = currentBrowserContext?.workspaceID ?? ""
            if currentWS.isEmpty || targetWS != currentWS {
                var merged = pendingWorkspaceBrowserUpdates[targetWS] ?? PendingWorkspaceBrowserUpdate()
                if let requestedOpen { merged.open = requestedOpen }
                if let requestedLeft { merged.browserOnLeft = requestedLeft }
                if !effectiveURL.isEmpty, action == "open" || action == "url" {
                    merged.url = effectiveURL
                    merged.action = action
                }
                if action == "reload" { merged.reloadSeq = state.reloadSeq }
                pendingWorkspaceBrowserUpdates[targetWS] = merged
                publishBrowserOpen()
                if !currentWS.isEmpty {
                    LinkOpenLog.log("server.browser_event.pending", ["ws": .id(targetWS), "current_ws": .id(currentWS), "open": .bool(merged.open), "url": .link(merged.url)])
                    return
                }
            }
        }

        let open = requestedOpen ?? !isBrowserCollapsed
        let targetLeft = requestedLeft ?? isBrowserOnLeft
        let wasCollapsed = isBrowserCollapsed
        let logURL: String? = (action == "open" || action == "url") ? effectiveURL : nil
        LinkOpenLog.log("server.browser_event.apply", [
            "ws": .id(currentBrowserContext?.workspaceID), "open": .bool(open),
            "was_collapsed": .bool(wasCollapsed), "collapsed": .bool(!open),
            "action": .id(action), "url": .link(logURL),
        ])
        setBrowserLayout(open: open, browserOnLeft: targetLeft)

        mutateCurrentTabState { tab in
            tab.open = open
            tab.browserOnLeft = targetLeft
            if !effectiveURL.isEmpty, action == "open" || action == "url" {
                tab.url = effectiveURL
            }
        }

        if !effectiveURL.isEmpty, action == "open" || action == "url" {
            if open || action == "url" {
                browserPane.openURL(effectiveURL, inNewTab: action == "open", persistToWorkspace: false)
            }
        } else if open && wasCollapsed {
            activateVisibleBrowserForCurrentContext()
        }
        if action == "reload", state.reloadSeq > lastAppliedReloadSeq {
            lastAppliedReloadSeq = state.reloadSeq
            if open { browserPane.reloadPage() }
        }
    }

    func swapPanes() {
        isBrowserOnLeft.toggle()
        isBrowserCollapsed = false
        dividerRatio = min(max(1.0 - dividerRatio, 0.15), 0.85)
        mutateCurrentTabState { tab in
            tab.open = true
            tab.browserOnLeft = isBrowserOnLeft
            tab.dividerRatio = Double(dividerRatio)
        }
        onDividerRatioChanged?(dividerRatio)

        isApplyingLayout = true
        splitView.subviews = isBrowserOnLeft ? [browserPane.view, terminalContainerVC.view] : [terminalContainerVC.view, browserPane.view]
        isApplyingLayout = false
        applyFrames()
        activateVisibleBrowserForCurrentContext()
        onLayoutStateChanged?(isBrowserOnLeft, isBrowserCollapsed)
        onBrowserLayoutCommand?(isBrowserOnLeft, isBrowserCollapsed)
    }

    func toggleBrowserPane() {
        LinkOpenLog.log("split.toggle", ["ws": .id(currentBrowserContext?.workspaceID), "collapse": .bool(!isBrowserCollapsed)])
        isBrowserCollapsed.toggle()
        mutateCurrentTabState { tab in
            tab.open = !isBrowserCollapsed
            tab.browserOnLeft = isBrowserOnLeft
        }
        applyFrames()
        if isBrowserCollapsed {
            terminalSurface.focus()
        } else {
            activateVisibleBrowserForCurrentContext()
        }
        onLayoutStateChanged?(isBrowserOnLeft, isBrowserCollapsed)
        onBrowserLayoutCommand?(isBrowserOnLeft, isBrowserCollapsed)
    }

    func openURLInBrowser(_ rawURL: String, inNewTab: Bool = true) {
        guard let normalized = URLNormalizer.normalize(rawURL) else {
            LinkOpenLog.log("split.open_url", ["result": .id("normalize_failed"), "raw": .link(rawURL)])
            return
        }
        let wasCollapsed = isBrowserCollapsed
        LinkOpenLog.log("split.open_url", [
            "url": .link(normalized), "was_collapsed": .bool(wasCollapsed), "ws": .id(currentBrowserContext?.workspaceID),
            "key": .id(currentBrowserContext?.key), "new_tab": .bool(inNewTab),
        ])
        isBrowserCollapsed = false
        mutateCurrentTabState { tab in
            tab.open = true
            tab.browserOnLeft = isBrowserOnLeft
            tab.url = normalized
        }
        if wasCollapsed {
            applyFrames()
            onLayoutStateChanged?(isBrowserOnLeft, isBrowserCollapsed)
        }
        browserPane.openURL(normalized, inNewTab: inNewTab)
        onManualURLOpened?(isBrowserOnLeft, normalized)
    }

    func collapseBrowserPane() {
        guard !isBrowserCollapsed else { return }
        LinkOpenLog.log("split.collapse", ["ws": .id(currentBrowserContext?.workspaceID)])
        isBrowserCollapsed = true
        mutateCurrentTabState { tab in
            tab.open = false
            tab.url = ""
            tab.browserOnLeft = isBrowserOnLeft
        }
        applyFrames()
        terminalSurface.focus()
        onLayoutStateChanged?(isBrowserOnLeft, isBrowserCollapsed)
        onBrowserLayoutCommand?(isBrowserOnLeft, isBrowserCollapsed)
    }

    /// Whether the keys belong to the browser: it holds them, or AppKit dropped
    /// them on the window while its page changed and it is taking them back.
    private var browserHoldsKeys: Bool {
        guard !isBrowserCollapsed else { return false }
        if responderSide == .browser { return true }
        guard lastKeySide == .browser, let window = view.window else { return false }
        return BrowserPaneViewController.keysDropped(in: window)
    }

    /// ⌘W. Someone typing in the terminal did not mean to close a page, so only
    /// a focused browser loses a tab; from the terminal nothing happens.
    @discardableResult
    func closeBrowserTabIfFocused() -> Bool {
        guard browserHoldsKeys else { return false }
        closeActiveBrowserTabOrCollapse()
        return true
    }

    func closeActiveBrowserTabOrCollapse() {
        guard !isBrowserCollapsed else { return }
        if !browserPane.closeActiveBrowserTab() {
            collapseBrowserPane()
        }
    }

    func openNewBrowserTab() {
        let wasCollapsed = isBrowserCollapsed
        if wasCollapsed {
            isBrowserCollapsed = false
            mutateCurrentTabState { tab in
                tab.open = true
                tab.browserOnLeft = isBrowserOnLeft
            }
            applyFrames()
            activateVisibleBrowserForCurrentContext()
        }

        if wasCollapsed && browserPane.isOnlyBlankTabInCurrentContext {
            browserPane.focusURLBar()
        } else {
            browserPane.openNewBlankTab()
        }

        if wasCollapsed {
            onLayoutStateChanged?(isBrowserOnLeft, isBrowserCollapsed)
            onBrowserLayoutCommand?(isBrowserOnLeft, isBrowserCollapsed)
        }
    }

    @discardableResult
    func reopenClosedBrowserTab() -> Bool {
        guard browserPane.hasClosedTabsInCurrentContext else { return false }
        let wasCollapsed = isBrowserCollapsed
        if wasCollapsed {
            isBrowserCollapsed = false
            mutateCurrentTabState { tab in
                tab.open = true
                tab.browserOnLeft = isBrowserOnLeft
            }
            applyFrames()
            activateVisibleBrowserForCurrentContext()
        }

        guard browserPane.reopenLastClosedTab() else { return false }

        if wasCollapsed {
            onLayoutStateChanged?(isBrowserOnLeft, isBrowserCollapsed)
            onBrowserLayoutCommand?(isBrowserOnLeft, isBrowserCollapsed)
        }
        return true
    }

    func showBrowserPane() {
        guard isBrowserCollapsed else { return }
        isBrowserCollapsed = false
        mutateCurrentTabState { tab in
            tab.open = true
            tab.browserOnLeft = isBrowserOnLeft
        }
        applyFrames()
        activateVisibleBrowserForCurrentContext()
        onLayoutStateChanged?(isBrowserOnLeft, isBrowserCollapsed)
        onBrowserLayoutCommand?(isBrowserOnLeft, isBrowserCollapsed)
    }

    func focusURLBar() {
        if isBrowserCollapsed {
            isBrowserCollapsed = false
            mutateCurrentTabState { tab in
                tab.open = true
                tab.browserOnLeft = isBrowserOnLeft
            }
            applyFrames()
            activateVisibleBrowserForCurrentContext()
            onLayoutStateChanged?(isBrowserOnLeft, isBrowserCollapsed)
            onBrowserLayoutCommand?(isBrowserOnLeft, isBrowserCollapsed)
        }
        browserPane.focusURLBar()
    }

    func focusTerminal() {
        terminalSurface.focus()
    }

    func performZoomAction(_ action: BrowserZoomAction) {
        if !isBrowserCollapsed,
           let responderView = view.window?.firstResponder as? NSView,
           responderView.isDescendant(of: browserPane.view) {
            switch action {
            case .zoomIn:
                browserPane.zoomInBrowser()
            case .zoomOut:
                browserPane.zoomOutBrowser()
            case .reset:
                browserPane.resetBrowserZoom()
            }
            return
        }
        if let ghostty = terminalSurface as? GhosttyTerminalSurface {
            ghostty.performFontZoomAction(action)
        }
    }
}

/// A thin accent frame over a pane that never takes clicks.
final class PaneFocusBorderView: NSView {
    static let width: CGFloat = 2

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.borderWidth = Self.width
        isHidden = true
        autoresizingMask = [.width, .height]
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.borderColor = NSColor.controlAccentColor.cgColor
    }

    func show(_ visible: Bool, on pane: NSView) {
        if visible {
            // Stay above pages and viewers the pane adds later.
            if superview !== pane || pane.subviews.last !== self {
                pane.addSubview(self, positioned: .above, relativeTo: nil)
            }
            frame = pane.bounds
            needsDisplay = true
        }
        isHidden = !visible
    }
}
