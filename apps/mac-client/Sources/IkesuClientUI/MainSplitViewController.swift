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

    private(set) var terminalContainerVC: TerminalContainerViewController!
    private(set) var isBrowserOnLeft: Bool
    private var dividerRatio: CGFloat
    private(set) var isBrowserCollapsed: Bool
    private(set) var currentBrowserContext: BrowserTabContext?
    private var inMemoryTabStates: [String: TabBrowserState] = [:]
    private var isApplyingLayout = false
    private var lastAppliedSize: NSSize = .zero
    private var lastAppliedBrowserRevision: UInt64 = 0
    private var lastAppliedReloadSeq: UInt64 = 0

    var onLayoutStateChanged: ((_ isBrowserOnLeft: Bool, _ isBrowserCollapsed: Bool) -> Void)?
    var onManualLayoutChanged: ((_ isBrowserOnLeft: Bool, _ isBrowserCollapsed: Bool) -> Void)?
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
            self?.collapseBrowserPane()
        }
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

    // MARK: - Per-(space × tab) State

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
            preferencesStore.updateTabBrowserState(for: contextKey, mutate)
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

    func switchBrowserContext(_ context: BrowserTabContext) {
        currentBrowserContext = context
        let state = tabState(for: context.key)

        if let storedRatio = state.dividerRatio, storedRatio.isFinite {
            dividerRatio = CGFloat(min(max(storedRatio, 0.15), 0.85))
        } else {
            dividerRatio = state.browserOnLeft ? 0.48 : 0.52
        }

        let targetCollapsed = !state.open
        let targetLeft = state.browserOnLeft
        let layoutChanged = (isBrowserCollapsed != targetCollapsed) || (isBrowserOnLeft != targetLeft)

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
        let state = event.browser
        if event.event == "snapshot" {
            lastAppliedBrowserRevision = max(lastAppliedBrowserRevision, state.revision)
            lastAppliedReloadSeq = max(lastAppliedReloadSeq, state.reloadSeq)
            return
        }
        if state.revision > 0 && state.revision < lastAppliedBrowserRevision {
            return
        }
        if state.revision > 0 {
            lastAppliedBrowserRevision = state.revision
        }

        if let targetWS = state.workspaceID, !targetWS.isEmpty,
           let currentWS = currentBrowserContext?.workspaceID, !currentWS.isEmpty,
           targetWS != currentWS {
            return
        }

        let effectiveURL: String
        if let targetWS = state.workspaceID, !targetWS.isEmpty, let byWS = state.workspaceURLs {
            effectiveURL = byWS[targetWS] ?? ""
        } else {
            effectiveURL = state.url
        }

        let wasCollapsed = isBrowserCollapsed
        let targetLeft = state.side.lowercased() == "left"
        setBrowserLayout(open: state.open, browserOnLeft: targetLeft)

        let action = event.action ?? ""
        mutateCurrentTabState { tab in
            tab.open = state.open
            tab.browserOnLeft = targetLeft
            if !effectiveURL.isEmpty, action == "open" || action == "url" {
                tab.url = effectiveURL
            }
        }

        if !effectiveURL.isEmpty, action == "open" || action == "url" {
            if state.open || action == "url" {
                browserPane.openURL(effectiveURL, inNewTab: action == "open", persistToWorkspace: false)
            }
        } else if state.open && wasCollapsed {
            activateVisibleBrowserForCurrentContext()
        }
        if state.reloadSeq > lastAppliedReloadSeq {
            lastAppliedReloadSeq = state.reloadSeq
            browserPane.reloadPage()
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
        onManualLayoutChanged?(isBrowserOnLeft, isBrowserCollapsed)
    }

    func toggleBrowserPane() {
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
        onManualLayoutChanged?(isBrowserOnLeft, isBrowserCollapsed)
    }

    func openURLInBrowser(_ rawURL: String, inNewTab: Bool = true) {
        guard let normalized = URLNormalizer.normalize(rawURL) else { return }
        let wasCollapsed = isBrowserCollapsed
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
        isBrowserCollapsed = true
        mutateCurrentTabState { tab in
            tab.open = false
            tab.url = ""
            tab.browserOnLeft = isBrowserOnLeft
        }
        applyFrames()
        terminalSurface.focus()
        onLayoutStateChanged?(isBrowserOnLeft, isBrowserCollapsed)
        onManualLayoutChanged?(isBrowserOnLeft, isBrowserCollapsed)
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
            onManualLayoutChanged?(isBrowserOnLeft, isBrowserCollapsed)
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
            onManualLayoutChanged?(isBrowserOnLeft, isBrowserCollapsed)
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
        onManualLayoutChanged?(isBrowserOnLeft, isBrowserCollapsed)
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
            onManualLayoutChanged?(isBrowserOnLeft, isBrowserCollapsed)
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
