import AppKit
import IkesuClientCore
import WebKit

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

final class IkesuBrowserWebView: WKWebView {
    static let commentSelectionMenuItemIdentifier = NSUserInterfaceItemIdentifier("ikesu.commentSelection")

    var hasSelectionProvider: (() -> Bool)?
    var onCommentSelection: (() -> Void)?

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        let menuHasCopy = menu.items.contains {
            $0.identifier?.rawValue == "WKMenuItemIdentifierCopy"
        }
        guard (hasSelectionProvider?() ?? false) || menuHasCopy else { return }
        let item = NSMenuItem(
            title: "💬 選択部分にコメント...",
            action: #selector(handleCommentSelectionMenuItem(_:)),
            keyEquivalent: ""
        )
        item.identifier = Self.commentSelectionMenuItemIdentifier
        item.target = self
        menu.insertItem(NSMenuItem.separator(), at: 0)
        menu.insertItem(item, at: 0)
    }

    @objc private func handleCommentSelectionMenuItem(_ sender: Any?) {
        onCommentSelection?()
    }
}

final class BrowserPaneRootView: NSView {
    var onZoomAction: ((BrowserZoomAction) -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              let responderView = window?.firstResponder as? NSView,
              responderView === self || responderView.isDescendant(of: self) else {
            return super.performKeyEquivalent(with: event)
        }

        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if let action = BrowserZoomPolicy.action(
            characters: event.characters,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            hasCommand: mods.contains(.command),
            hasControl: mods.contains(.control),
            hasOption: mods.contains(.option),
            hasShift: mods.contains(.shift),
            keyCode: event.keyCode
        ) {
            onZoomAction?(action)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

enum BrowserDownloadPolicy {
    /// Returns a safe, non-colliding destination URL inside `directory`.
    static func uniqueDestinationURL(
        in directory: URL,
        suggestedFilename: String,
        fileManager: FileManager = .default
    ) -> URL {
        let baseName = URL(fileURLWithPath: suggestedFilename).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitized = (baseName.isEmpty || baseName == "." || baseName == "..") ? "download" : baseName

        let candidate = directory.appendingPathComponent(sanitized)
        if !fileManager.fileExists(atPath: candidate.path) {
            return candidate
        }

        let ext = candidate.pathExtension
        let stem = ext.isEmpty ? sanitized : String(sanitized.dropLast(ext.count + 1))
        for index in 1...999 {
            let numbered = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            let next = directory.appendingPathComponent(numbered)
            if !fileManager.fileExists(atPath: next.path) {
                return next
            }
        }
        return directory.appendingPathComponent("\(UUID().uuidString)-\(sanitized)")
    }

    /// Ignores benign WebKit cancellations and download policy handoffs (e.g. WebKitErrorDomain 102).
    static func shouldIgnoreNavigationError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return true
        }
        if nsError.domain == "WebKitErrorDomain" && (nsError.code == 102 || nsError.code == 204) {
            return true
        }
        return false
    }
}

enum BrowserLinkNavigationAction: Equatable {
    case allowInWebView
    case loadInCurrentTab
    case openInNewTab
}

enum BrowserLinkNavigationPolicy {
    static func decide(
        isLinkActivated: Bool,
        hasTargetFrame: Bool,
        isCommandPressed: Bool,
        isMiddleClick: Bool,
        isFileURL: Bool
    ) -> BrowserLinkNavigationAction {
        if isCommandPressed || isMiddleClick {
            return isLinkActivated || !hasTargetFrame ? .openInNewTab : .allowInWebView
        }
        if !hasTargetFrame {
            return .loadInCurrentTab
        }
        if isLinkActivated && isFileURL {
            return .loadInCurrentTab
        }
        return .allowInWebView
    }
}

final class BrowserPaneViewController: NSViewController, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler, NSTextFieldDelegate, NSPopoverDelegate {
    private static let selectionHandlerName = "ikesuSelection"

    private let urlStore: WorkspaceURLStore
    private let initialURLString: String?
    private let theme: IkesuTheme
    private let initialPageZoom: Double
    private var currentWorkspaceID: String?
    private var currentContextKey: String?
    private var loadedContextKey: String?

    var onRequestRefreshPanes: (() -> Void)?
    var onSendReviewTextToPane: ((_ paneID: String, _ text: String, _ completion: @escaping (Bool, String) -> Void) -> Void)?
    var onPageZoomChanged: ((Double) -> Void)?
    var onContextURLChanged: ((_ contextKey: String, _ url: String) -> Void)?
    var onAllTabsClosed: (() -> Void)?

    private final class BrowserPageTab {
        let id = UUID()
        var urlString: String
        var title: String
        var favicon: NSImage?
        var faviconSourceURL: String = ""
        let webView: WKWebView

        init(urlString: String = "", title: String = "新しいタブ", webView: WKWebView) {
            self.urlString = urlString
            self.title = title
            self.webView = webView
        }
    }

    private struct ClosedBrowserTab {
        let urlString: String
        let title: String
        let insertionIndex: Int
    }

    private static let maxClosedTabsPerContext = 25

    struct BrowserPinnedComment: Equatable {
        let comment: BrowserReviewComment
        var isSent: Bool
        var number: Int
    }

    let backButton = NSButton(title: "◀", target: nil, action: nil)
    let forwardButton = NSButton(title: "▶", target: nil, action: nil)
    let reloadButton = NSButton(title: "↻", target: nil, action: nil)
    let commentModeButton = NSButton()
    let urlField = NSTextField()
    let zoomResetButton = NSButton(title: "100%", target: nil, action: nil)
    let openExternalButton = NSButton()
    let selectionCommentButton = NSButton(title: "💬 コメント", target: nil, action: nil)

    private(set) var isCommentModeEnabled = false
    private(set) var pinnedComments: [BrowserPinnedComment] = []
    private var nextPinNumber = 1

    private let tabBarContainer = NSView()
    private let tabBarScrollView = NSScrollView()
    let tabBarStack = NSStackView()
    private let newTabButton = NSButton(title: "+", target: nil, action: nil)
    private let webViewContainer = NSView()

    private var tabsByContext: [String: [BrowserPageTab]] = [:]
    private var activeTabIndexByContext: [String: Int] = [:]
    private var closedTabsByContext: [String: [ClosedBrowserTab]] = [:]
    private var faviconCache: [String: NSImage] = [:]
    private var activeDownloads: [ObjectIdentifier: URL] = [:]

    private(set) var webView: WKWebView!
    let commentTray: BrowserCommentTrayView

    var browserTabCount: Int {
        currentContextTabs().count
    }

    var browserTabURLs: [String] {
        currentContextTabs().map(\.urlString)
    }

    var hasClosedTabsInCurrentContext: Bool {
        !(closedTabsByContext[contextBucketKey()] ?? []).isEmpty
    }

    var isOnlyBlankTabInCurrentContext: Bool {
        let tabs = currentContextTabs()
        return tabs.count == 1 && tabs[0].urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private(set) var queuedComments: [BrowserReviewComment] = []
    private(set) var activeTabPanes: [TabPaneTarget] = []
    private var selectedTargetPaneID: String?
    private var currentSelection: BrowserSelectionContext?
    private var currentSelectionViewportRect: CGRect?
    private var webViewHasSelection = false
    private var commentPopover: NSPopover?
    private var videoViewerOriginalURLByWebView: [ObjectIdentifier: URL] = [:]
    private var videoViewerTempFiles: [ObjectIdentifier: URL] = [:]
    private var renderedDocOriginalURLByWebView: [ObjectIdentifier: URL] = [:]
    private var renderedDocTempFiles: [ObjectIdentifier: URL] = [:]
    private weak var activePopoverVC: BrowserCommentPopoverViewController?

    var isCommentPopoverOpen: Bool {
        activePopoverVC != nil
    }

    init(
        urlStore: WorkspaceURLStore,
        initialURLString: String?,
        theme: IkesuTheme = IkesuThemeLoader.palette(named: "tokyo-night"),
        initialPageZoom: Double = BrowserZoomPolicy.defaultZoom
    ) {
        self.urlStore = urlStore
        self.initialURLString = initialURLString
        self.theme = theme
        self.initialPageZoom = BrowserZoomPolicy.clamped(initialPageZoom)
        self.commentTray = BrowserCommentTrayView(theme: theme)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        for tabs in tabsByContext.values {
            for tab in tabs {
                tab.webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.selectionHandlerName)
            }
        }
    }

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let ucc = config.userContentController
        ucc.add(WeakScriptMessageHandler(self), name: Self.selectionHandlerName)
        ucc.addUserScript(WKUserScript(
            source: Self.selectionBridgeScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))

        let wv = IkesuBrowserWebView(frame: .zero, configuration: config)
        wv.hasSelectionProvider = { [weak self] in
            self?.webViewHasSelection ?? false
        }
        wv.onCommentSelection = { [weak self] in
            self?.openCommentDialogForSelectedTextFromContextMenu()
        }
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.isInspectable = true
        wv.allowsMagnification = true
        wv.setValue(false, forKey: "drawsBackground")
        wv.pageZoom = webView?.pageZoom ?? CGFloat(initialPageZoom)
        wv.translatesAutoresizingMaskIntoConstraints = false
        wv.setContentHuggingPriority(.init(1), for: .horizontal)
        wv.setContentHuggingPriority(.init(1), for: .vertical)
        wv.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        wv.setContentCompressionResistancePriority(.init(1), for: .vertical)
        return wv
    }

    private func contextBucketKey() -> String {
        if let key = currentContextKey, !key.isEmpty {
            return key
        }
        if let ws = currentWorkspaceID, !ws.isEmpty {
            return ws
        }
        return "__default__"
    }

    private func currentContextTabs() -> [BrowserPageTab] {
        tabsByContext[contextBucketKey()] ?? []
    }

    private func activeTab() -> BrowserPageTab? {
        let key = contextBucketKey()
        guard let tabs = tabsByContext[key], !tabs.isEmpty else { return nil }
        let idx = min(max(activeTabIndexByContext[key] ?? 0, 0), tabs.count - 1)
        return tabs[idx]
    }

