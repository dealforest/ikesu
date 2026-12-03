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

final class BrowserPaneViewController: NSViewController, WKNavigationDelegate, WKDownloadDelegate, WKScriptMessageHandler, NSTextFieldDelegate, NSPopoverDelegate {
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

    let backButton = NSButton(title: "◀", target: nil, action: nil)
    let forwardButton = NSButton(title: "▶", target: nil, action: nil)
    let reloadButton = NSButton(title: "↻", target: nil, action: nil)
    let urlField = NSTextField()
    let zoomResetButton = NSButton(title: "100%", target: nil, action: nil)
    let openExternalButton = NSButton()
    let selectionCommentButton = NSButton(title: "💬 コメント", target: nil, action: nil)

    private let tabBarContainer = NSView()
    private let tabBarScrollView = NSScrollView()
    let tabBarStack = NSStackView()
    private let newTabButton = NSButton(title: "+", target: nil, action: nil)
    private let webViewContainer = NSView()

    private var tabsByContext: [String: [BrowserPageTab]] = [:]
    private var activeTabIndexByContext: [String: Int] = [:]
    private var faviconCache: [String: NSImage] = [:]
    private var activeDownloads: [ObjectIdentifier: URL] = [:]

    private(set) var webView: WKWebView!
    let commentTray: BrowserCommentTrayView
    let decisionBar: DecisionBarView

    var browserTabCount: Int {
        currentContextTabs().count
    }

    var browserTabURLs: [String] {
        currentContextTabs().map(\.urlString)
    }

    private(set) var queuedComments: [BrowserReviewComment] = []
    private(set) var activeTabPanes: [TabPaneTarget] = []
    private var selectedTargetPaneID: String?
    private var currentSelection: BrowserSelectionContext?
    private var currentSelectionViewportRect: CGRect?
    private var commentPopover: NSPopover?
    private weak var activePopoverVC: BrowserCommentPopoverViewController?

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
        self.decisionBar = DecisionBarView(theme: theme)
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

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = self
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
        let key = contextBucketKey()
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

    func closeBrowserTab(at index: Int) {
        let key = contextBucketKey()
        guard var tabs = tabsByContext[key], index >= 0, index < tabs.count else { return }
        let removed = tabs.remove(at: index)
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
            backButton, forwardButton, reloadButton, urlField, trailingControls
        ]
        for item in toolbarItems {
            item.translatesAutoresizingMaskIntoConstraints = false
            toolbar.addSubview(item)
        }

        for button in [backButton, forwardButton, reloadButton, zoomResetButton, openExternalButton] {
            button.contentTintColor = theme.text.nsColor
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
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

        decisionBar.translatesAutoresizingMaskIntoConstraints = false
        decisionBar.onOpenURL = { [weak self] urlStr in
            self?.loadURLString(urlStr)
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
        root.addSubview(decisionBar)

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

            urlField.leadingAnchor.constraint(equalTo: reloadButton.trailingAnchor, constant: 8),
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
            commentTray.bottomAnchor.constraint(equalTo: decisionBar.topAnchor),

            decisionBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            decisionBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            decisionBar.bottomAnchor.constraint(equalTo: root.bottomAnchor)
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
            tab.webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            tab.webView.load(URLRequest(url: url))
        }
    }

    func focusURLBar() {
        view.window?.makeFirstResponder(urlField)
        urlField.selectText(nil)
    }