    private func attachWebView(_ wv: WKWebView) {
        guard wv.superview !== webViewContainer else { return }
        webViewContainer.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: webViewContainer.topAnchor),
            wv.leadingAnchor.constraint(equalTo: webViewContainer.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: webViewContainer.trailingAnchor),
            wv.bottomAnchor.constraint(equalTo: webViewContainer.bottomAnchor)
        ])
    }

    private func ensureContextHasTab() -> BrowserPageTab {
        let key = contextBucketKey()
        if let existing = activeTab() {
            return existing
        }
        let wv = makeWebView()
        let tab = BrowserPageTab(webView: wv)
        tabsByContext[key] = [tab]
        activeTabIndexByContext[key] = 0
        attachWebView(wv)
        showActiveTab()
        return tab
    }

    private func showActiveTab() {
        let active = activeTab()
        for tabs in tabsByContext.values {
            for tab in tabs {
                tab.webView.isHidden = (tab.id != active?.id)
            }
        }
        if let active {
            attachWebView(active.webView)
            webView = active.webView
            urlField.stringValue = active.urlString
            backButton.isEnabled = active.webView.canGoBack
            forwardButton.isEnabled = active.webView.canGoForward
            updateZoomBadge()
            syncCommentModeToWebView(active.webView)
            syncPinnedCommentsToWebView(active.webView)
        }
        rebuildTabBar()
    }

    private func tabDisplayTitle(for tab: BrowserPageTab) -> String {
        let trimmedTitle = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty && trimmedTitle != "新しいタブ" {
            return trimmedTitle
        }
        if let url = URL(string: tab.urlString) {
            if url.isFileURL {
                return url.lastPathComponent
            }
            if let host = url.host, !host.isEmpty {
                return host
            }
        }
        return tab.urlString.isEmpty ? "新しいタブ" : tab.urlString
    }

    private func fallbackFavicon(for tab: BrowserPageTab) -> NSImage {
        let symbolName: String
        if let url = URL(string: tab.urlString), url.isFileURL {
            symbolName = "doc.text"
        } else {
            symbolName = "globe"
        }
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) ?? NSImage(size: NSSize(width: 14, height: 14))
        img.isTemplate = true
        return img
    }

    private func fetchFavicon(for tab: BrowserPageTab) {
        guard let pageURL = tab.webView.url ?? URL(string: tab.urlString) else { return }
        if pageURL.isFileURL || pageURL.scheme == "about" {
            tab.favicon = nil
            tab.faviconSourceURL = ""
            rebuildTabBar()
            return
        }
        guard pageURL.scheme == "http" || pageURL.scheme == "https" else { return }

        let js = """
        (() => {
          const selectors = [
            'link[rel="icon"]',
            'link[rel="shortcut icon"]',
            'link[rel~="icon"]',
            'link[rel="apple-touch-icon"]'
          ];
          for (const sel of selectors) {
            const el = document.querySelector(sel);
            if (el && el.href) return el.href;
          }
          return '';
        })()
        """
        let fallbackIco: String
        if let scheme = pageURL.scheme, let host = pageURL.host {
            let portPart = pageURL.port.map { ":\($0)" } ?? ""
            fallbackIco = "\(scheme)://\(host)\(portPart)/favicon.ico"
        } else {
            fallbackIco = ""
        }

        tab.webView.evaluateJavaScript(js) { [weak self, weak tab] result, _ in
            guard let self, let tab else { return }
            let found = (result as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let iconURLStr = found.isEmpty ? fallbackIco : found
            guard !iconURLStr.isEmpty else { return }
            if tab.faviconSourceURL == iconURLStr && tab.favicon != nil {
                return
            }
            tab.faviconSourceURL = iconURLStr

            if let cached = self.faviconCache[iconURLStr] {
                tab.favicon = cached
                self.rebuildTabBar()
                return
            }

            // Handle inline data:image/... favicons directly.
            if iconURLStr.hasPrefix("data:"), let dataURL = URL(string: iconURLStr),
               let data = try? Data(contentsOf: dataURL),
               let img = NSImage(data: data), img.size.width > 0 {
                img.size = NSSize(width: 14, height: 14)
                self.faviconCache[iconURLStr] = img
                tab.favicon = img
                self.rebuildTabBar()
                return
            }

            guard let iconURL = URL(string: iconURLStr) else { return }
            let task = URLSession.shared.dataTask(with: iconURL) { [weak self, weak tab] data, response, _ in
                guard let data, !data.isEmpty else { return }
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    return
                }
                guard let img = NSImage(data: data), img.size.width > 0 else { return }
                img.size = NSSize(width: 14, height: 14)
                DispatchQueue.main.async {
                    guard let self, let tab else { return }
                    self.faviconCache[iconURLStr] = img
                    if tab.faviconSourceURL == iconURLStr {
                        tab.favicon = img
                        self.rebuildTabBar()
                    }
                }
            }
            task.resume()
        }
    }

    private func rebuildTabBar() {
        for sub in tabBarStack.arrangedSubviews {
            tabBarStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
        let key = contextBucketKey()
        let tabs = tabsByContext[key] ?? []
        let activeIdx = activeTabIndexByContext[key] ?? 0

        for (idx, tab) in tabs.enumerated() {
            let isActive = (idx == activeIdx)
            let pill = NSView()
            pill.wantsLayer = true
            pill.layer?.cornerRadius = 5
            pill.layer?.backgroundColor = (isActive ? theme.surface.nsColor : theme.chromeBG.nsColor).cgColor
            pill.layer?.borderWidth = isActive ? 1 : 0.5
            pill.layer?.borderColor = (isActive ? theme.accent.nsColor : theme.divider.nsColor).cgColor
            pill.translatesAutoresizingMaskIntoConstraints = false

            let iconView = NSImageView()
            iconView.image = tab.favicon ?? fallbackFavicon(for: tab)
            iconView.imageScaling = .scaleProportionallyDown
            iconView.contentTintColor = isActive ? theme.text.nsColor : theme.subtle.nsColor
            iconView.translatesAutoresizingMaskIntoConstraints = false

            let titleBtn = NSButton(title: tabDisplayTitle(for: tab), target: self, action: #selector(selectBrowserTabTapped(_:)))
            titleBtn.tag = idx
            titleBtn.isBordered = false
            titleBtn.font = .systemFont(ofSize: 11, weight: isActive ? .semibold : .regular)
            titleBtn.contentTintColor = isActive ? theme.text.nsColor : theme.subtle.nsColor
            titleBtn.lineBreakMode = .byTruncatingTail
            titleBtn.toolTip = tab.urlString.isEmpty ? tabDisplayTitle(for: tab) : tab.urlString
            titleBtn.translatesAutoresizingMaskIntoConstraints = false

            let closeBtn = NSButton(title: "×", target: self, action: #selector(closeBrowserTabTapped(_:)))
            closeBtn.tag = idx
            closeBtn.isBordered = false
            closeBtn.font = .systemFont(ofSize: 11, weight: .bold)
            closeBtn.contentTintColor = theme.subtle.nsColor
            closeBtn.toolTip = "タブを閉じる"
            closeBtn.translatesAutoresizingMaskIntoConstraints = false

            pill.addSubview(iconView)
            pill.addSubview(titleBtn)
            pill.addSubview(closeBtn)
            NSLayoutConstraint.activate([
                pill.heightAnchor.constraint(equalToConstant: 22),
                pill.widthAnchor.constraint(lessThanOrEqualToConstant: 196),
                iconView.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 6),
                iconView.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
                iconView.widthAnchor.constraint(equalToConstant: 14),
                iconView.heightAnchor.constraint(equalToConstant: 14),
                titleBtn.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 5),
                titleBtn.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
                titleBtn.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -4),
                closeBtn.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -6),
                closeBtn.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
                closeBtn.widthAnchor.constraint(equalToConstant: 14)
            ])
            tabBarStack.addArrangedSubview(pill)
        }
    }

    @objc private func selectBrowserTabTapped(_ sender: NSButton) {
        selectBrowserTab(at: sender.tag)
    }

    @objc private func closeBrowserTabTapped(_ sender: NSButton) {
        closeBrowserTab(at: sender.tag)
    }

    @objc private func newBrowserTabTapped() {
        openNewBlankTab()
    }

    func openNewBlankTab() {
        let key = contextBucketKey()
        hideSelectionButton()
        commentPopover?.close()
        let wv = makeWebView()
        let tab = BrowserPageTab(webView: wv)
        var tabs = tabsByContext[key] ?? []
        tabs.append(tab)
        tabsByContext[key] = tabs
        activeTabIndexByContext[key] = tabs.count - 1
        attachWebView(wv)
        showActiveTab()
        loadWelcomePage()
        focusURLBar()
    }

    @discardableResult
    func reopenLastClosedTab() -> Bool {
        let key = contextBucketKey()
        guard var history = closedTabsByContext[key], let closed = history.popLast() else {
            return false
        }
        closedTabsByContext[key] = history
        hideSelectionButton()
        commentPopover?.close()

        var tabs = tabsByContext[key] ?? []
        if tabs.count == 1 && tabs[0].urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            tabs[0].title = closed.title
            activeTabIndexByContext[key] = 0
            showActiveTab()
            loadURLString(closed.urlString)
            return true
        }

        let restoredTab = BrowserPageTab(urlString: closed.urlString, title: closed.title, webView: makeWebView())
        let insertionIndex = min(max(closed.insertionIndex, 0), tabs.count)
        tabs.insert(restoredTab, at: insertionIndex)
        tabsByContext[key] = tabs
        activeTabIndexByContext[key] = insertionIndex
        attachWebView(restoredTab.webView)
        showActiveTab()
        loadURLString(closed.urlString)
        return true
    }

    func selectBrowserTab(at index: Int) {
        let key = contextBucketKey()
        guard let tabs = tabsByContext[key], index >= 0, index < tabs.count else { return }
        activeTabIndexByContext[key] = index
        hideSelectionButton()
        commentPopover?.close()
        showActiveTab()
        let currentURL = tabs[index].urlString
        if let ctxKey = currentContextKey, !currentURL.isEmpty {
            onContextURLChanged?(ctxKey, currentURL)
        }
    }

    @discardableResult
    func closeActiveBrowserTab() -> Bool {
        let key = contextBucketKey()
        guard let tabs = tabsByContext[key], !tabs.isEmpty else { return false }
        let idx = min(max(activeTabIndexByContext[key] ?? 0, 0), tabs.count - 1)
        closeBrowserTab(at: idx)
        return true
    }

    func closeBrowserTab(at index: Int) {
        let key = contextBucketKey()
        guard var tabs = tabsByContext[key], index >= 0, index < tabs.count else { return }
        hideSelectionButton()
        commentPopover?.close()
        let removed = tabs.remove(at: index)
        let closedURL = removed.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !closedURL.isEmpty {
            var history = closedTabsByContext[key] ?? []
            history.append(ClosedBrowserTab(urlString: closedURL, title: removed.title, insertionIndex: index))
            if history.count > Self.maxClosedTabsPerContext {
                history.removeFirst(history.count - Self.maxClosedTabsPerContext)
            }
            closedTabsByContext[key] = history
        }
        let removedID = ObjectIdentifier(removed.webView)
        videoViewerOriginalURLByWebView.removeValue(forKey: removedID)
        if let tmpFile = videoViewerTempFiles.removeValue(forKey: removedID) {
            try? FileManager.default.removeItem(at: tmpFile)
        }
        renderedDocOriginalURLByWebView.removeValue(forKey: removedID)
        if let tmpDoc = renderedDocTempFiles.removeValue(forKey: removedID) {
            try? FileManager.default.removeItem(at: tmpDoc)
        }
        removed.webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.selectionHandlerName)
        removed.webView.removeFromSuperview()
        if tabs.isEmpty {
            let fresh = BrowserPageTab(webView: makeWebView())
            tabs = [fresh]
            tabsByContext[key] = tabs
            activeTabIndexByContext[key] = 0
            attachWebView(fresh.webView)
            showActiveTab()
            loadWelcomePage()
            onAllTabsClosed?()
            return
        }
        tabsByContext[key] = tabs
        let prevActive = activeTabIndexByContext[key] ?? 0
        if index <= prevActive {
            activeTabIndexByContext[key] = max(0, prevActive - 1)
        }
        if (activeTabIndexByContext[key] ?? 0) >= tabs.count {
            activeTabIndexByContext[key] = tabs.count - 1
        }
        showActiveTab()
        if let ctxKey = currentContextKey, let remainingURL = activeTab()?.urlString, !remainingURL.isEmpty {
            onContextURLChanged?(ctxKey, remainingURL)
        }
    }

    override func loadView() {
        let root = BrowserPaneRootView()
        root.onZoomAction = { [weak self] action in
            self?.handleZoomAction(action)
        }
        root.wantsLayer = true
        root.layer?.backgroundColor = theme.chromeBG.nsColor.cgColor
        root.setContentHuggingPriority(.init(1), for: .horizontal)
        root.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        webViewContainer.wantsLayer = true
        webViewContainer.layer?.backgroundColor = theme.terminalBG.nsColor.cgColor
        webViewContainer.translatesAutoresizingMaskIntoConstraints = false
        webViewContainer.setContentHuggingPriority(.init(1), for: .horizontal)
        webViewContainer.setContentHuggingPriority(.init(1), for: .vertical)
        webViewContainer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        webViewContainer.setContentCompressionResistancePriority(.init(1), for: .vertical)

        tabBarContainer.translatesAutoresizingMaskIntoConstraints = false
        tabBarContainer.wantsLayer = true
        tabBarContainer.layer?.backgroundColor = theme.chromeBG.nsColor.cgColor

        tabBarStack.orientation = .horizontal
        tabBarStack.alignment = .centerY
        tabBarStack.spacing = 4
        tabBarStack.translatesAutoresizingMaskIntoConstraints = false

        let tabBarDoc = NSView()
        tabBarDoc.translatesAutoresizingMaskIntoConstraints = false
        tabBarDoc.addSubview(tabBarStack)
        NSLayoutConstraint.activate([
            tabBarStack.topAnchor.constraint(equalTo: tabBarDoc.topAnchor, constant: 2),
            tabBarStack.bottomAnchor.constraint(equalTo: tabBarDoc.bottomAnchor, constant: -2),
            tabBarStack.leadingAnchor.constraint(equalTo: tabBarDoc.leadingAnchor),
            tabBarStack.trailingAnchor.constraint(equalTo: tabBarDoc.trailingAnchor)
        ])

        tabBarScrollView.documentView = tabBarDoc
        tabBarScrollView.drawsBackground = false
        tabBarScrollView.borderType = .noBorder
        tabBarScrollView.hasHorizontalScroller = false
        tabBarScrollView.hasVerticalScroller = false
        tabBarScrollView.translatesAutoresizingMaskIntoConstraints = false

        newTabButton.bezelStyle = .rounded
        newTabButton.controlSize = .small
        newTabButton.contentTintColor = theme.text.nsColor
        newTabButton.toolTip = "新しいタブを開く"
        newTabButton.target = self
        newTabButton.action = #selector(newBrowserTabTapped)
        newTabButton.translatesAutoresizingMaskIntoConstraints = false
        newTabButton.setContentHuggingPriority(.required, for: .horizontal)

        tabBarContainer.addSubview(tabBarScrollView)
        tabBarContainer.addSubview(newTabButton)
        NSLayoutConstraint.activate([
            tabBarScrollView.leadingAnchor.constraint(equalTo: tabBarContainer.leadingAnchor, constant: 10),
            tabBarScrollView.topAnchor.constraint(equalTo: tabBarContainer.topAnchor),
            tabBarScrollView.bottomAnchor.constraint(equalTo: tabBarContainer.bottomAnchor),
            tabBarScrollView.trailingAnchor.constraint(equalTo: newTabButton.leadingAnchor, constant: -6),
            newTabButton.trailingAnchor.constraint(equalTo: tabBarContainer.trailingAnchor, constant: -10),
            newTabButton.centerYAnchor.constraint(equalTo: tabBarContainer.centerYAnchor)
        ])

        let initialTab = BrowserPageTab(webView: makeWebView())
        tabsByContext["__default__"] = [initialTab]
        activeTabIndexByContext["__default__"] = 0
        webView = initialTab.webView
        attachWebView(initialTab.webView)

        let toolbar = NSView()
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        toolbar.setContentHuggingPriority(.init(1), for: .horizontal)
        toolbar.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        backButton.bezelStyle = .rounded
        backButton.controlSize = .small
        backButton.target = self
        backButton.action = #selector(goBack)

        forwardButton.bezelStyle = .rounded
        forwardButton.controlSize = .small
        forwardButton.target = self
        forwardButton.action = #selector(goForward)

        reloadButton.bezelStyle = .rounded
        reloadButton.controlSize = .small
        reloadButton.target = self
        reloadButton.action = #selector(reloadPage)

        commentModeButton.bezelStyle = .rounded
        commentModeButton.controlSize = .small
        commentModeButton.title = ""
        commentModeButton.imagePosition = .imageOnly
        commentModeButton.toolTip = "コメントモード切替（ONのときだけ吹き出しを配置できます）"
        commentModeButton.target = self
        commentModeButton.action = #selector(toggleCommentMode)
        updateCommentModeButtonAppearance()

        urlField.placeholderString = "URL またはローカルパスを入力して Enter"
        urlField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        urlField.drawsBackground = true
        urlField.backgroundColor = theme.surface.nsColor
        urlField.textColor = theme.text.nsColor
        urlField.isEditable = true
        urlField.isBezeled = true
        urlField.bezelStyle = .roundedBezel
        urlField.cell?.usesSingleLineMode = true
        urlField.cell?.isScrollable = true
        urlField.cell?.lineBreakMode = .byTruncatingTail
        urlField.delegate = self

        zoomResetButton.bezelStyle = .rounded
        zoomResetButton.controlSize = .small
        zoomResetButton.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        zoomResetButton.contentTintColor = theme.text.nsColor
        zoomResetButton.toolTip = "ブラウザの拡大率を 100% に戻す (⌘0)"
        zoomResetButton.target = self
        zoomResetButton.action = #selector(resetBrowserZoom)
        zoomResetButton.isHidden = true
        updateZoomBadge()

        let extSym = NSImage(systemSymbolName: "arrow.up.right.square", accessibilityDescription: "外部ブラウザで開く")
        openExternalButton.image = extSym
        openExternalButton.title = ""
        openExternalButton.imagePosition = .imageOnly
        openExternalButton.toolTip = "外部ブラウザで開く"
        openExternalButton.bezelStyle = .rounded
        openExternalButton.controlSize = .small
        openExternalButton.target = self
        openExternalButton.action = #selector(openInExternalBrowser)

        let trailingControls = NSStackView(views: [zoomResetButton, openExternalButton])
        trailingControls.orientation = .horizontal
        trailingControls.alignment = .centerY
        trailingControls.spacing = 4
        trailingControls.detachesHiddenViews = true

        let toolbarItems: [NSView] = [
            backButton, forwardButton, reloadButton, commentModeButton, urlField, trailingControls
        ]
        for item in toolbarItems {
            item.translatesAutoresizingMaskIntoConstraints = false
            toolbar.addSubview(item)
        }

        for button in [backButton, forwardButton, reloadButton, commentModeButton, zoomResetButton, openExternalButton] {
            button.contentTintColor = theme.text.nsColor
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        updateCommentModeButtonAppearance()
        trailingControls.setContentHuggingPriority(.required, for: .horizontal)
        trailingControls.setContentCompressionResistancePriority(.required, for: .horizontal)
        urlField.setContentHuggingPriority(.init(1), for: .horizontal)
        urlField.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let separator = NSView()
        separator.wantsLayer = true
        separator.layer?.backgroundColor = theme.divider.nsColor.cgColor
        separator.translatesAutoresizingMaskIntoConstraints = false

        commentTray.translatesAutoresizingMaskIntoConstraints = false
        commentTray.onSendAll = { [weak self] targetPaneID in
            self?.sendAllQueuedComments(toPaneID: targetPaneID)
        }
        commentTray.onRemoveComment = { [weak self] id in
            self?.removeQueuedComment(id: id)
        }
        commentTray.onClearAll = { [weak self] in
            self?.clearAllQueuedComments()
        }
        commentTray.onSelectComment = { [weak self] item in
            self?.scrollToQueuedComment(item)
        }
        commentTray.onSelectTargetPane = { [weak self] paneID in
            self?.selectedTargetPaneID = paneID
            self?.activePopoverVC?.updateTabPanes(self?.activeTabPanes ?? [], selectedPaneID: paneID)
        }

        selectionCommentButton.isBordered = false
        selectionCommentButton.wantsLayer = true
        selectionCommentButton.font = .systemFont(ofSize: 11.5, weight: .semibold)
        selectionCommentButton.contentTintColor = theme.text.nsColor
        selectionCommentButton.attributedTitle = NSAttributedString(
            string: "💬 コメント",
            attributes: [
                .foregroundColor: theme.text.nsColor,
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold)
            ]
        )
        selectionCommentButton.layer?.backgroundColor = theme.surface.nsColor.cgColor
        selectionCommentButton.layer?.borderColor = theme.accent.nsColor.cgColor
        selectionCommentButton.layer?.borderWidth = 1.25
        selectionCommentButton.layer?.cornerRadius = 13
        selectionCommentButton.layer?.shadowColor = NSColor.black.cgColor
        selectionCommentButton.layer?.shadowOpacity = 0.28
        selectionCommentButton.layer?.shadowRadius = 6
        selectionCommentButton.layer?.shadowOffset = NSSize(width: 0, height: -2)
        selectionCommentButton.toolTip = "選択箇所にコメントを残す (⌘⇧M)"
        selectionCommentButton.target = self
        selectionCommentButton.action = #selector(floatingCommentButtonTapped)
        selectionCommentButton.isHidden = true
        selectionCommentButton.translatesAutoresizingMaskIntoConstraints = true

        root.addSubview(tabBarContainer)
        root.addSubview(toolbar)
        root.addSubview(separator)
        root.addSubview(webViewContainer)
        root.addSubview(selectionCommentButton)
        root.addSubview(commentTray)

        NSLayoutConstraint.activate([
            tabBarContainer.topAnchor.constraint(equalTo: root.topAnchor, constant: 6),
            tabBarContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tabBarContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabBarContainer.heightAnchor.constraint(equalToConstant: 26),

            toolbar.topAnchor.constraint(equalTo: tabBarContainer.bottomAnchor, constant: 4),
            toolbar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            toolbar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            toolbar.heightAnchor.constraint(equalToConstant: 28),

            backButton.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor),
            backButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            forwardButton.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: 4),
            forwardButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            reloadButton.leadingAnchor.constraint(equalTo: forwardButton.trailingAnchor, constant: 4),
            reloadButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            commentModeButton.leadingAnchor.constraint(equalTo: reloadButton.trailingAnchor, constant: 4),
            commentModeButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            urlField.leadingAnchor.constraint(equalTo: commentModeButton.trailingAnchor, constant: 8),
            urlField.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            urlField.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),

            trailingControls.leadingAnchor.constraint(equalTo: urlField.trailingAnchor, constant: 6),
            trailingControls.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
            trailingControls.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            separator.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 8),
            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),

            webViewContainer.topAnchor.constraint(equalTo: separator.bottomAnchor),
            webViewContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            webViewContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            webViewContainer.bottomAnchor.constraint(equalTo: commentTray.topAnchor),

            commentTray.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            commentTray.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            commentTray.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        if let initialURLString {
            loadURLString(initialURLString)
        } else {
            loadWelcomePage()
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        repositionFloatingCommentButton()
    }

    func switchWorkspace(_ workspace: WorkspaceItem) {
        let previousID = currentWorkspaceID
        currentWorkspaceID = workspace.workspaceID

        guard previousID != workspace.workspaceID else { return }
        if let saved = urlStore.urlString(for: workspace.workspaceID) {
            loadURLString(saved, persistToWorkspace: false)
        }
    }

    func activateContext(_ context: BrowserTabContext, savedURL: String?, pageZoom: Double, isVisible: Bool) {
        currentContextKey = context.key
        currentWorkspaceID = context.workspaceID

        guard isVisible else { return }

        if tabsByContext[context.key] != nil {
            showActiveTab()
            let clampedZoom = BrowserZoomPolicy.clamped(pageZoom)
            if abs(Double(webView.pageZoom) - clampedZoom) > 0.001 {
                webView.pageZoom = clampedZoom
                updateZoomBadge()
                repositionFloatingCommentButton()
            }
            loadedContextKey = context.key
            return
        }

        hideSelectionButton()
        commentPopover?.close()
        loadedContextKey = context.key

        _ = ensureContextHasTab()
        let clampedZoom = BrowserZoomPolicy.clamped(pageZoom)
        if abs(Double(webView.pageZoom) - clampedZoom) > 0.001 {
            webView.pageZoom = clampedZoom
            updateZoomBadge()
            repositionFloatingCommentButton()
        }

        if let savedURL, !savedURL.isEmpty {
            loadURLString(savedURL, persistToWorkspace: false)
        } else {
            urlField.stringValue = ""
            loadWelcomePage()
        }
    }

    func updateActiveTabPanes(_ panes: [TabPaneTarget]) {
        activeTabPanes = panes
        selectedTargetPaneID = TabPaneTarget.resolveTargetPaneID(preferred: selectedTargetPaneID, candidates: panes)
        commentTray.updateTabPanes(panes, selectedPaneID: selectedTargetPaneID)
        activePopoverVC?.updateTabPanes(panes, selectedPaneID: selectedTargetPaneID)
    }

    func openURL(_ raw: String, inNewTab: Bool = true, persistToWorkspace: Bool = true) {
        guard let normalized = URLNormalizer.normalize(raw), URL(string: normalized) != nil else { return }
        let key = contextBucketKey()
        var tabs = tabsByContext[key] ?? []

        // Reuse an already-open tab with the exact same URL.
        if let existingIdx = tabs.firstIndex(where: { $0.urlString == normalized }) {
            activeTabIndexByContext[key] = existingIdx
            loadedContextKey = currentContextKey
            showActiveTab()
            if persistToWorkspace {
                if let ctxKey = currentContextKey {
                    onContextURLChanged?(ctxKey, normalized)
                } else if let wsID = currentWorkspaceID {
                    urlStore.setURLString(normalized, for: wsID)
                }
            }
            return
        }

        if inNewTab, let current = activeTab(), !current.urlString.isEmpty {
            let newTab = BrowserPageTab(urlString: normalized, title: "", webView: makeWebView())
            tabs.append(newTab)
            tabsByContext[key] = tabs
            activeTabIndexByContext[key] = tabs.count - 1
            attachWebView(newTab.webView)
            showActiveTab()
        } else {
            _ = ensureContextHasTab()
        }

        loadURLString(normalized, persistToWorkspace: persistToWorkspace)
    }

    func loadURLString(_ raw: String, persistToWorkspace: Bool = true) {
        guard let normalized = URLNormalizer.normalize(raw), let url = URL(string: normalized) else { return }
        let tab = ensureContextHasTab()
        tab.urlString = normalized
        if tab.title.isEmpty || tab.title == "新しいタブ" {
            tab.title = tabDisplayTitle(for: tab)
        }
        loadedContextKey = currentContextKey
        urlField.stringValue = normalized
        rebuildTabBar()
        if persistToWorkspace {
            if let key = currentContextKey {
                onContextURLChanged?(key, normalized)
            } else if let wsID = currentWorkspaceID {
                urlStore.setURLString(normalized, for: wsID)
            }
        }
        hideSelectionButton()
        if url.isFileURL {
            loadFileInWebView(url, in: tab)
        } else {
            tab.webView.load(URLRequest(url: url))
        }
    }

    private func loadFileInWebView(_ url: URL, in tab: BrowserPageTab) {
        let wvID = ObjectIdentifier(tab.webView)
        if LocalDocumentRenderer.isVideoFile(url) {
            let html = LocalDocumentRenderer.renderVideoViewerHTML(videoURL: url, title: url.lastPathComponent)
            let tmpURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ikesu-video-viewer-\(tab.id.uuidString).html")
            do {
                try html.write(to: tmpURL, atomically: true, encoding: .utf8)
                videoViewerOriginalURLByWebView[wvID] = url
                videoViewerTempFiles[wvID] = tmpURL
                tab.webView.loadFileURL(tmpURL, allowingReadAccessTo: URL(fileURLWithPath: "/"))
                return
            } catch {
                // Fall back to direct file load if temp viewer cannot be written.
            }
        }
        videoViewerOriginalURLByWebView.removeValue(forKey: wvID)
        if let oldTmp = videoViewerTempFiles.removeValue(forKey: wvID) {
            try? FileManager.default.removeItem(at: oldTmp)
        }
        renderedDocOriginalURLByWebView.removeValue(forKey: wvID)
        if let oldDocTmp = renderedDocTempFiles.removeValue(forKey: wvID) {
            try? FileManager.default.removeItem(at: oldDocTmp)
        }
        if let html = LocalDocumentRenderer.renderFile(at: url) {
            // Load via a temporary file URL with read access so WKWebView allows local file://
            // images referenced from Markdown (loadHTMLString blocks local file resources).
            let tmpURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ikesu-doc-viewer-\(tab.id.uuidString).html")
            do {
                try html.write(to: tmpURL, atomically: true, encoding: .utf8)
                renderedDocOriginalURLByWebView[wvID] = url
                renderedDocTempFiles[wvID] = tmpURL
                tab.webView.loadFileURL(tmpURL, allowingReadAccessTo: URL(fileURLWithPath: "/"))
            } catch {
                tab.webView.loadHTMLString(html, baseURL: url)
            }
        } else {
            tab.webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    func focusURLBar() {
        view.window?.makeFirstResponder(urlField)
        urlField.selectText(nil)
        if view.window?.firstResponder !== urlField && view.window?.firstResponder !== urlField.currentEditor() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.view.window?.makeFirstResponder(self.urlField)
                self.urlField.selectText(nil)
            }
        }
    }

    @objc func reloadPage() {
        hideSelectionButton()
        if let tab = activeTab(),
           let url = URL(string: tab.urlString),
           LocalDocumentRenderer.shouldRender(url) || LocalDocumentRenderer.isVideoFile(url) {
            loadFileInWebView(url, in: tab)
            return
        }
        webView.reload()
    }

    @objc private func goBack() {
        if webView.canGoBack { webView.goBack() }
    }

    @objc private func goForward() {
        if webView.canGoForward { webView.goForward() }
    }

    @objc func openLocalFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            if response == .OK, let url = panel.url {
                self?.loadURLString(url.absoluteString)
            }
        }
    }

    @objc private func openInExternalBrowser() {
        let wvID = ObjectIdentifier(webView)
        if let original = videoViewerOriginalURLByWebView[wvID] ?? renderedDocOriginalURLByWebView[wvID] {
            NSWorkspace.shared.open(original)
        } else if let current = webView.url {
            NSWorkspace.shared.open(current)
        } else if let normalized = URLNormalizer.normalize(urlField.stringValue), let url = URL(string: normalized) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Zoom Controls

    func handleZoomAction(_ action: BrowserZoomAction) {
        switch action {
        case .zoomIn:
            zoomInBrowser()
        case .zoomOut:
            zoomOutBrowser()
        case .reset:
            resetBrowserZoom()
        }
    }

    @objc func zoomInBrowser() {
        webView.pageZoom = BrowserZoomPolicy.nextZoomIn(from: Double(webView.pageZoom))
        updateZoomBadge()
        repositionFloatingCommentButton()
        onPageZoomChanged?(Double(webView.pageZoom))
    }

    @objc func zoomOutBrowser() {
        webView.pageZoom = BrowserZoomPolicy.nextZoomOut(from: Double(webView.pageZoom))
        updateZoomBadge()
        repositionFloatingCommentButton()
        onPageZoomChanged?(Double(webView.pageZoom))
    }

    @objc func resetBrowserZoom() {
        webView.pageZoom = BrowserZoomPolicy.defaultZoom
        webView.magnification = 1.0
        updateZoomBadge()
        repositionFloatingCommentButton()
        onPageZoomChanged?(Double(webView.pageZoom))
    }

    private func updateZoomBadge() {
        let zoom = Double(webView.pageZoom)
        if abs(zoom - BrowserZoomPolicy.defaultZoom) < 0.005 {
            zoomResetButton.isHidden = true
            zoomResetButton.title = "100%"
        } else {
            zoomResetButton.title = BrowserZoomPolicy.percentLabel(for: zoom)
            zoomResetButton.isHidden = false
        }
    }

    // MARK: - Comment Mode & Selection Flow

    @objc func toggleCommentMode() {
        setCommentModeEnabled(!isCommentModeEnabled)
    }

    func setCommentModeEnabled(_ enabled: Bool) {
        isCommentModeEnabled = enabled
        updateCommentModeButtonAppearance()
        if !enabled {
            commentPopover?.close()
            commentPopover = nil
            activePopoverVC = nil
            hideSelectionButton()
        }
        for tabs in tabsByContext.values {
            for tab in tabs {
                syncCommentModeToWebView(tab.webView)
            }
        }
        if let webView {
            syncCommentModeToWebView(webView)
        }
    }

    private func updateCommentModeButtonAppearance() {
        let symbolName = isCommentModeEnabled ? "bubble.left.fill" : "bubble.left"
        let desc = isCommentModeEnabled ? "コメントモード ON" : "コメントモード OFF"
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: desc)
        img?.isTemplate = true
        commentModeButton.image = img
        commentModeButton.state = isCommentModeEnabled ? .on : .off
        commentModeButton.contentTintColor = isCommentModeEnabled ? theme.accent.nsColor : theme.text.nsColor
        commentModeButton.bezelColor = isCommentModeEnabled ? theme.accent.nsColor.withAlphaComponent(0.32) : nil
        commentModeButton.toolTip = isCommentModeEnabled
            ? "コメントモード ON（ページをクリックまたは選択して吹き出しを配置）"
            : "コメントモード OFF（ONにするとページに吹き出しコメントを配置できます）"
    }

    private func syncCommentModeToWebView(_ targetWebView: WKWebView) {
        let jsFlag = isCommentModeEnabled ? "true" : "false"
        targetWebView.evaluateJavaScript("window.__ikesuSetCommentMode && window.__ikesuSetCommentMode(\(jsFlag))", completionHandler: nil)
    }

    private func upsertPinInWebView(_ pin: BrowserPinnedComment, openBubble: Bool, targetWebView: WKWebView? = nil) {
        let wv = targetWebView ?? webView
        guard let wv else { return }
        let px = pin.comment.selection.pageX ?? 32
        let py = pin.comment.selection.pageY ?? 32
        let payload: [String: Any] = [
            "id": pin.comment.id.uuidString,
            "number": pin.number,
            "comment": pin.comment.comment,
            "quote": pin.comment.selection.quote,
            "heading": pin.comment.selection.heading ?? "",
            "pageX": px,
            "pageY": py,
            "isSent": pin.isSent,
            "open": openBubble
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        wv.evaluateJavaScript("window.__ikesuUpsertCommentPin && window.__ikesuUpsertCommentPin(\(json))", completionHandler: nil)
    }

    private func syncPinnedCommentsToWebView(_ targetWebView: WKWebView) {
        guard let currentURL = targetWebView.url?.absoluteString, !currentURL.isEmpty else { return }
        let matching = pinnedComments.filter { $0.comment.selection.pageURL == currentURL }
        for pin in matching {
            upsertPinInWebView(pin, openBubble: false, targetWebView: targetWebView)
        }
    }

    @objc private func floatingCommentButtonTapped() {
        openCommentDialogForCurrentSelection()
    }

    @objc func openCommentDialogForCurrentSelection() {
        guard isCommentModeEnabled else {
            commentTray.showStatus(
                success: false,
                message: "ツールバーの吹き出しボタンを ON にしてからコメントしてください"
            )
            return
        }
        onRequestRefreshPanes?()
        if let currentSelection {
            presentCommentPopover(for: currentSelection)
            return
        }
        captureSelectionAndPresentPopover(emptyMessage: "ページ上の任意の場所をクリックするか、テキストを選択してください")
    }

    func openCommentDialogForSelectedTextFromContextMenu() {
        onRequestRefreshPanes?()
        captureSelectionAndPresentPopover(emptyMessage: "テキストを選択してから右クリックしてください")
    }

    private func captureSelectionAndPresentPopover(emptyMessage: String) {
        webView.evaluateJavaScript("window.__ikesuCaptureSelectionNow && window.__ikesuCaptureSelectionNow()") { [weak self] result, _ in
            guard let self else { return }
            if let dict = result as? [String: Any],
               let parsed = self.parseSelectionPayload(dict, allowEmptyQuote: false) {
                self.currentSelection = parsed.context
                self.currentSelectionViewportRect = parsed.rect
                self.repositionFloatingCommentButton()
                self.presentCommentPopover(for: parsed.context)
            } else {
                self.commentTray.showStatus(
                    success: false,
                    message: emptyMessage
                )
            }
        }
    }

    private func presentCommentPopover(for selection: BrowserSelectionContext) {
        if let previous = commentPopover {
            previous.animates = false
            previous.close()
        }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self

        let popoverVC = BrowserCommentPopoverViewController(
            selection: selection,
            tabPanes: activeTabPanes,
            selectedPaneID: selectedTargetPaneID,
            theme: theme
        )
        let closeThisPopover: () -> Void = { [weak self, weak popover] in
            guard let popover else { return }
            popover.close()
            if self?.commentPopover === popover {
                self?.commentPopover = nil
                self?.activePopoverVC = nil
            }
        }
        popoverVC.onSelectTargetPane = { [weak self] paneID in
            self?.selectedTargetPaneID = paneID
            self?.commentTray.updateTabPanes(self?.activeTabPanes ?? [], selectedPaneID: paneID)
        }
        popoverVC.onCancel = {
            closeThisPopover()
        }
        popoverVC.onAddComment = { [weak self] selectionCtx, commentText in
            self?.addQueuedComment(selection: selectionCtx, commentText: commentText)
            closeThisPopover()
        }
        popoverVC.onSendNow = { [weak self] selectionCtx, commentText, targetPaneID in
            closeThisPopover()
            self?.sendSingleCommentNow(selection: selectionCtx, commentText: commentText, targetPaneID: targetPaneID)
        }

        popover.contentViewController = popoverVC

        self.commentPopover = popover
        self.activePopoverVC = popoverVC

        let anchor = anchorRectInWebView()
        let preferredEdge: NSRectEdge = webView.isFlipped ? .maxY : .minY
        popover.show(relativeTo: anchor, of: webView, preferredEdge: preferredEdge)
    }

    func popoverDidClose(_ notification: Notification) {
        // Ignore delayed close notifications from a replaced popover so the newly
        // opened popover never loses its reference (which would break Cancel / Esc).
        if let closed = notification.object as? NSPopover, closed !== commentPopover {
            return
        }
        commentPopover = nil
        activePopoverVC = nil
    }

    func anchorRectInWebView() -> NSRect {
        let bounds = webView.bounds
        guard let rect = currentSelectionViewportRect else {
            return NSRect(x: max(20, bounds.midX - 10), y: max(20, bounds.midY - 10), width: 20, height: 20)
        }
        let zoom = webView.pageZoom
        let scaledX = rect.origin.x * zoom
        let scaledY = rect.origin.y * zoom
        let scaledW = max(12, rect.width * zoom)
        let scaledH = max(12, rect.height * zoom)
        let rawY: CGFloat
        if webView.isFlipped {
            // WKWebView is flipped (origin at top-left, matching CSS viewport coordinates).
            rawY = scaledY
        } else {
            rawY = bounds.height - scaledY - scaledH
        }
        let yInWebView = max(8, min(max(8, bounds.height - scaledH - 8), rawY))
        let xInWebView = max(8, min(max(8, bounds.width - scaledW - 8), scaledX))
        return NSRect(x: xInWebView, y: yInWebView, width: scaledW, height: scaledH)
    }

    private func addQueuedComment(selection: BrowserSelectionContext, commentText: String) {
        let item = BrowserReviewComment(selection: selection, comment: commentText)
        queuedComments.append(item)
        let pin = BrowserPinnedComment(comment: item, isSent: false, number: nextPinNumber)
        nextPinNumber += 1
        pinnedComments.append(pin)
        commentTray.updateComments(queuedComments)
        commentTray.updateTabPanes(activeTabPanes, selectedPaneID: selectedTargetPaneID)

        if !selection.quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let quotedID = jsStringLiteral(item.id.uuidString) {
            webView.evaluateJavaScript("window.__ikesuHighlightPendingSelection && window.__ikesuHighlightPendingSelection(\(quotedID))", completionHandler: nil)
        } else {
            webView.evaluateJavaScript("window.__ikesuClearSelection && window.__ikesuClearSelection()", completionHandler: nil)
        }
        upsertPinInWebView(pin, openBubble: true)
        hideSelectionButton()
    }

    private func removeQueuedComment(id: UUID) {
        queuedComments.removeAll { $0.id == id }
        pinnedComments.removeAll { $0.comment.id == id }
        commentTray.updateComments(queuedComments)
        if let quotedID = jsStringLiteral(id.uuidString) {
            webView.evaluateJavaScript("window.__ikesuRemoveCommentHighlight && window.__ikesuRemoveCommentHighlight(\(quotedID))", completionHandler: nil)
            webView.evaluateJavaScript("window.__ikesuRemoveCommentPin && window.__ikesuRemoveCommentPin(\(quotedID))", completionHandler: nil)
        }
    }

    private func clearAllQueuedComments() {
        let removedIDs = Set(queuedComments.map(\.id))
        queuedComments.removeAll()
        pinnedComments.removeAll { removedIDs.contains($0.comment.id) }
        commentTray.updateComments(queuedComments)
        webView.evaluateJavaScript("window.__ikesuClearCommentHighlights && window.__ikesuClearCommentHighlights()", completionHandler: nil)
        for id in removedIDs {
            if let quotedID = jsStringLiteral(id.uuidString) {
                webView.evaluateJavaScript("window.__ikesuRemoveCommentPin && window.__ikesuRemoveCommentPin(\(quotedID))", completionHandler: nil)
            }
        }
    }

    private func scrollToQueuedComment(_ item: BrowserReviewComment) {
        if let quotedID = jsStringLiteral(item.id.uuidString) {
            webView.evaluateJavaScript("window.__ikesuScrollToComment && window.__ikesuScrollToComment(\(quotedID))", completionHandler: nil)
        }
    }

    private func sendSingleCommentNow(selection: BrowserSelectionContext, commentText: String, targetPaneID: String?) {
        guard let paneID = TabPaneTarget.resolveTargetPaneID(preferred: targetPaneID ?? selectedTargetPaneID, candidates: activeTabPanes) else {
            commentTray.showStatus(success: false, message: "送信先のペインが見つかりません")
            return
        }
        let item = BrowserReviewComment(selection: selection, comment: commentText)
        let pin = BrowserPinnedComment(comment: item, isSent: true, number: nextPinNumber)
        nextPinNumber += 1
        pinnedComments.append(pin)
        let payload = BrowserCommentPromptFormatter.format(comments: [item])
        hideSelectionButton()
        webView.evaluateJavaScript("window.__ikesuClearSelection && window.__ikesuClearSelection()", completionHandler: nil)
        upsertPinInWebView(pin, openBubble: true)

        onSendReviewTextToPane?(paneID, payload) { [weak self] ok, msg in
            guard let self else { return }
            if ok {
                self.commentTray.showStatus(success: true, message: "✅ \(paneID) へコメントを送信しました")
            } else {
                let errText = msg.isEmpty ? "\(paneID) への送信に失敗しました" : msg
                self.commentTray.showStatus(success: false, message: errText)
            }
        }
    }

    private func sendAllQueuedComments(toPaneID targetPaneID: String?) {
        guard !queuedComments.isEmpty else { return }
        guard let paneID = TabPaneTarget.resolveTargetPaneID(preferred: targetPaneID ?? selectedTargetPaneID, candidates: activeTabPanes) else {
            commentTray.showStatus(success: false, message: "送信先のペインが見つかりません")
            return
        }
        let sentIDs = Set(queuedComments.map(\.id))
        let sentCount = queuedComments.count
        let payload = BrowserCommentPromptFormatter.format(comments: queuedComments)
        commentTray.setSending(true)

        onSendReviewTextToPane?(paneID, payload) { [weak self] ok, msg in
            guard let self else { return }
            self.commentTray.setSending(false)
            if ok {
                self.queuedComments.removeAll()
                self.commentTray.updateComments(self.queuedComments)
                for i in self.pinnedComments.indices where sentIDs.contains(self.pinnedComments[i].comment.id) {
                    self.pinnedComments[i].isSent = true
                    self.upsertPinInWebView(self.pinnedComments[i], openBubble: false)
                }
                self.commentTray.showStatus(success: true, message: "✅ \(paneID) へ \(sentCount)件のコメントを送信しました")
            } else {
                let errText = msg.isEmpty ? "\(paneID) への送信に失敗しました" : msg
                self.commentTray.showStatus(success: false, message: errText)
            }
        }
    }

    private func hideSelectionButton() {
        currentSelection = nil
        currentSelectionViewportRect = nil
        selectionCommentButton.isHidden = true
    }

    private func repositionFloatingCommentButton() {
        selectionCommentButton.isHidden = true
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.selectionHandlerName,
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else {
            return
        }
        handleBridgeMessage(type: type, body: body)
    }

    func handleBridgeMessage(type: String, body: [String: Any]) {
        switch type {
        case "selection":
            guard isCommentModeEnabled else {
                hideSelectionButton()
                return
            }
            guard let parsed = parseSelectionPayload(body, allowEmptyQuote: false) else {
                hideSelectionButton()
                return
            }
            currentSelection = parsed.context
            currentSelectionViewportRect = parsed.rect
            selectionCommentButton.isHidden = true
            onRequestRefreshPanes?()
            presentCommentPopover(for: parsed.context)
        case "pin_click":
            guard isCommentModeEnabled else {
                hideSelectionButton()
                return
            }
            guard let parsed = parseSelectionPayload(body, allowEmptyQuote: true) else {
                return
            }
            currentSelection = parsed.context
            currentSelectionViewportRect = parsed.rect
            selectionCommentButton.isHidden = true
            onRequestRefreshPanes?()
            presentCommentPopover(for: parsed.context)
        case "delete_pin":
            if let idStr = body["commentId"] as? String, let uuid = UUID(uuidString: idStr) {
                removeQueuedComment(id: uuid)
            }
        case "selection_state":
            webViewHasSelection = (body["hasSelection"] as? Bool) ?? false
        case "clear":
            webViewHasSelection = false
            hideSelectionButton()
        default:
            break
        }
    }

    private func parseSelectionPayload(_ dict: [String: Any], allowEmptyQuote: Bool) -> (context: BrowserSelectionContext, rect: CGRect)? {
        let quote = (dict["quote"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !allowEmptyQuote && quote.isEmpty {
            return nil
        }
        let pageURL = (dict["pageURL"] as? String) ?? webView.url?.absoluteString ?? ""
        let pageTitle = (dict["pageTitle"] as? String) ?? ""
        let heading = (dict["heading"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selector = (dict["selector"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let before = (dict["contextBefore"] as? String)
        let after = (dict["contextAfter"] as? String)
        let pageX = (dict["pageX"] as? NSNumber)?.doubleValue
        let pageY = (dict["pageY"] as? NSNumber)?.doubleValue

        let rectDict = dict["rect"] as? [String: Any]
        let x = (rectDict?["x"] as? NSNumber)?.doubleValue ?? 16
        let y = (rectDict?["y"] as? NSNumber)?.doubleValue ?? 40
        let w = (rectDict?["width"] as? NSNumber)?.doubleValue ?? 80
        let h = (rectDict?["height"] as? NSNumber)?.doubleValue ?? 18

        let context = BrowserSelectionContext(
            quote: quote,
            pageURL: pageURL,
            pageTitle: pageTitle,
            heading: (heading?.isEmpty == false) ? heading : nil,
            selector: (selector?.isEmpty == false) ? selector : nil,
            contextBefore: before,
            contextAfter: after,
            pageX: pageX,
            pageY: pageY
        )
        return (context, CGRect(x: x, y: y, width: w, height: h))
    }

    private func jsStringLiteral(_ value: String) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - NSTextFieldDelegate & WKNavigationDelegate

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            loadURLString(urlField.stringValue)
            return true
        }
        return false
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let wvID = ObjectIdentifier(webView)
        let effectiveURLString: String?
        if let originalVideo = videoViewerOriginalURLByWebView[wvID],
           let tmpViewer = videoViewerTempFiles[wvID],
           webView.url?.standardizedFileURL == tmpViewer.standardizedFileURL {
            effectiveURLString = originalVideo.absoluteString
            populateBrowserVideoScenes(videoURL: originalVideo, into: webView)
        } else if let originalDoc = renderedDocOriginalURLByWebView[wvID],
                  let tmpDoc = renderedDocTempFiles[wvID],
                  webView.url?.standardizedFileURL == tmpDoc.standardizedFileURL {
            effectiveURLString = originalDoc.absoluteString
        } else {
            effectiveURLString = webView.url?.absoluteString
        }

        var finishedTab: BrowserPageTab?
        for tabs in tabsByContext.values {
            if let tab = tabs.first(where: { $0.webView === webView }) {
                if let current = effectiveURLString, !current.isEmpty, current != "about:blank" {
                    tab.urlString = current
                }
                if let pageTitle = webView.title?.trimmingCharacters(in: .whitespacesAndNewlines), !pageTitle.isEmpty {
                    tab.title = pageTitle
                }
                finishedTab = tab
                break
            }
        }
        rebuildTabBar()
        if let finishedTab {
            fetchFavicon(for: finishedTab)
        }
        guard webView === self.webView else { return }
        backButton.isEnabled = webView.canGoBack
        forwardButton.isEnabled = webView.canGoForward
        hideSelectionButton()
        syncCommentModeToWebView(webView)
        syncPinnedCommentsToWebView(webView)
        guard let current = effectiveURLString,
              !current.isEmpty,
              current != "about:blank",
              currentContextKey == loadedContextKey else {
            return
        }
        urlField.stringValue = current
        if let key = currentContextKey {
            onContextURLChanged?(key, current)
        } else if let wsID = currentWorkspaceID {
            urlStore.setURLString(current, for: wsID)
        }
    }

    private func populateBrowserVideoScenes(videoURL: URL, into targetWebView: WKWebView) {
        let expectedID = ObjectIdentifier(targetWebView)
        DispatchQueue.global(qos: .utility).async { [weak self, weak targetWebView] in
            let scenes = VideoSceneExtractor.extract(videoURL: videoURL) { _ in }
            var payload: [[String: Any]] = []
            payload.reserveCapacity(scenes.count)
            for item in scenes {
                guard let tiff = item.image.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.72]) else {
                    continue
                }
                payload.append([
                    "time": item.time,
                    "label": VideoSceneExtractor.formatTimestamp(item.time),
                    "dataUrl": "data:image/jpeg;base64," + jpeg.base64EncodedString()
                ])
            }
            guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
                  let jsonStr = String(data: jsonData, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                guard let self, let targetWebView,
                      self.videoViewerOriginalURLByWebView[expectedID] == videoURL else { return }
                targetWebView.evaluateJavaScript("window.__ikesuSetVideoScenes && window.__ikesuSetVideoScenes(\(jsonStr))", completionHandler: nil)
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let action = BrowserLinkNavigationPolicy.decide(
            isLinkActivated: navigationAction.navigationType == .linkActivated,
            hasTargetFrame: navigationAction.targetFrame != nil,
            isCommandPressed: navigationAction.modifierFlags.contains(.command),
            isMiddleClick: navigationAction.buttonNumber == 2,
            isFileURL: url.isFileURL
        )
        switch action {
        case .openInNewTab:
            decisionHandler(.cancel)
            openURL(url.absoluteString, inNewTab: true)
        case .loadInCurrentTab:
            decisionHandler(.cancel)
            loadURLString(url.absoluteString)
        case .allowInWebView:
            decisionHandler(.allow)
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let url = navigationAction.request.url else { return nil }
        let action = BrowserLinkNavigationPolicy.decide(
            isLinkActivated: navigationAction.navigationType == .linkActivated,
            hasTargetFrame: false,
            isCommandPressed: navigationAction.modifierFlags.contains(.command),
            isMiddleClick: navigationAction.buttonNumber == 2,
            isFileURL: url.isFileURL
        )
        switch action {
        case .openInNewTab:
            openURL(url.absoluteString, inNewTab: true)
        case .loadInCurrentTab, .allowInWebView:
            loadURLString(url.absoluteString)
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if !navigationResponse.canShowMIMEType {
            decisionHandler(.download)
            return
        }
        if let http = navigationResponse.response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased(),
           disposition.contains("attachment") {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        let downloadsDir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let destination = BrowserDownloadPolicy.uniqueDestinationURL(
            in: downloadsDir,
            suggestedFilename: suggestedFilename
        )
        activeDownloads[ObjectIdentifier(download)] = destination
        completionHandler(destination)
    }

    func downloadDidFinish(_ download: WKDownload) {
        let destination = activeDownloads.removeValue(forKey: ObjectIdentifier(download))
        if let destination {
            NSWorkspace.shared.activateFileViewerSelecting([destination])
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        activeDownloads.removeValue(forKey: ObjectIdentifier(download))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleNavigationError(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleNavigationError(error)
    }

    private func handleNavigationError(_ error: Error) {
        if BrowserDownloadPolicy.shouldIgnoreNavigationError(error) {
            return
        }
        let nsError = error as NSError
        guard currentContextKey == loadedContextKey else { return }
        let failedURL = nsError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String ?? urlField.stringValue
        loadErrorPage(urlString: failedURL, message: error.localizedDescription)
    }

    private func escapeHTML(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func loadErrorPage(urlString: String, message: String) {
        let safeURL = escapeHTML(urlString)
        let safeMessage = escapeHTML(message)
        let bg = theme.terminalBG.hexString
        let cardBG = theme.surface.hexString
        let fg = theme.text.hexString
        let subtle = theme.subtle.hexString
        let accent = theme.accent.hexString
        let html = """
        <!DOCTYPE html>
        <html lang="ja">
        <head><meta charset="utf-8"><style>
          body { font-family: -apple-system, sans-serif; margin: 36px; color: \(fg); background: \(bg); line-height: 1.6; }
          .card { background: \(cardBG); border: 1px solid \(accent); border-radius: 12px; padding: 22px; max-width: 620px; }
          h2 { margin-top: 0; font-size: 16px; }
          p { margin: 8px 0; font-size: 13px; color: \(subtle); word-break: break-all; }
          code { color: \(fg); font-family: ui-monospace, monospace; font-size: 12px; }
        </style></head>
        <body>
          <div class="card">
            <h2>ページを開けませんでした</h2>
            <p><code>\(safeURL)</code></p>
            <p>\(safeMessage)</p>
          </div>
        </body>
        </html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    private func loadWelcomePage() {
        let bg = theme.terminalBG.hexString
        let html = """
        <!DOCTYPE html>
        <html>
        <head><meta charset="utf-8"><style>
          html, body { margin: 0; padding: 0; width: 100%; height: 100%; background: \(bg); }
        </style></head>
        <body></body>
        </html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    // MARK: - Injected Selection & Highlight JS

    private static let selectionBridgeScript = #"""
    (() => {
      if (window.__ikesuSelectionBridgeInstalled) return;
      window.__ikesuSelectionBridgeInstalled = true;

      let commentModeEnabled = false;
      let mouseDownPoint = null;
      const pinStore = new Map();

      function ensureStyles() {
        if (document.getElementById('__ikesu-comment-style')) return;
        const style = document.createElement('style');
        style.id = '__ikesu-comment-style';
        style.textContent = `
          html.__ikesu-comment-mode,
          html.__ikesu-comment-mode * {
            cursor: crosshair !important;
          }
          #__ikesu-pin-layer,
          #__ikesu-pin-layer * {
            box-sizing: border-box;
            font-family: -apple-system, BlinkMacSystemFont, "Hiragino Sans", "Segoe UI", sans-serif;
          }
          #__ikesu-pin-layer {
            position: absolute;
            top: 0;
            left: 0;
            width: 0;
            height: 0;
            z-index: 2147483646;
            pointer-events: none;
          }
          .__ikesu-pin-wrap {
            position: absolute;
            pointer-events: none;
            z-index: 1;
          }
          .__ikesu-pin-wrap.--open {
            z-index: 10;
          }
          .__ikesu-pin-btn {
            position: absolute;
            left: 0;
            top: 0;
            width: 28px;
            height: 28px;
            padding: 0;
            margin: 0;
            border: 2px solid #ffffff;
            border-radius: 50% 50% 50% 4px;
            background: #3b82f6;
            color: #ffffff;
            font-size: 12px;
            font-weight: 700;
            line-height: 24px;
            text-align: center;
            box-shadow: 0 4px 12px rgba(0, 0, 0, 0.36);
            transform: translate(-3px, -100%);
            transform-origin: left bottom;
            cursor: pointer !important;
            pointer-events: auto;
            transition: transform 0.14s ease, box-shadow 0.14s ease, background-color 0.14s ease;
            user-select: none;
            -webkit-user-select: none;
          }
          .__ikesu-pin-btn:hover {
            transform: translate(-3px, -100%) scale(1.1);
            box-shadow: 0 6px 16px rgba(0, 0, 0, 0.44);
          }
          .__ikesu-pin-btn.--sent {
            background: #10b981;
          }
          .__ikesu-pin-btn.--pulse {
            box-shadow: 0 0 0 6px rgba(59, 130, 246, 0.45), 0 4px 12px rgba(0, 0, 0, 0.36);
          }
          .__ikesu-bubble {
            display: none;
            position: absolute;
            left: 32px;
            top: -32px;
            min-width: 210px;
            max-width: 290px;
            padding: 10px 12px;
            border-radius: 10px;
            background: #1e2230;
            color: #e2e8f0;
            border: 1px solid rgba(255, 255, 255, 0.14);
            box-shadow: 0 12px 28px rgba(0, 0, 0, 0.45);
            pointer-events: auto;
            cursor: default !important;
            text-align: left;
          }
          .__ikesu-pin-wrap.--open .__ikesu-bubble {
            display: block;
          }
          .__ikesu-pin-wrap.--flip-left .__ikesu-bubble {
            left: auto;
            right: 12px;
          }
          .__ikesu-bubble-header {
            display: flex;
            align-items: center;
            gap: 6px;
            margin-bottom: 6px;
          }
          .__ikesu-bubble-num {
            font-size: 11px;
            font-weight: 700;
            color: #93c5fd;
          }
          .__ikesu-bubble-status {
            font-size: 10px;
            font-weight: 600;
            padding: 1px 6px;
            border-radius: 999px;
            background: rgba(59, 130, 246, 0.2);
            color: #93c5fd;
          }
          .__ikesu-bubble-status.--sent {
            background: rgba(16, 185, 129, 0.2);
            color: #6ee7b7;
          }
          .__ikesu-bubble-spacer {
            flex: 1;
          }
          .__ikesu-bubble-icon-btn {
            width: 20px;
            height: 20px;
            padding: 0;
            border: none;
            border-radius: 5px;
            background: transparent;
            color: #94a3b8;
            font-size: 13px;
            line-height: 20px;
            text-align: center;
            cursor: pointer !important;
          }
          .__ikesu-bubble-icon-btn:hover {
            background: rgba(255, 255, 255, 0.1);
            color: #f8fafc;
          }
          .__ikesu-bubble-quote {
            font-size: 11px;
            line-height: 1.4;
            color: #94a3b8;
            background: rgba(15, 23, 42, 0.65);
            border: 1px solid rgba(255, 255, 255, 0.08);
            border-radius: 6px;
            padding: 5px 8px;
            margin-bottom: 6px;
            white-space: nowrap;
            overflow: hidden;
            text-overflow: ellipsis;
          }
          .__ikesu-bubble-text {
            font-size: 12.5px;
            line-height: 1.48;
            color: #f1f5f9;
            white-space: pre-wrap;
            word-break: break-word;
          }
          mark.__ikesu-comment-mark {
            background: rgba(250, 204, 21, 0.32);
            color: inherit;
            border-bottom: 2px solid rgba(234, 179, 8, 0.85);
            border-radius: 2px;
            padding: 0 1px;
            transition: background-color 0.25s ease, box-shadow 0.25s ease;
          }
          mark.__ikesu-comment-mark.--pulse {
            background: rgba(59, 130, 246, 0.35);
            box-shadow: 0 0 0 3px rgba(59, 130, 246, 0.45);
          }
        `;
        (document.head || document.documentElement).appendChild(style);
      }

      function ensurePinLayer() {
        ensureStyles();
        let layer = document.getElementById('__ikesu-pin-layer');
        if (!layer) {
          layer = document.createElement('div');
          layer.id = '__ikesu-pin-layer';
          (document.documentElement || document.body).appendChild(layer);
        }
        return layer;
      }

      function getHandler() {
        return window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.ikesuSelection;
      }

      function cssPath(node) {
        let el = node && node.nodeType === Node.ELEMENT_NODE ? node : node && node.parentElement;
        const parts = [];
        while (el && el.nodeType === Node.ELEMENT_NODE && parts.length < 4) {
          if (el === document.body || el === document.documentElement) break;
          if (el.id) {
            parts.unshift('#' + CSS.escape(el.id));
            break;
          }
          let part = el.tagName.toLowerCase();
          if (el.classList && el.classList.length > 0) {
            const cls = Array.from(el.classList).filter(c => !c.startsWith('__ikesu')).slice(0, 2);
            if (cls.length) part += '.' + cls.map(c => CSS.escape(c)).join('.');
          }
          const parent = el.parentElement;
          if (parent) {
            const siblings = Array.from(parent.children).filter(s => s.tagName === el.tagName);
            if (siblings.length > 1) {
              part += ':nth-of-type(' + (siblings.indexOf(el) + 1) + ')';
            }
          }
          parts.unshift(part);
          el = parent;
        }
        return parts.join(' > ') || null;
      }

      function nearestHeading(node) {
        let cur = node && node.nodeType === Node.ELEMENT_NODE ? node : node && node.parentElement;
        while (cur && cur !== document.body) {
          if (/^H[1-6]$/.test(cur.tagName)) {
            return (cur.textContent || '').trim().replace(/\s+/g, ' ').slice(0, 80);
          }
          let prev = cur.previousElementSibling;
          while (prev) {
            if (/^H[1-6]$/.test(prev.tagName)) {
              return (prev.textContent || '').trim().replace(/\s+/g, ' ').slice(0, 80);
            }
            const nested = prev.querySelectorAll && prev.querySelectorAll('h1,h2,h3,h4,h5,h6');
            if (nested && nested.length) {
              return (nested[nested.length - 1].textContent || '').trim().replace(/\s+/g, ' ').slice(0, 80);
            }
            prev = prev.previousElementSibling;
          }
          cur = cur.parentElement;
        }
        return null;
      }

      function nearestBlock(node) {
        let cur = node && node.nodeType === Node.ELEMENT_NODE ? node : node && node.parentElement;
        while (cur && cur !== document.body) {
          if (/^(P|LI|TD|TH|BLOCKQUOTE|PRE|H[1-6]|SECTION|ARTICLE|DIV)$/.test(cur.tagName)) {
            return cur;
          }
          cur = cur.parentElement;
        }
        return document.body || document.documentElement;
      }

      function extractPayload() {
        const sel = window.getSelection();
        if (!sel || sel.rangeCount === 0 || sel.isCollapsed) {
          return null;
        }
        const quote = (sel.toString() || '').trim();
        if (!quote) return null;

        const range = sel.getRangeAt(0);
        let rect = range.getBoundingClientRect();
        if ((!rect || (rect.width === 0 && rect.height === 0)) && range.getClientRects().length > 0) {
          rect = range.getClientRects()[0];
        }
        if (!rect || (rect.width === 0 && rect.height === 0)) {
          return null;
        }

        window.__ikesuPendingRange = range.cloneRange();

        let contextBefore = '';
        let contextAfter = '';
        try {
          const block = nearestBlock(range.commonAncestorContainer);
          if (block) {
            const beforeRange = document.createRange();
            beforeRange.selectNodeContents(block);
            beforeRange.setEnd(range.startContainer, range.startOffset);
            const rawBefore = (beforeRange.toString() || '').replace(/\s+/g, ' ').trim();
            contextBefore = rawBefore.slice(-36);

            const afterRange = document.createRange();
            afterRange.selectNodeContents(block);
            afterRange.setStart(range.endContainer, range.endOffset);
            const rawAfter = (afterRange.toString() || '').replace(/\s+/g, ' ').trim();
            contextAfter = rawAfter.slice(0, 36);
          }
        } catch (_) {}

        return {
          type: 'selection',
          quote,
          pageURL: window.location.href,
          pageTitle: document.title || '',
          heading: nearestHeading(range.startContainer),
          selector: cssPath(range.startContainer),
          contextBefore: contextBefore || null,
          contextAfter: contextAfter || null,
          pageX: rect.right + window.scrollX,
          pageY: rect.top + window.scrollY,
          rect: {
            x: rect.left,
            y: rect.top,
            width: rect.width,
            height: rect.height
          }
        };
      }

      let debounceTimer = null;
      function postSelectionOnFinish() {
        if (!commentModeEnabled) return;
        clearTimeout(debounceTimer);
        debounceTimer = setTimeout(() => {
          if (!commentModeEnabled) return;
          const handler = getHandler();
          if (!handler) return;
          const payload = extractPayload();
          if (payload) {
            handler.postMessage(payload);
          }
        }, 25);
      }

      document.addEventListener('mousedown', (e) => {
        if (!commentModeEnabled) return;
        if (e.target && e.target.closest && e.target.closest('#__ikesu-pin-layer')) return;
        mouseDownPoint = { x: e.clientX, y: e.clientY };
      }, true);

      document.addEventListener('click', (e) => {
        if (!commentModeEnabled) return;
        if (e.button !== 0) return;
        if (e.target && e.target.closest && e.target.closest('#__ikesu-pin-layer')) return;

        const sel = window.getSelection();
        const hasSelection = sel && !sel.isCollapsed && (sel.toString() || '').trim().length > 0;
        const moved = mouseDownPoint
          ? Math.hypot(e.clientX - mouseDownPoint.x, e.clientY - mouseDownPoint.y)
          : 0;
        mouseDownPoint = null;
        if (hasSelection || moved > 6) return;

        e.preventDefault();
        e.stopPropagation();

        const handler = getHandler();
        if (!handler) return;
        const pageX = e.clientX + window.scrollX;
        const pageY = e.clientY + window.scrollY;
        handler.postMessage({
          type: 'pin_click',
          quote: '',
          pageURL: window.location.href,
          pageTitle: document.title || '',
          heading: nearestHeading(e.target),
          selector: cssPath(e.target),
          pageX,
          pageY,
          rect: {
            x: e.clientX,
            y: e.clientY,
            width: 2,
            height: 2
          }
        });
      }, true);

      document.addEventListener('mouseup', (e) => {
        if (!commentModeEnabled) return;
        if (e.button !== 0) return;
        if (e.target && e.target.closest && e.target.closest('#__ikesu-pin-layer')) return;
        postSelectionOnFinish();
      }, true);
      document.addEventListener('keyup', (e) => {
        if (!commentModeEnabled) return;
        if (!e.shiftKey) return;
        postSelectionOnFinish();
      }, true);

      let lastReportedHasSelection = false;
      document.addEventListener('selectionchange', () => {
        const sel = window.getSelection();
        const hasSel = !!(sel && !sel.isCollapsed && (sel.toString() || '').trim().length > 0);
        if (hasSel === lastReportedHasSelection) return;
        lastReportedHasSelection = hasSel;
        const handler = getHandler();
        if (handler) {
          handler.postMessage({ type: 'selection_state', hasSelection: hasSel });
        }
      }, true);

      window.__ikesuSetCommentMode = function(enabled) {
        ensureStyles();
        commentModeEnabled = !!enabled;
        if (document.documentElement) {
          document.documentElement.classList.toggle('__ikesu-comment-mode', commentModeEnabled);
        }
        if (!commentModeEnabled) {
          const handler = getHandler();
          if (handler) handler.postMessage({ type: 'clear' });
        }
        return commentModeEnabled;
      };

      window.__ikesuCaptureSelectionNow = function() {
        return extractPayload();
      };

      window.__ikesuClearSelection = function() {
        try {
          window.__ikesuPendingRange = null;
          const sel = window.getSelection();
          if (sel) sel.removeAllRanges();
        } catch (_) {}
      };

      window.__ikesuUpsertCommentPin = function(pin) {
        if (!pin || !pin.id) return false;
        const layer = ensurePinLayer();
        const existing = pinStore.get(pin.id);
        let wrap = existing ? existing.wrap : null;
        let isOpen = existing ? existing.wrap.classList.contains('--open') : !!pin.open;
        if (typeof pin.open === 'boolean') {
          isOpen = pin.open;
        }

        if (!wrap) {
          wrap = document.createElement('div');
          wrap.className = '__ikesu-pin-wrap';
          wrap.setAttribute('data-ikesu-pin-id', pin.id);
          layer.appendChild(wrap);
        }

        const pageX = Number(pin.pageX) || 32;
        const pageY = Number(pin.pageY) || 32;
        wrap.style.left = pageX + 'px';
        wrap.style.top = pageY + 'px';
        const docWidth = Math.max(document.documentElement.clientWidth || 0, window.innerWidth || 0);
        wrap.classList.toggle('--flip-left', docWidth > 360 && (pageX - window.scrollX) > (docWidth - 320));
        wrap.classList.toggle('--open', isOpen);

        wrap.innerHTML = '';

        const btn = document.createElement('button');
        btn.type = 'button';
        btn.className = '__ikesu-pin-btn' + (pin.isSent ? ' --sent' : '');
        btn.textContent = String(pin.number || '1');
        btn.title = pin.comment || '';
        btn.addEventListener('click', (e) => {
          e.preventDefault();
          e.stopPropagation();
          wrap.classList.toggle('--open');
        });
        wrap.appendChild(btn);

        const bubble = document.createElement('div');
        bubble.className = '__ikesu-bubble';
        bubble.addEventListener('click', (e) => {
          e.stopPropagation();
        });

        const header = document.createElement('div');
        header.className = '__ikesu-bubble-header';

        const num = document.createElement('span');
        num.className = '__ikesu-bubble-num';
        num.textContent = '#' + String(pin.number || '1');
        header.appendChild(num);

        const status = document.createElement('span');
        status.className = '__ikesu-bubble-status' + (pin.isSent ? ' --sent' : '');
        status.textContent = pin.isSent ? '送信済み' : '未送信';
        header.appendChild(status);

        const spacer = document.createElement('span');
        spacer.className = '__ikesu-bubble-spacer';
        header.appendChild(spacer);

        const collapseBtn = document.createElement('button');
        collapseBtn.type = 'button';
        collapseBtn.className = '__ikesu-bubble-icon-btn';
        collapseBtn.textContent = '−';
        collapseBtn.title = '吹き出しを閉じる';
        collapseBtn.addEventListener('click', (e) => {
          e.preventDefault();
          e.stopPropagation();
          wrap.classList.remove('--open');
        });
        header.appendChild(collapseBtn);

        const deleteBtn = document.createElement('button');
        deleteBtn.type = 'button';
        deleteBtn.className = '__ikesu-bubble-icon-btn';
        deleteBtn.textContent = '×';
        deleteBtn.title = 'コメントを削除';
        deleteBtn.addEventListener('click', (e) => {
          e.preventDefault();
          e.stopPropagation();
          window.__ikesuRemoveCommentPin(pin.id);
          const handler = getHandler();
          if (handler) handler.postMessage({ type: 'delete_pin', commentId: pin.id });
        });
        header.appendChild(deleteBtn);

        bubble.appendChild(header);

        const trimmedQuote = (pin.quote || '').trim();
        if (trimmedQuote) {
          const quoteEl = document.createElement('div');
          quoteEl.className = '__ikesu-bubble-quote';
          quoteEl.textContent = trimmedQuote;
          bubble.appendChild(quoteEl);
        }

        const bodyEl = document.createElement('div');
        bodyEl.className = '__ikesu-bubble-text';
        bodyEl.textContent = pin.comment || '';
        bubble.appendChild(bodyEl);

        wrap.appendChild(bubble);
        pinStore.set(pin.id, { wrap, pin });
        return true;
      };

      window.__ikesuRemoveCommentPin = function(commentId) {
        const entry = pinStore.get(commentId);
        if (entry && entry.wrap && entry.wrap.parentNode) {
          entry.wrap.parentNode.removeChild(entry.wrap);
        }
        pinStore.delete(commentId);
        return true;
      };

      window.__ikesuClearCommentPins = function() {
        for (const entry of pinStore.values()) {
          if (entry.wrap && entry.wrap.parentNode) {
            entry.wrap.parentNode.removeChild(entry.wrap);
          }
        }
        pinStore.clear();
        return true;
      };

      window.__ikesuHighlightPendingSelection = function(commentId) {
        ensureStyles();
        let range = window.__ikesuPendingRange;
        if (!range) {
          const sel = window.getSelection();
          if (sel && sel.rangeCount > 0 && !sel.isCollapsed) {
            range = sel.getRangeAt(0).cloneRange();
          }
        }
        if (!range) return false;

        try {
          const root = range.commonAncestorContainer.nodeType === Node.TEXT_NODE
            ? range.commonAncestorContainer.parentNode
            : range.commonAncestorContainer;
          if (!root) return false;

          const segments = [];
          const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
            acceptNode(node) {
              if (!node.nodeValue || !node.nodeValue.trim()) return NodeFilter.FILTER_REJECT;
              if (node.parentElement && node.parentElement.closest && node.parentElement.closest('script,style,noscript,#__ikesu-pin-layer')) {
                return NodeFilter.FILTER_REJECT;
              }
              return range.intersectsNode(node) ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_REJECT;
            }
          });

          let textNode;
          while ((textNode = walker.nextNode())) {
            const start = (textNode === range.startContainer) ? range.startOffset : 0;
            const end = (textNode === range.endContainer) ? range.endOffset : textNode.nodeValue.length;
            if (end > start) {
              segments.push({ node: textNode, start, end });
            }
          }
          if (segments.length === 0 && root.nodeType === Node.ELEMENT_NODE && range.startContainer.nodeType === Node.TEXT_NODE) {
            const tn = range.startContainer;
            const start = range.startOffset;
            const end = (tn === range.endContainer) ? range.endOffset : tn.nodeValue.length;
            if (end > start) segments.push({ node: tn, start, end });
          }

          for (const seg of segments) {
            let target = seg.node;
            if (seg.start > 0) {
              target = target.splitText(seg.start);
            }
            const len = seg.end - seg.start;
            if (len < target.nodeValue.length) {
              target.splitText(len);
            }
            const mark = document.createElement('mark');
            mark.className = '__ikesu-comment-mark';
            mark.setAttribute('data-ikesu-comment-id', commentId);
            target.parentNode.insertBefore(mark, target);
            mark.appendChild(target);
          }

          window.__ikesuClearSelection();
          return segments.length > 0;
        } catch (_) {
          window.__ikesuClearSelection();
          return false;
        }
      };

      window.__ikesuScrollToComment = function(commentId) {
        const entry = pinStore.get(commentId);
        if (entry && entry.wrap) {
          entry.wrap.classList.add('--open');
          const btn = entry.wrap.querySelector('.__ikesu-pin-btn');
          if (btn) {
            btn.scrollIntoView({ behavior: 'smooth', block: 'center' });
            btn.classList.add('--pulse');
            setTimeout(() => btn.classList.remove('--pulse'), 1100);
          }
          return true;
        }
        const marks = document.querySelectorAll('mark[data-ikesu-comment-id="' + CSS.escape(commentId) + '"]');
        if (!marks.length) return false;
        marks[0].scrollIntoView({ behavior: 'smooth', block: 'center' });
        marks.forEach(m => m.classList.add('--pulse'));
        setTimeout(() => marks.forEach(m => m.classList.remove('--pulse')), 1100);
        return true;
      };

      function unwrapMark(mark) {
        const parent = mark.parentNode;
        if (!parent) return;
        while (mark.firstChild) {
          parent.insertBefore(mark.firstChild, mark);
        }
        parent.removeChild(mark);
        parent.normalize();
      }

      window.__ikesuRemoveCommentHighlight = function(commentId) {
        const marks = document.querySelectorAll('mark[data-ikesu-comment-id="' + CSS.escape(commentId) + '"]');
        marks.forEach(unwrapMark);
        return marks.length;
      };

      window.__ikesuClearCommentHighlights = function() {
        const marks = document.querySelectorAll('mark.__ikesu-comment-mark');
        marks.forEach(unwrapMark);
        return marks.length;
      };
    })();
    """#
}