    @objc func reloadPage() {
        hideSelectionButton()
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
        if let current = webView.url {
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

    // MARK: - Selection & Comment Flow

    @objc private func floatingCommentButtonTapped() {
        openCommentDialogForCurrentSelection()
    }

    @objc func openCommentDialogForCurrentSelection() {
        onRequestRefreshPanes?()
        if let currentSelection {
            presentCommentPopover(for: currentSelection)
            return
        }
        webView.evaluateJavaScript("window.__ikesuCaptureSelectionNow && window.__ikesuCaptureSelectionNow()") { [weak self] result, _ in
            guard let self else { return }
            if let dict = result as? [String: Any],
               let parsed = self.parseSelectionPayload(dict) {
                self.currentSelection = parsed.context
                self.currentSelectionViewportRect = parsed.rect
                self.repositionFloatingCommentButton()
                self.presentCommentPopover(for: parsed.context)
            } else {
                self.commentTray.showStatus(
                    success: false,
                    message: "ブラウザ内のテキストを選択してからコメントしてください"
                )
            }
        }
    }

    private func presentCommentPopover(for selection: BrowserSelectionContext) {
        commentPopover?.close()

        let popoverVC = BrowserCommentPopoverViewController(
            selection: selection,
            tabPanes: activeTabPanes,
            selectedPaneID: selectedTargetPaneID,
            theme: theme
        )
        popoverVC.onSelectTargetPane = { [weak self] paneID in
            self?.selectedTargetPaneID = paneID
            self?.commentTray.updateTabPanes(self?.activeTabPanes ?? [], selectedPaneID: paneID)
        }
        popoverVC.onCancel = { [weak self] in
            self?.commentPopover?.close()
        }
        popoverVC.onAddComment = { [weak self] selectionCtx, commentText in
            self?.addQueuedComment(selection: selectionCtx, commentText: commentText)
            self?.commentPopover?.close()
        }
        popoverVC.onSendNow = { [weak self] selectionCtx, commentText, targetPaneID in
            self?.commentPopover?.close()
            self?.sendSingleCommentNow(selection: selectionCtx, commentText: commentText, targetPaneID: targetPaneID)
        }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = popoverVC
        popover.delegate = self

        self.commentPopover = popover
        self.activePopoverVC = popoverVC

        if !selectionCommentButton.isHidden, selectionCommentButton.bounds.width > 0 {
            popover.show(relativeTo: selectionCommentButton.bounds, of: selectionCommentButton, preferredEdge: .minY)
        } else {
            let anchor = anchorRectInWebView()
            popover.show(relativeTo: anchor, of: webView, preferredEdge: .minY)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        commentPopover = nil
        activePopoverVC = nil
    }

    private func anchorRectInWebView() -> NSRect {
        let bounds = webView.bounds
        guard let rect = currentSelectionViewportRect else {
            return NSRect(x: max(20, bounds.midX - 10), y: max(20, bounds.midY - 10), width: 20, height: 20)
        }
        let yInWebView = max(8, min(bounds.height - 24, bounds.height - rect.origin.y - rect.height))
        let xInWebView = max(8, min(bounds.width - 24, rect.origin.x))
        return NSRect(x: xInWebView, y: yInWebView, width: max(12, rect.width), height: max(12, rect.height))
    }

    private func addQueuedComment(selection: BrowserSelectionContext, commentText: String) {
        let item = BrowserReviewComment(selection: selection, comment: commentText)
        queuedComments.append(item)
        commentTray.updateComments(queuedComments)
        commentTray.updateTabPanes(activeTabPanes, selectedPaneID: selectedTargetPaneID)

        if let quotedID = jsStringLiteral(item.id.uuidString) {
            webView.evaluateJavaScript("window.__ikesuHighlightPendingSelection && window.__ikesuHighlightPendingSelection(\(quotedID))", completionHandler: nil)
        }
        hideSelectionButton()
    }

    private func removeQueuedComment(id: UUID) {
        queuedComments.removeAll { $0.id == id }
        commentTray.updateComments(queuedComments)
        if let quotedID = jsStringLiteral(id.uuidString) {
            webView.evaluateJavaScript("window.__ikesuRemoveCommentHighlight && window.__ikesuRemoveCommentHighlight(\(quotedID))", completionHandler: nil)
        }
    }

    private func clearAllQueuedComments() {
        queuedComments.removeAll()
        commentTray.updateComments(queuedComments)
        webView.evaluateJavaScript("window.__ikesuClearCommentHighlights && window.__ikesuClearCommentHighlights()", completionHandler: nil)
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
        let payload = BrowserCommentPromptFormatter.format(comments: [item])
        hideSelectionButton()
        webView.evaluateJavaScript("window.__ikesuClearSelection && window.__ikesuClearSelection()", completionHandler: nil)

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
        let sentCount = queuedComments.count
        let payload = BrowserCommentPromptFormatter.format(comments: queuedComments)
        commentTray.setSending(true)

        onSendReviewTextToPane?(paneID, payload) { [weak self] ok, msg in
            guard let self else { return }
            self.commentTray.setSending(false)
            if ok {
                self.queuedComments.removeAll()
                self.commentTray.updateComments(self.queuedComments)
                self.webView.evaluateJavaScript("window.__ikesuClearCommentHighlights && window.__ikesuClearCommentHighlights()", completionHandler: nil)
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
        guard let rect = currentSelectionViewportRect,
              currentSelection != nil,
              webView.frame.width > 40,
              webView.frame.height > 40 else {
            selectionCommentButton.isHidden = true
            return
        }

        let buttonWidth: CGFloat = 104
        let buttonHeight: CGFloat = 26
        let padding: CGFloat = 8

        let webFrame = webView.frame
        let zoom = webView.pageZoom
        let scaledOriginX = rect.origin.x * zoom
        let scaledOriginY = rect.origin.y * zoom
        let scaledHeight = rect.height * zoom
        let rawX = webFrame.minX + scaledOriginX
        let aboveY = webFrame.maxY - scaledOriginY + 6
        let belowY = webFrame.maxY - (scaledOriginY + scaledHeight) - buttonHeight - 6

        let chosenY: CGFloat
        if aboveY + buttonHeight <= webFrame.maxY - padding {
            chosenY = aboveY
        } else {
            chosenY = belowY
        }

        let minX = webFrame.minX + padding
        let maxX = max(minX, webFrame.maxX - buttonWidth - padding)
        let clampedX = min(max(rawX, minX), maxX)

        let minY = webFrame.minY + padding
        let maxY = max(minY, webFrame.maxY - buttonHeight - padding)
        let clampedY = min(max(chosenY, minY), maxY)

        selectionCommentButton.frame = NSRect(x: clampedX, y: clampedY, width: buttonWidth, height: buttonHeight)
        selectionCommentButton.isHidden = false
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.selectionHandlerName,
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else {
            return
        }
        switch type {
        case "selection":
            guard let parsed = parseSelectionPayload(body) else {
                hideSelectionButton()
                return
            }
            currentSelection = parsed.context
            currentSelectionViewportRect = parsed.rect
            repositionFloatingCommentButton()
        case "clear":
            hideSelectionButton()
        default:
            break
        }
    }

    private func parseSelectionPayload(_ dict: [String: Any]) -> (context: BrowserSelectionContext, rect: CGRect)? {
        guard let quote = (dict["quote"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !quote.isEmpty else {
            return nil
        }
        let pageURL = (dict["pageURL"] as? String) ?? webView.url?.absoluteString ?? ""
        let pageTitle = (dict["pageTitle"] as? String) ?? ""
        let heading = (dict["heading"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selector = (dict["selector"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let before = (dict["contextBefore"] as? String)
        let after = (dict["contextAfter"] as? String)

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
            contextAfter: after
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
        var finishedTab: BrowserPageTab?
        for tabs in tabsByContext.values {
            if let tab = tabs.first(where: { $0.webView === webView }) {
                if let current = webView.url?.absoluteString, !current.isEmpty, current != "about:blank" {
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
        guard let current = webView.url?.absoluteString,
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

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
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

      function ensureStyles() {
        if (document.getElementById('__ikesu-comment-style')) return;
        const style = document.createElement('style');
        style.id = '__ikesu-comment-style';
        style.textContent = `
          mark.__ikesu-comment-mark {
            background: rgba(250, 204, 21, 0.36);
            color: inherit;
            border-bottom: 2px solid rgba(234, 179, 8, 0.9);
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
          rect: {
            x: rect.left,
            y: rect.top,
            width: rect.width,
            height: rect.height
          }
        };
      }

      let debounceTimer = null;
      function postSelectionSoon() {
        clearTimeout(debounceTimer);
        debounceTimer = setTimeout(() => {
          const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.ikesuSelection;
          if (!handler) return;
          const payload = extractPayload();
          if (payload) {
            handler.postMessage(payload);
          } else {
            handler.postMessage({ type: 'clear' });
          }
        }, 45);
      }

      document.addEventListener('mouseup', postSelectionSoon, true);
      document.addEventListener('keyup', postSelectionSoon, true);
      document.addEventListener('selectionchange', postSelectionSoon, true);
      window.addEventListener('scroll', () => {
        const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.ikesuSelection;
        if (!handler) return;
        const payload = extractPayload();
        if (payload) handler.postMessage(payload);
      }, true);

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
              if (node.parentElement && node.parentElement.closest && node.parentElement.closest('script,style,noscript')) {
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
