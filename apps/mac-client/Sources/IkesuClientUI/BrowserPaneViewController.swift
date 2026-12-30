import AppKit
import IkesuClientCore
import UniformTypeIdentifiers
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
    /// The file this page shows (image, video, audio or PDF), if any.
    var shownFileProvider: (() -> URL?)?
    var onCopyShownFile: (() -> Void)?
    var onDownloadShownFile: (() -> Void)?

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        if shownFileProvider?() != nil {
            BrowserFileActions.insertItems(into: menu, target: self, copy: #selector(handleCopyShownFile(_:)), download: #selector(handleDownloadShownFile(_:)))
        }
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

    @objc private func handleCopyShownFile(_ sender: Any?) {
        onCopyShownFile?()
    }

    @objc private func handleDownloadShownFile(_ sender: Any?) {
        onDownloadShownFile?()
    }
}

final class BrowserPaneRootView: NSView {
    var onZoomAction: ((BrowserZoomAction) -> Void)?
    var onFind: (() -> Void)?
    var ownsFirstResponder: (() -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let browserFocused = ownsFirstResponder?() ?? {
            guard let responder = window?.firstResponder as? NSView else { return false }
            return responder === self || responder.isDescendant(of: self)
        }()
        if browserFocused,
           mods.contains(.command), !mods.contains(.control), !mods.contains(.option), !mods.contains(.shift),
           event.charactersIgnoringModifiers?.lowercased() == "f" {
            onFind?()
            return true
        }
        guard let responderView = window?.firstResponder as? NSView,
              responderView === self || responderView.isDescendant(of: self) else {
            return super.performKeyEquivalent(with: event)
        }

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

final class BrowserPaneViewController: NSViewController, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler, NSSearchFieldDelegate, NSPopoverDelegate {
    private static let selectionHandlerName = "ikesuSelection"

    private let urlStore: WorkspaceURLStore
    private let initialURLString: String?
    private let theme: IkesuTheme
    private let initialPageZoom: Double
    private lazy var folderHandler = BrowserFolderSchemeHandler(theme: theme)
    private lazy var fastVideo = FastVideoBridge { [weak self] webView in
        guard let self else { return nil }
        let id = ObjectIdentifier(webView)
        guard let page = webView.url, self.videoViewerTempFiles[id]?.standardizedFileURL == page.standardizedFileURL else { return nil }
        return self.videoViewerOriginalURLByWebView[id]
    }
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
        var mediaProgress: [String: ContinuousClock.Instant] = [:]
        var markup: BrowserMarkupView?
        var original = false
        var mimeType = ""
        /// The MIME type of each page this tab loaded, by URL. A page restored
        /// from the back-forward cache gets no new response, so mimeType alone
        /// can belong to the page before it.
        var mimeTypeByURL: [URL: String] = [:]
        var navigationID = UUID()
        /// The page shown. The view's own URL is already that of the next one
        /// once that starts to load.
        var committedURL: URL?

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
        var comment: BrowserReviewComment
        var isSent: Bool
        var number: Int
    }

    let backButton = NSButton(title: "◀", target: nil, action: nil)
    let forwardButton = NSButton(title: "▶", target: nil, action: nil)
    let reloadButton = NSButton(title: "↻", target: nil, action: nil)
    let commentModeButton = NSButton()
    /// Remaining comments on this page, overlaid on commentModeButton's top-right corner.
    let commentCountBadge = CommentCountBadgeView()
    let pencilButton = NSButton()
    private let originalButton = NSButton()
    var markup: BrowserMarkupView? { activeTab()?.markup }
    let urlField = NSTextField()
    let findBar = NSView()
    let findField = NSSearchField()
    let findResultLabel = NSTextField(labelWithString: "")
    let findPreviousButton = NSButton()
    let findNextButton = NSButton()
    let findCloseButton = NSButton()
    let zoomResetButton = NSButton(title: "100%", target: nil, action: nil)
    let openExternalButton = NSButton()
    let selectionCommentButton = NSButton(title: "💬 コメント", target: nil, action: nil)

    private(set) var isCommentModeEnabled = false
    private final class ReviewState {
        var pins: [BrowserPinnedComment] = []
        var queue: [BrowserReviewComment] = []
        var nextNumber = 1
        var sending = false
        /// The comments in the message on its way: neither edited nor deleted until it is settled.
        var sendingIDs: Set<UUID> = []
    }
    private var reviews: [String: ReviewState] = [:]
    private var review: ReviewState {
        let key = contextBucketKey()
        if let state = reviews[key] { return state }
        let state = ReviewState()
        reviews[key] = state
        return state
    }
    var pinnedComments: [BrowserPinnedComment] { review.pins }

    private let tabBarContainer = NSView()
    private let tabBarScrollView = NSScrollView()
    let tabBarStack = NSStackView()
    private let newTabButton = NSButton(title: "+", target: nil, action: nil)
    private let webViewContainer = NSView()
    private var findBarHeightConstraint: NSLayoutConstraint!
    private var findBarTopConstraint: NSLayoutConstraint!
    private var findRequestID = 0

    var isFindBarVisible: Bool { !findBar.isHidden }

    private var tabsByContext: [String: [BrowserPageTab]] = [:]
    private var activeTabIndexByContext: [String: Int] = [:]
    private var closedTabsByContext: [String: [ClosedBrowserTab]] = [:]
    private var faviconCache: [String: NSImage] = [:]
    private var activeDownloads: [ObjectIdentifier: URL] = [:]
    private var pendingNavigationContext: [ObjectIdentifier: String] = [:]
    private var trackedNavigations: [ObjectIdentifier: String] = [:]
    /// Remote files being fetched for copy or download, by their folder.
    private var shownFileFetches: [(folder: URL, fetch: BrowserShownFileFetch)] = []
    private var copySequence = 0
    /// The folder of the last remote file put on the pasteboard.
    private var lastCopiedFetchFolder: URL?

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

    var queuedComments: [BrowserReviewComment] { review.queue }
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
    // An audio file opens in the waveform editor shared with the decision panel.
    private(set) var audioViewerOriginalURLByWebView: [ObjectIdentifier: URL] = [:]
    private var audioViewerTempFiles: [ObjectIdentifier: URL] = [:]
    private(set) var audioBridgesByWebView: [ObjectIdentifier: AudioEditorBridge] = [:]
    private(set) weak var activePopoverVC: BrowserCommentPopoverViewController?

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

    private var playbackTimer: Timer?
    private var playbackFile: URL?
    private var lastPlayback = Set<String>()
    // A WebView may report .playing even without a running media element.
    // Observe real media events in a private world, including embedded players.
    private static let mediaHandler = "ikesuMediaProgress"
    private static let mediaWorld = WKContentWorld.world(name: "IkesuMedia")
    private static let mediaScript = """
    (() => {
      const elements = new WeakMap();
      const frame = crypto.getRandomValues(new Uint32Array(4)).join('-');
      let sequence = 0;
      function observe(event) {
        const media = event.target;
        if (!event.isTrusted || !(media instanceof HTMLMediaElement)) return;
        let item = elements.get(media);
        const running = !media.paused && !media.ended && !media.seeking &&
                        media.readyState >= 2 && media.playbackRate !== 0;
        // Looping players seek to zero each lap. Reset the baseline without
        // clearing the last confirmed progress on every loop boundary.
        if (media.loop && !media.paused && (media.seeking || event.type === 'seeking')) {
          if (item) item.time = media.currentTime;
          return;
        }
        if (!running || !['playing', 'timeupdate'].includes(event.type)) {
          if (item) {
            elements.delete(media);
            window.webkit.messageHandlers.ikesuMediaProgress.postMessage({id: item.id, active: false});
          }
          return;
        }
        if (!item) {
          elements.set(media, {id: frame + ':' + (++sequence), time: media.currentTime});
          return;
        }
        if (event.type === 'playing' || item.time === media.currentTime) return;
        item.time = media.currentTime;
        window.webkit.messageHandlers.ikesuMediaProgress.postMessage({id: item.id, active: true});
      }
      for (const name of ['playing', 'timeupdate', 'pause', 'ended', 'emptied', 'waiting', 'seeking', 'error'])
        document.addEventListener(name, observe, true);
    })();
    """

    // The terminal belongs to this window, not to every client of the session.
    func trackPlayback(instance: String) {
        playbackFile = FileManager.default.temporaryDirectory.appendingPathComponent("ikesu-playing-" + instance)
        playbackTimer?.invalidate()
        playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.samplePlayback() }
        }
    }

    private func samplePlayback() {
        guard let file = playbackFile else { return }
        // A removed iframe or crashed renderer may never send a final pause.
        let cutoff = ContinuousClock.now - .seconds(2)
        var playing = Set<String>()
        for (key, tabs) in tabsByContext where key != "__default__" {
            for tab in tabs where !tab.mediaProgress.isEmpty {
                tab.mediaProgress = tab.mediaProgress.filter { $0.value > cutoff }
                if tab.markup == nil && !tab.mediaProgress.isEmpty {
                    playing.insert(key.components(separatedBy: "::")[0])
                }
            }
        }
        guard playing != lastPlayback else { return }
        do {
            if playing.isEmpty { try FileManager.default.removeItem(at: file) }
            else { try JSONEncoder().encode(playing.sorted()).write(to: file, options: .atomic) }
            lastPlayback = playing
        } catch { return } // Retry next sample.
    }

    deinit {
        playbackTimer?.invalidate()
        if let playbackFile { try? FileManager.default.removeItem(at: playbackFile) }
        for tabs in tabsByContext.values {
            for tab in tabs {
                tab.webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.selectionHandlerName)
                tab.webView.configuration.userContentController.removeScriptMessageHandler(forName: AudioEditorBridge.handlerName)
            }
        }
    }

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        // The video viewer puts the video and its scene strip in full screen together.
        config.preferences.isElementFullscreenEnabled = true
        config.setURLSchemeHandler(folderHandler, forURLScheme: BrowserFolder.scheme)
        let ucc = config.userContentController
        ucc.add(WeakScriptMessageHandler(self), contentWorld: Self.mediaWorld, name: Self.mediaHandler)
        ucc.addUserScript(WKUserScript(source: Self.mediaScript, injectionTime: .atDocumentStart,
                                       forMainFrameOnly: false, in: Self.mediaWorld))
        ucc.add(WeakScriptMessageHandler(self), name: Self.selectionHandlerName)
        ucc.add(WeakScriptMessageHandler(self), name: AudioEditorBridge.handlerName)
        ucc.addScriptMessageHandler(fastVideo, contentWorld: .page, name: FastVideoBridge.handlerName)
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
        wv.shownFileProvider = { [weak self, weak wv] in
            guard let self, let wv else { return nil }
            return self.shownFileURL(in: wv)
        }
        wv.onCopyShownFile = { [weak self, weak wv] in
            guard let self, let wv else { return }
            self.copyShownFile(in: wv)
        }
        wv.onDownloadShownFile = { [weak self, weak wv] in
            guard let self, let wv else { return }
            self.downloadShownFile(in: wv)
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
        let restoreFocus = keepPageFocus()
        defer { restoreFocus() }
        let active = activeTab()
        for tabs in tabsByContext.values {
            for tab in tabs {
                tab.webView.isHidden = (tab.id != active?.id)
                tab.markup?.isHidden = true
            }
        }
        if let active {
            attachWebView(active.webView)
            if webView !== active.webView { commentPopover?.close() }
            webView = active.webView
            refreshMarkup()
            urlField.stringValue = active.urlString
            backButton.isEnabled = active.webView.canGoBack
            forwardButton.isEnabled = active.webView.canGoForward
            updateZoomBadge()
            syncCommentModeToWebView(active.webView)
            syncPinnedCommentsToWebView(active.webView)
        }
        rebuildTabBar()
        if isFindBarVisible && !findField.stringValue.isEmpty {
            performFind(backwards: false)
        }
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
        if BrowserFolder.folder(ofPage: tab.webView.url) != nil {
            symbolName = "folder"
        } else if let url = URL(string: tab.urlString), url.isFileURL {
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
        if pageURL.isFileURL || pageURL.scheme == "about" || pageURL.scheme == BrowserFolder.scheme {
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
        focusBrowserContent()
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

    private var isBrowserFocused: Bool {
        guard let window = view.window, let responder = window.firstResponder as? NSView else { return false }
        return responder === view || responder.isDescendant(of: view)
            || responder === urlField.currentEditor()
            || responder === findField.currentEditor()
    }

    func focusBrowserContent() {
        if let viewer = visibleMarkup {
            view.window?.makeFirstResponder(viewer.canvas)
        } else {
            view.window?.makeFirstResponder(webView)
        }
    }

    func showFindBar() {
        let wasVisible = isFindBarVisible
        if !wasVisible {
            findBar.isHidden = false
            findBarTopConstraint.constant = 4
            findBarHeightConstraint.constant = 28
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
        }
        view.window?.makeFirstResponder(findField)
        findField.selectText(nil)
        if !wasVisible && !findField.stringValue.isEmpty {
            performFind(backwards: false)
        }
    }

    func closeFindBar() {
        guard isFindBarVisible else { return }
        findRequestID += 1
        findBar.isHidden = true
        findBarTopConstraint.constant = 0
        findBarHeightConstraint.constant = 0
        findResultLabel.stringValue = ""
        clearFindHighlights()
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        focusBrowserContent()
    }

    @objc private func closeFindButtonTapped(_ sender: Any?) {
        closeFindBar()
    }

    @objc private func findFieldChanged(_ sender: Any?) {
        performFind(backwards: false)
    }

    @objc func findNext(_ sender: Any?) {
        performFind(backwards: false)
    }

    @objc func findPrevious(_ sender: Any?) {
        performFind(backwards: true)
    }

    func performFind(backwards: Bool) {
        findRequestID += 1
        let request = findRequestID
        let query = findField.stringValue
        guard !query.isEmpty else {
            findResultLabel.stringValue = ""
            clearFindHighlights()
            return
        }
        guard let target = webView else { return }
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.wraps = true
        configuration.caseSensitive = false
        Task { @MainActor [weak self, weak target] in
            guard let target else { return }
            let result = try? await target.find(query, configuration: configuration)
            guard let self, self.findRequestID == request,
                  self.webView === target else { return }
            self.findResultLabel.stringValue = (result?.matchFound ?? false) ? "" : "見つかりません"
        }
    }

    private func clearFindHighlights() {
        guard let target = webView else { return }
        Task { @MainActor [weak target] in
            guard let target else { return }
            _ = try? await target.evaluateJavaScript("window.getSelection()?.removeAllRanges()")
        }
    }

    /// Hiding or removing the focused page makes AppKit hand the keys to the
    /// window itself, so neither the browser nor the terminal gets Ctrl+Tab.
    /// Call before changing the shown page; the returned closure gives the
    /// keys back to the page now shown if the old page had them.
    private func keepPageFocus() -> () -> Void {
        guard let window = view.window,
              (window.firstResponder as? NSView)?.isDescendant(of: webViewContainer) == true else { return {} }
        return { [weak self, weak window] in
            guard let self, let window, window === self.view.window, Self.keysDropped(in: window) else { return }
            self.focusBrowserContent()
        }
    }

    /// AppKit gave the keys to the window itself (the view holding them was
    /// hidden or removed), so no pane takes them.
    static func keysDropped(in window: NSWindow) -> Bool {
        window.firstResponder == nil || window.firstResponder === window
    }

    /// Whether the image/PDF viewer of `tab` holds the keys.
    private func markupHasKeys(_ tab: BrowserPageTab) -> Bool {
        guard let markup = tab.markup else { return false }
        return (view.window?.firstResponder as? NSView)?.isDescendant(of: markup) == true
    }

    /// Gives the keys back to the browser after something in it that held them
    /// went away. Called by the window when the keys fell to the window itself.
    func takeBackDroppedKeys() {
        guard let window = view.window, Self.keysDropped(in: window) else { return }
        // Only a page or viewer that is shown in this window can take them.
        let target: NSView = visibleMarkup?.canvas ?? webView
        guard target.window === window, !target.isHiddenOrHasHiddenAncestor else { return }
        focusBrowserContent()
    }

    func cycleBrowserTab(_ action: GhosttyControlTabAction) {
        let count = browserTabCount
        guard count > 1, let current = activeTabIndexByContext[contextBucketKey()] else { return }
        let step = action == .nextTab ? 1 : -1
        let next = (current + step + count) % count
        selectBrowserTab(at: next)
        // Hiding the old page can move firstResponder back to the terminal.
        focusBrowserContent()
        tabBarScrollView.layoutSubtreeIfNeeded()
        let pills = tabBarStack.arrangedSubviews
        if pills.indices.contains(next) {
            pills[next].scrollToVisible(pills[next].bounds)
        }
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
        let restoreFocus = keepPageFocus()
        defer { restoreFocus() }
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
        clearAudioViewer(removedID)
        fastVideo.stop(removed.webView)
        removed.webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.selectionHandlerName)
        removed.webView.configuration.userContentController.removeScriptMessageHandler(forName: AudioEditorBridge.handlerName)
        removed.markup?.removeFromSuperview()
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
        for button in [pencilButton, originalButton] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.imagePosition = .imageOnly
            button.target = self
        }
        pencilButton.action = #selector(togglePencil)
        pencilButton.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: "赤入れ")
        pencilButton.toolTip = "PDF・画像に赤入れ（⌥ドラッグで移動）"
        pencilButton.isEnabled = false
        originalButton.action = #selector(toggleOriginal)
        originalButton.image = NSImage(systemSymbolName: "eye", accessibilityDescription: "原本表示")
        originalButton.toolTip = "WebKit の原本表示と赤入れ表示を切り替える"
        originalButton.isHidden = true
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

        findBar.translatesAutoresizingMaskIntoConstraints = false
        findBar.isHidden = true
        findField.placeholderString = "ページ内を検索"
        findField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        findField.drawsBackground = true
        findField.backgroundColor = theme.surface.nsColor
        findField.textColor = theme.text.nsColor
        findField.isEditable = true
        findField.isBezeled = true
        findField.bezelStyle = .roundedBezel
        findField.cell?.usesSingleLineMode = true
        findField.cell?.isScrollable = true
        findField.cell?.lineBreakMode = .byTruncatingTail
        findField.sendsSearchStringImmediately = true
        findField.sendsWholeSearchString = false
        findField.target = self
        findField.action = #selector(findFieldChanged(_:))
        findField.delegate = self
        findResultLabel.font = .systemFont(ofSize: 11)
        findResultLabel.textColor = theme.subtle.nsColor
        findResultLabel.alignment = .right
        findResultLabel.setContentHuggingPriority(.required, for: .horizontal)
        findResultLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        findPreviousButton.bezelStyle = .rounded
        findPreviousButton.controlSize = .small
        findPreviousButton.imagePosition = .imageOnly
        findPreviousButton.image = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "前を検索")
        findPreviousButton.toolTip = "前を検索 (⇧↩)"
        findPreviousButton.target = self
        findPreviousButton.action = #selector(findPrevious(_:))
        findNextButton.bezelStyle = .rounded
        findNextButton.controlSize = .small
        findNextButton.imagePosition = .imageOnly
        findNextButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "次を検索")
        findNextButton.toolTip = "次を検索 (↩)"
        findNextButton.target = self
        findNextButton.action = #selector(findNext(_:))
        findCloseButton.bezelStyle = .rounded
        findCloseButton.controlSize = .small
        findCloseButton.imagePosition = .imageOnly
        findCloseButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "検索を閉じる")
        findCloseButton.toolTip = "検索を閉じる (Esc)"
        findCloseButton.target = self
        findCloseButton.action = #selector(closeFindButtonTapped(_:))
        for button in [findPreviousButton, findNextButton, findCloseButton] {
            button.contentTintColor = theme.text.nsColor
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let findControls = NSStackView(views: [findResultLabel, findPreviousButton, findNextButton, findCloseButton])
        findControls.orientation = .horizontal
        findControls.alignment = .centerY
        findControls.spacing = 4
        findControls.translatesAutoresizingMaskIntoConstraints = false
        findControls.setContentHuggingPriority(.required, for: .horizontal)
        findControls.setContentCompressionResistancePriority(.required, for: .horizontal)
        findField.translatesAutoresizingMaskIntoConstraints = false
        findBar.addSubview(findField)
        findBar.addSubview(findControls)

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
            backButton, forwardButton, reloadButton, commentModeButton, pencilButton, originalButton, urlField, trailingControls
        ]
        for item in toolbarItems {
            item.translatesAutoresizingMaskIntoConstraints = false
            toolbar.addSubview(item)
        }
        // A sibling above the button, pinned to its corner, so the button keeps its size.
        commentCountBadge.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(commentCountBadge, positioned: .above, relativeTo: commentModeButton)
        NSLayoutConstraint.activate([
            commentCountBadge.centerXAnchor.constraint(equalTo: commentModeButton.trailingAnchor, constant: -2),
            commentCountBadge.topAnchor.constraint(equalTo: commentModeButton.topAnchor, constant: -3)
        ])

        for button in [backButton, forwardButton, reloadButton, commentModeButton, pencilButton, originalButton, zoomResetButton, openExternalButton] {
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
        root.addSubview(findBar)
        root.addSubview(separator)
        root.addSubview(webViewContainer)
        root.addSubview(selectionCommentButton)
        root.addSubview(commentTray)

        findBarTopConstraint = findBar.topAnchor.constraint(equalTo: toolbar.bottomAnchor)
        findBarHeightConstraint = findBar.heightAnchor.constraint(equalToConstant: 0)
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

            pencilButton.leadingAnchor.constraint(equalTo: commentModeButton.trailingAnchor, constant: 4),
            pencilButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            originalButton.leadingAnchor.constraint(equalTo: pencilButton.trailingAnchor, constant: 4),
            originalButton.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            urlField.leadingAnchor.constraint(equalTo: originalButton.trailingAnchor, constant: 6),
            urlField.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),
            urlField.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),

            trailingControls.leadingAnchor.constraint(equalTo: urlField.trailingAnchor, constant: 6),
            trailingControls.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor),
            trailingControls.centerYAnchor.constraint(equalTo: toolbar.centerYAnchor),

            findBarTopConstraint,
            findBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            findBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            findBarHeightConstraint,
            findField.leadingAnchor.constraint(equalTo: findBar.leadingAnchor, constant: 10),
            findField.centerYAnchor.constraint(equalTo: findBar.centerYAnchor),
            findField.trailingAnchor.constraint(equalTo: findControls.leadingAnchor, constant: -8),
            findControls.trailingAnchor.constraint(equalTo: findBar.trailingAnchor, constant: -10),
            findControls.centerYAnchor.constraint(equalTo: findBar.centerYAnchor),

            separator.topAnchor.constraint(equalTo: findBar.bottomAnchor, constant: 8),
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

        root.onFind = { [weak self] in self?.showFindBar() }
        root.ownsFirstResponder = { [weak self] in self?.isBrowserFocused ?? false }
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
        guard previousID != workspace.workspaceID else { return }
        currentWorkspaceID = workspace.workspaceID
        currentContextKey = nil
        switchReviewContext()
        if let saved = urlStore.urlString(for: workspace.workspaceID) {
            loadURLString(saved, persistToWorkspace: false)
        }
    }

    func activateContext(_ context: BrowserTabContext, savedURL: String?, pageZoom: Double, isVisible: Bool) {
        let changed = contextBucketKey() != context.key
        currentContextKey = context.key
        currentWorkspaceID = context.workspaceID
        if changed { switchReviewContext() }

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

    private func switchReviewContext() {
        commentPopover?.close()
        hideSelectionButton()
        updateActiveTabPanes([])
        commentTray.updateComments(queuedComments)
        commentTray.setSending(review.sending)
        refreshDocumentPins()
    }

    func updateActiveTabPanes(_ candidates: [TabPaneTarget]) {
        let panes = candidates.filter { target in
            guard let workspace = currentWorkspaceID else { return true }
            let key = contextBucketKey()
            return workspace == target.workspaceID && (key == workspace || key == "\(workspace)::\(target.tabID)")
        }
        activeTabPanes = panes
        selectedTargetPaneID = TabPaneTarget.resolveTargetPaneID(preferred: selectedTargetPaneID, candidates: panes)
        commentTray.updateTabPanes(panes, selectedPaneID: selectedTargetPaneID)
        activePopoverVC?.updateTabPanes(panes, selectedPaneID: selectedTargetPaneID)
    }

    func openURL(_ raw: String, inNewTab: Bool = true, persistToWorkspace: Bool = true) {
        guard let normalized = URLNormalizer.normalize(raw), URL(string: normalized) != nil else {
            LinkOpenLog.log("browser.open_url", ["result": .id("invalid_url"), "raw": .link(raw)])
            return
        }
        let key = contextBucketKey()
        var tabs = tabsByContext[key] ?? []
        let loadedView = viewIfLoaded

        // Reuse an already-open tab with the exact same URL.
        if let existingIdx = tabs.firstIndex(where: { $0.urlString == normalized }) {
            LinkOpenLog.log("browser.open_url", [
                "result": .id("reuse_tab"), "url": .link(normalized), "bucket": .id(key),
                "index": .int(existingIdx), "tabs": .int(tabs.count),
                "context": .id(currentContextKey), "hidden": .bool(loadedView?.isHidden),
                "in_window": .bool(loadedView.map { $0.window != nil }),
            ])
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

        let currentTab = activeTab()
        let openInNew = inNewTab && !(currentTab?.urlString.isEmpty ?? true)
        LinkOpenLog.log("browser.open_url", [
            "result": .id(openInNew ? "new_tab" : "current_tab"),
            "url": .link(normalized), "bucket": .id(key), "tabs": .int(tabs.count),
            "context": .id(currentContextKey), "hidden": .bool(loadedView?.isHidden),
            "in_window": .bool(loadedView.map { $0.window != nil }),
        ])
        if openInNew {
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
        pendingNavigationContext[ObjectIdentifier(tab.webView)] = currentContextKey ?? ""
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

    private func clearAudioViewer(_ wvID: ObjectIdentifier) {
        audioViewerOriginalURLByWebView.removeValue(forKey: wvID)
        audioBridgesByWebView.removeValue(forKey: wvID)?.stop()
        if let oldTmp = audioViewerTempFiles.removeValue(forKey: wvID) {
            try? FileManager.default.removeItem(at: oldTmp)
        }
    }

    private func loadFileInWebView(_ url: URL, in tab: BrowserPageTab) {
        let wvID = ObjectIdentifier(tab.webView)
        clearAudioViewer(wvID)
        if BrowserFolder.isFolder(url) {
            folderHandler.open(url, in: tab.webView)
            return
        }
        if url.isFileURL, isAudioSource(url.path) {
            // The waveform editor page plays the file; the app gives it the
            // waveform and saves its edits next to the file (or in Downloads).
            let html = audioEditorDocument(audioURL: url, title: url.lastPathComponent)
            let tmpURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ikesu-audio-viewer-\(tab.id.uuidString).html")
            do {
                try html.write(to: tmpURL, atomically: true, encoding: .utf8)
                videoViewerOriginalURLByWebView.removeValue(forKey: wvID)
                if let oldTmp = videoViewerTempFiles.removeValue(forKey: wvID) {
                    try? FileManager.default.removeItem(at: oldTmp)
                }
                renderedDocOriginalURLByWebView.removeValue(forKey: wvID)
                if let oldDocTmp = renderedDocTempFiles.removeValue(forKey: wvID) {
                    try? FileManager.default.removeItem(at: oldDocTmp)
                }
                let bridge = AudioEditorBridge(playable: url, originalName: url.lastPathComponent,
                                               originalFolder: url.deletingLastPathComponent())
                bridge.webView = tab.webView
                bridge.isCurrentPage = { [weak webView = tab.webView] in
                    webView?.url?.standardizedFileURL == tmpURL.standardizedFileURL
                }
                audioViewerOriginalURLByWebView[wvID] = url
                audioViewerTempFiles[wvID] = tmpURL
                audioBridgesByWebView[wvID] = bridge
                tab.webView.loadFileURL(tmpURL, allowingReadAccessTo: URL(fileURLWithPath: "/"))
                return
            } catch {
                // Fall back to direct file load if the editor page cannot be written.
            }
        }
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
           LocalDocumentRenderer.shouldRender(url) || LocalDocumentRenderer.isVideoFile(url) || (url.isFileURL && isAudioSource(url.path)) {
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
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.begin { [weak self] response in
            if response == .OK, let url = panel.url {
                self?.loadURLString(url.absoluteString)
            }
        }
    }

    /// The file a tab shows and its MIME type.
    struct ShownFile {
        let url: URL
        let mimeType: String
    }

    /// The file a tab shows: the original behind the video or audio viewer
    /// while that viewer is still on screen, or the page itself when it is an
    /// image, video, audio file or PDF. Any other page shows no file.
    func shownFile(in webView: WKWebView) -> ShownFile? {
        let wvID = ObjectIdentifier(webView)
        guard let url = webView.url else { return nil }
        if url.isFileURL {
            let current = url.standardizedFileURL
            if let original = videoViewerOriginalURLByWebView[wvID], videoViewerTempFiles[wvID]?.standardizedFileURL == current {
                return ShownFile(url: original, mimeType: "video/*")
            }
            if let original = audioViewerOriginalURLByWebView[wvID], audioViewerTempFiles[wvID]?.standardizedFileURL == current {
                return ShownFile(url: original, mimeType: "audio/*")
            }
        }
        guard url.isFileURL || url.scheme == "http" || url.scheme == "https",
              let mime = tab(for: webView)?.mimeTypeByURL[url], BrowserFileActions.isFileMIMEType(mime) else { return nil }
        return ShownFile(url: url, mimeType: mime)
    }

    func shownFileURL(in webView: WKWebView) -> URL? {
        shownFile(in: webView)?.url
    }

    private func menuWebView(_ sender: Any?) -> WKWebView? {
        ((sender as? NSMenuItem)?.representedObject as? WKWebView) ?? activeTab()?.webView
    }

    @objc func copyActiveShownFile(_ sender: Any?) {
        if let webView = menuWebView(sender) { copyShownFile(in: webView) }
    }

    @objc func downloadActiveShownFile(_ sender: Any?) {
        if let webView = menuWebView(sender) { downloadShownFile(in: webView) }
    }

    /// A local file for the shown file, on the main thread. A remote file is
    /// fetched into its own folder (returned for cleanup): an image or PDF
    /// from the bytes WebKit showed, anything else with WebKit's own session,
    /// refusing an error page or a different kind of file.
    private func obtainShownFile(_ shown: ShownFile, in webView: WKWebView, completion: @escaping (Result<(file: URL, folder: URL?), Error>) -> Void) {
        if shown.url.isFileURL {
            completion(.success((shown.url, nil)))
            return
        }
        let folder: URL
        do {
            folder = try BrowserFileActions.makeFetchFolder()
        } catch {
            completion(.failure(error))
            return
        }
        let fail: (Error) -> Void = { error in
            try? FileManager.default.removeItem(at: folder)
            completion(.failure(error))
        }
        var name = shown.url.lastPathComponent.isEmpty || shown.url.lastPathComponent == "/" ? "download" : shown.url.lastPathComponent
        if URL(fileURLWithPath: name).pathExtension.isEmpty, let ext = UTType(mimeType: shown.mimeType)?.preferredFilenameExtension {
            name += "." + ext
        }
        let target = BrowserDownloadPolicy.uniqueDestinationURL(in: folder, suggestedFilename: name)
        if shown.mimeType.hasPrefix("image/") || shown.mimeType == "application/pdf", webView.url == shown.url {
            webView.createWebArchiveData { result in
                guard let archive = try? result.get() else {
                    fail(BrowserFileActions.Failure.badResponse("表示中のデータを取り出せませんでした"))
                    return
                }
                // Parsing and writing a large PDF stays off the main thread.
                DispatchQueue.global(qos: .userInitiated).async {
                    let written: Result<URL, Error> = Result {
                        guard let plist = try PropertyListSerialization.propertyList(from: archive, format: nil) as? [String: Any],
                              let resource = plist["WebMainResource"] as? [String: Any],
                              let data = resource["WebResourceData"] as? Data, !data.isEmpty else {
                            throw BrowserFileActions.Failure.badResponse("表示中のデータを取り出せませんでした")
                        }
                        try data.write(to: target)
                        return target
                    }
                    DispatchQueue.main.async {
                        switch written {
                        case .success(let file): completion(.success((file, folder)))
                        case .failure(let error): fail(error)
                        }
                    }
                }
            }
            return
        }
        let fetch = BrowserShownFileFetch(folder: folder, expectedMIMEType: shown.mimeType) { [weak self] result in
            DispatchQueue.main.async {
                self?.shownFileFetches.removeAll { $0.folder == folder }
                switch result {
                case .success(let file): completion(.success((file, folder)))
                case .failure(let error): fail(error)
                }
            }
        }
        shownFileFetches.append((folder, fetch))
        webView.startDownload(using: URLRequest(url: shown.url)) { download in
            download.delegate = fetch
        }
    }

    func copyShownFile(in webView: WKWebView) {
        guard let shown = shownFile(in: webView) else { return }
        copySequence += 1
        let sequence = copySequence
        let changeCount = NSPasteboard.general.changeCount
        obtainShownFile(shown, in: webView) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                // A failure of an older copy says nothing over a newer one.
                guard sequence == self.copySequence else { return }
                self.commentTray.showStatus(success: false, message: "コピーできませんでした: \(error.localizedDescription)")
            case .success(let got):
                let isImage = shown.mimeType.hasPrefix("image/")
                DispatchQueue.global(qos: .userInitiated).async {
                    let prepared = Result { try BrowserFileActions.prepareCopy(of: got.file, isImage: isImage) }
                    DispatchQueue.main.async {
                        // A later copy, here or in another app, wins.
                        guard sequence == self.copySequence, NSPasteboard.general.changeCount == changeCount else {
                            if let folder = got.folder { try? FileManager.default.removeItem(at: folder) }
                            return
                        }
                        switch prepared {
                        case .failure(let error):
                            if let folder = got.folder { try? FileManager.default.removeItem(at: folder) }
                            self.commentTray.showStatus(success: false, message: "コピーできませんでした: \(error.localizedDescription)")
                        case .success(let copy):
                            guard BrowserFileActions.write(copy) else {
                                if let folder = got.folder { try? FileManager.default.removeItem(at: folder) }
                                self.commentTray.showStatus(success: false, message: "コピーできませんでした")
                                return
                            }
                            // The last remote copy stays for pasting; the one before it
                            // goes, unless the file just copied lives in it.
                            let keep = got.folder ?? BrowserFileActions.fetchFolder(containing: got.file)
                            if let old = self.lastCopiedFetchFolder, old != keep { try? FileManager.default.removeItem(at: old) }
                            self.lastCopiedFetchFolder = keep
                            let name = got.file.lastPathComponent
                            self.commentTray.showStatus(success: true, message: copy.pictureMissing ? "ファイルとしてコピーしました（絵にはできませんでした）: \(name)" : "コピーしました: \(name)")
                        }
                    }
                }
            }
        }
    }

    func downloadShownFile(in webView: WKWebView) {
        guard let shown = shownFile(in: webView) else { return }
        guard let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else {
            commentTray.showStatus(success: false, message: "ダウンロードフォルダが見つかりません")
            return
        }
        obtainShownFile(shown, in: webView) { [weak self] result in
            switch result {
            case .failure(let error):
                self?.commentTray.showStatus(success: false, message: "ダウンロードできませんでした: \(error.localizedDescription)")
            case .success(let got):
                DispatchQueue.global(qos: .userInitiated).async {
                    let saved = Result { try BrowserFileActions.saveCopy(of: got.file, into: downloads) }
                    if let folder = got.folder { try? FileManager.default.removeItem(at: folder) }
                    DispatchQueue.main.async {
                        switch saved {
                        case .success(let url):
                            self?.commentTray.showStatus(success: true, message: "ダウンロードしました: \((url.path as NSString).abbreviatingWithTildeInPath)")
                        case .failure(let error):
                            self?.commentTray.showStatus(success: false, message: "ダウンロードできませんでした: \(error.localizedDescription)")
                        }
                    }
                }
            }
        }
    }

    @objc private func openInExternalBrowser() {
        if let original = resolvedOriginalLocalURL(for: webView) {
            NSWorkspace.shared.open(original)
        } else if let current = webView.url {
            NSWorkspace.shared.open(current)
        } else if let normalized = URLNormalizer.normalize(urlField.stringValue), let url = URL(string: normalized) {
            NSWorkspace.shared.open(url)
        }
    }

    private var visibleMarkup: BrowserMarkupView? {
        guard let tab = activeTab(), !tab.original else { return nil }
        return tab.markup
    }

    private func refreshMarkup() {
        guard let tab = activeTab() else { return }
        // Follow a focused page when an image/PDF finishes loading or the user
        // toggles the original. Leave the terminal and URL editor alone.
        let responder = view.window?.firstResponder as? NSView
        let hiding: NSView? = visibleMarkup != nil ? tab.webView : tab.markup
        let transferFocus = hiding.map { responder?.isDescendant(of: $0) == true } ?? false
        tab.webView.isHidden = visibleMarkup != nil
        tab.markup?.isHidden = tab.original
        if transferFocus { focusBrowserContent() }
        tab.markup?.canvas.commenting = isCommentModeEnabled
        pencilButton.isEnabled = tab.markup != nil
        originalButton.isHidden = tab.markup == nil
        originalButton.state = tab.original ? .on : .off
        pencilButton.state = visibleMarkup?.isDrawing == true ? .on : .off
        pencilButton.image = NSImage(systemSymbolName: pencilButton.state == .on ? "pencil.circle.fill" : "pencil",
                                     accessibilityDescription: "赤入れ")
        pencilButton.contentTintColor = pencilButton.state == .on ? theme.accent.nsColor : theme.text.nsColor
        updateZoomBadge()
    }

    @objc func togglePencil() {
        guard let tab = activeTab(), let viewer = tab.markup else { return }
        let enable = !viewer.isDrawing || tab.original
        tab.original = false
        if enable { setCommentModeEnabled(false) }
        viewer.isDrawing = enable
        refreshMarkup()
        viewer.window?.makeFirstResponder(viewer.canvas)
    }

    @objc func toggleOriginal() {
        guard let tab = activeTab() else { return }
        commentPopover?.close()
        tab.original.toggle()
        refreshMarkup()
    }

    private func tab(for view: WKWebView) -> BrowserPageTab? {
        tabsByContext.values.lazy.flatMap { $0 }.first { $0.webView === view }
    }

    func webView(_ view: WKWebView, didCommit navigation: WKNavigation!) {
        fastVideo.stop(view)
        guard let tab = tab(for: view) else { return }
        tab.navigationID = UUID()
        tab.committedURL = view.backForwardList.currentItem?.url ?? view.url
        if !tab.mediaProgress.isEmpty {
            tab.mediaProgress.removeAll()
            samplePlayback()
        }
        // Reloading an image/PDF drops its viewer: hand the keys to the page
        // that loads the new one, and refreshMarkup moves them into it later.
        let hadKeys = markupHasKeys(tab)
        tab.markup?.removeFromSuperview()
        tab.markup = nil
        tab.original = false
        if view === webView {
            commentPopover?.close()
            refreshMarkup()
            if hadKeys { focusBrowserContent() }
        }
    }

    private func loadMarkup(for tab: BrowserPageTab) {
        guard let url = tab.committedURL,
              tab.mimeType == "application/pdf" || tab.mimeType.hasPrefix("image/") else { return }
        // The response of the next page changes the tab's type before this one
        // is gone.
        let navigationID = tab.navigationID, mimeType = tab.mimeType
        let load: (Data?) -> Void = { [weak tab, weak self] bytes in
            DispatchQueue.global(qos: .userInitiated).async {
                let data = url.isFileURL ? try? Data(contentsOf: url, options: .mappedIfSafe) : bytes
                let doc = data.flatMap { ReviewDocument(url: url, data: $0) }
                DispatchQueue.main.async { [weak self, weak tab] in
                    guard let self, let tab, tab.navigationID == navigationID else { return }
                    guard let doc else {
                        if tab === self.activeTab() {
                            self.commentTray.showStatus(success: false, message: "この原本は赤入れ表示に対応していません")
                        }
                        return
                    }
                    self.installMarkup(doc, mimeType: mimeType, in: tab)
                }
            }
        }
        if url.isFileURL {
            load(nil)
        } else {
            // Use WebKit's actual response, including authenticated and POST loads.
            // Never replay a request or fetch a URL supplied by page JavaScript.
            tab.webView.createWebArchiveData { result in
                guard let archive = try? result.get(),
                      let plist = try? PropertyListSerialization.propertyList(from: archive, format: nil) as? [String: Any],
                      let resource = plist["WebMainResource"] as? [String: Any] else { load(nil); return }
                load(resource["WebResourceData"] as? Data)
            }
        }
    }

    private func installMarkup(_ doc: ReviewDocument, mimeType: String, in tab: BrowserPageTab) {
        let viewer = BrowserMarkupView(document: doc)
        let hadKeys = markupHasKeys(tab)
        tab.markup?.removeFromSuperview()
        tab.markup = viewer
        viewer.isHidden = true
        viewer.translatesAutoresizingMaskIntoConstraints = false
        webViewContainer.addSubview(viewer)
        NSLayoutConstraint.activate([
            viewer.topAnchor.constraint(equalTo: webViewContainer.topAnchor),
            viewer.bottomAnchor.constraint(equalTo: webViewContainer.bottomAnchor),
            viewer.leadingAnchor.constraint(equalTo: webViewContainer.leadingAnchor),
            viewer.trailingAnchor.constraint(equalTo: webViewContainer.trailingAnchor)
        ])
        viewer.onZoom = { [weak self] in self?.updateZoomBadge() }
        viewer.fileMenu = { [weak self, weak tab] in
            guard let self, let tab, self.shownFileURL(in: tab.webView) != nil else { return nil }
            let menu = NSMenu()
            BrowserFileActions.insertItems(into: menu, target: self, copy: #selector(self.copyActiveShownFile(_:)), download: #selector(self.downloadActiveShownFile(_:)), representedObject: tab.webView)
            menu.removeItem(at: menu.numberOfItems - 1)
            return menu
        }
        syncCommentModeToWebView(tab.webView)
        if currentContextTabs().contains(where: { $0 === tab }) { viewer.canvas.setPins(pinnedComments) }
        viewer.canvas.onComment = { [weak self, weak viewer] page, location, rect in
            guard let self, let viewer, self.visibleMarkup === viewer else { return }
            let selection = BrowserSelectionContext(quote: "", pageURL: doc.url.absoluteString,
                                                   pageTitle: doc.url.lastPathComponent,
                                                   sourceFilePath: doc.url.isFileURL ? doc.url.path : nil,
                                                   location: location)
            do {
                let images = try page.capture(location)
                self.onRequestRefreshPanes?()
                self.presentCommentPopover(for: selection, images: images, anchorView: viewer.canvas, rect: rect)
            } catch {
                self.commentTray.showStatus(success: false, message: "指摘画像を作成できませんでした")
            }
        }
        if mimeType == "image/gif" && !isCommentModeEnabled { tab.original = true }
        if tab === activeTab() {
            refreshMarkup()
            if hadKeys, let window = view.window, Self.keysDropped(in: window) { focusBrowserContent() }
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
        if let viewer = visibleMarkup { viewer.setZoom(viewer.zoom * 1.25); return }
        webView.pageZoom = BrowserZoomPolicy.nextZoomIn(from: Double(webView.pageZoom))
        updateZoomBadge()
        repositionFloatingCommentButton()
        onPageZoomChanged?(Double(webView.pageZoom))
    }

    @objc func zoomOutBrowser() {
        if let viewer = visibleMarkup { viewer.setZoom(viewer.zoom / 1.25); return }
        webView.pageZoom = BrowserZoomPolicy.nextZoomOut(from: Double(webView.pageZoom))
        updateZoomBadge()
        repositionFloatingCommentButton()
        onPageZoomChanged?(Double(webView.pageZoom))
    }

    @objc func resetBrowserZoom() {
        if let viewer = visibleMarkup { viewer.setZoom(viewer.fit); return }
        webView.pageZoom = BrowserZoomPolicy.defaultZoom
        webView.magnification = 1.0
        updateZoomBadge()
        repositionFloatingCommentButton()
        onPageZoomChanged?(Double(webView.pageZoom))
    }

    private func updateZoomBadge() {
        if let tab = activeTab() { fitPlainImage(in: tab) }
        let zoom = Double(visibleMarkup?.zoom ?? webView.pageZoom)
        if abs(zoom - (visibleMarkup.map { Double($0.fit) } ?? BrowserZoomPolicy.defaultZoom)) < 0.005 {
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
        if enabled {
            activeTab()?.original = false
            markup?.isDrawing = false
        }
        refreshMarkup()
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
        let jsFlag = isCommentModeEnabled && tab(for: targetWebView)?.markup == nil ? "true" : "false"
        targetWebView.evaluateJavaScript("window.__ikesuSetCommentMode && window.__ikesuSetCommentMode(\(jsFlag))", completionHandler: nil)
    }

    private func upsertPinInWebView(_ pin: BrowserPinnedComment, openBubble: Bool, targetWebView: WKWebView? = nil) {
        let wv = targetWebView ?? webView
        guard let wv else { return }
        if pin.comment.selection.location != nil {
            refreshDocumentPins(open: openBubble ? pin.comment.id : nil)
            return
        }
        if pin.comment.selection.sceneTime != nil {
            syncSceneCommentsToWebView(wv)
            return
        }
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
        if targetWebView === webView { updateCommentBadge() }
        guard let currentURL = commentPageURL(of: targetWebView), !currentURL.isEmpty else { return }
        let matching = pinnedComments.filter {
            $0.comment.selection.location == nil && $0.comment.selection.sceneTime == nil
                && $0.comment.selection.pageURL == currentURL
        }
        for pin in matching {
            upsertPinInWebView(pin, openBubble: false, targetWebView: targetWebView)
        }
        syncSceneCommentsToWebView(targetWebView)
    }

    /// The video viewer marks its thumbnails from this list, also when the
    /// scenes are found only after it.
    private func syncSceneCommentsToWebView(_ targetWebView: WKWebView) {
        let pageURL = commentPageURL(of: targetWebView)
        let list: [[String: Any]] = pinnedComments.compactMap { pin in
            guard let time = pin.comment.selection.sceneTime, pin.comment.selection.pageURL == pageURL else { return nil }
            return ["id": pin.comment.id.uuidString, "time": time, "comment": pin.comment.comment, "isSent": pin.isSent]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: list) else { return }
        targetWebView.evaluateJavaScript(
            "window.__ikesuSetSceneComments && window.__ikesuSetSceneComments(\(String(decoding: data, as: UTF8.self)))",
            completionHandler: nil)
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
        if let canvas = visibleMarkup?.canvas {
            let viewport = canvas.visibleRect
            canvas.requestComment(at: CGPoint(x: viewport.midX, y: viewport.midY))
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

    private func presentCommentPopover(for selection: BrowserSelectionContext, images: [ReviewImage] = [],
                                       anchorView: NSView? = nil, rect: CGRect? = nil,
                                       editing: BrowserReviewComment? = nil) {
        if let previous = commentPopover {
            previous.animates = false
            previous.close()
        }

        let sourceReview = review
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
        popoverVC.contextImages = images
        if let editing {
            popoverVC.setDraftText(editing.comment)
            popoverVC.startsWithScreenshot = editing.screenshot != nil
            popoverVC.onDelete = { [weak self] in
                closeThisPopover()
                guard let self, self.review === sourceReview else { return }
                self.removeQueuedComment(id: editing.id)
            }
        }
        let prepare: (BrowserSelectionContext, String) -> BrowserReviewComment? = { [weak self, weak popoverVC] context, text in
            guard let self, let popoverVC, self.review === sourceReview else { return nil }
            let annotatedPNG: Data? = popoverVC.screenshotPNG.map { basePNG in
                ReviewImage.annotateScreenshot(
                    basePNG: basePNG,
                    pinNumber: self.review.pins.first { $0.comment.id == editing?.id }?.number ?? self.review.nextNumber,
                    commentText: text,
                    viewportPoint: context.viewportPoint,
                    viewportSize: context.viewportSize,
                    elementRect: context.elementRect,
                    pageZoom: self.visibleMarkup == nil ? (self.webView?.pageZoom ?? 1.0) : 1.0
                )
            }
            do {
                // Sent, being sent or deleted since the box opened: what is written now is a new comment.
                let kept = self.review.queue.first { $0.id == editing?.id && !self.review.sendingIDs.contains($0.id) }
                return BrowserReviewComment(id: kept?.id ?? UUID(), createdAt: kept?.createdAt ?? Date(),
                                            selection: context, comment: text,
                                            attachments: (kept?.attachments ?? []) + (try ReviewImage.save(popoverVC.images)),
                                            screenshot: ReviewImage.saveScreenshot(annotatedPNG))
            } catch {
                popoverVC.showError("画像を保存できませんでした。もう一度お試しください")
                return nil
            }
        }
        popoverVC.onAddComment = { [weak self] context, text in
            guard let item = prepare(context, text) else { return }
            closeThisPopover()
            self?.addQueuedComment(item)
        }
        popoverVC.onSendNow = { [weak self] context, text, target in
            guard let item = prepare(context, text) else { return }
            closeThisPopover()
            self?.addQueuedComment(item)
            self?.sendComments([item], to: target)
        }

        popover.contentViewController = popoverVC
        captureVisibleBrowser(into: popoverVC)

        self.commentPopover = popover
        self.activePopoverVC = popoverVC

        guard let source = anchorView ?? webView else { return }
        let anchor = rect ?? anchorRectInWebView()
        let preferredEdge: NSRectEdge = source.isFlipped ? .maxY : .minY
        popover.show(relativeTo: anchor, of: source, preferredEdge: preferredEdge)
    }

    /// Snapshot a clean (pin-free) view of the browser as the comment starts.
    /// Existing comment bubbles are temporarily hidden during the capture so
    /// subsequent comments never accumulate overlapping bubbles; the active
    /// comment's own pin and callout are composited when the user submits.
    func captureVisibleBrowser(into popoverVC: BrowserCommentPopoverViewController) {
        if let viewer = visibleMarkup {
            let rect = viewer.bounds
            guard !rect.isEmpty, let rep = viewer.bitmapImageRepForCachingDisplay(in: rect) else { return }
            viewer.cacheDisplay(in: rect, to: rep)
            popoverVC.setScreenshot(rep.representation(using: .png, properties: [:]))
            return
        }
        guard let webView, !webView.bounds.isEmpty else { return }
        let hidePinsJS = "(() => { const l = document.getElementById('__ikesu-pin-layer'); if (!l) return false; l.style.visibility = 'hidden'; return true; })()"
        let showPinsJS = "(() => { const l = document.getElementById('__ikesu-pin-layer'); if (l) l.style.visibility = ''; })()"
        webView.evaluateJavaScript(hidePinsJS) { [weak webView, weak popoverVC] _, _ in
            guard let webView, !webView.bounds.isEmpty else { return }
            webView.takeSnapshot(with: nil) { [weak webView, weak popoverVC] image, _ in
                webView?.evaluateJavaScript(showPinsJS, completionHandler: nil)
                popoverVC?.setScreenshot(image.flatMap(ReviewImage.pngData))
            }
        }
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

    func anchorRectInWebView(for viewportRect: CGRect? = nil) -> NSRect {
        let bounds = webView.bounds
        guard let rect = viewportRect ?? currentSelectionViewportRect else {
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

    private func refreshDocumentPins(open: UUID? = nil) {
        for tab in currentContextTabs() { tab.markup?.canvas.setPins(pinnedComments, open: open) }
        updateCommentBadge()
    }

    /// Counts pins of the page in view: web pins by page URL, document pins by file URL.
    func updateCommentBadge() {
        let pageURL = markup?.document.url.absoluteString ?? webView.flatMap(commentPageURL(of:))
        let count = BrowserCommentBadge.remaining(pinnedComments.map(\.comment), onPage: pageURL)
        commentCountBadge.setLabel(BrowserCommentBadge.label(for: count))
    }

    func addQueuedComment(_ item: BrowserReviewComment) {
        let selection = item.selection
        let pin: BrowserPinnedComment
        if let queued = review.queue.firstIndex(where: { $0.id == item.id }),
           let pinned = review.pins.firstIndex(where: { $0.comment.id == item.id }) {
            review.queue[queued] = item
            review.pins[pinned].comment = item
            pin = review.pins[pinned]
        } else {
            review.queue.append(item)
            pin = BrowserPinnedComment(comment: item, isSent: false, number: review.nextNumber)
            review.nextNumber += 1
            review.pins.append(pin)
        }
        commentTray.updateComments(queuedComments)
        commentTray.updateTabPanes(activeTabPanes, selectedPaneID: selectedTargetPaneID)

        if selection.location != nil {
            refreshDocumentPins(open: item.id)
            return
        }
        if !selection.quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let quotedID = jsStringLiteral(item.id.uuidString) {
            webView.evaluateJavaScript("window.__ikesuHighlightPendingSelection && window.__ikesuHighlightPendingSelection(\(quotedID))", completionHandler: nil)
        } else {
            webView.evaluateJavaScript("window.__ikesuClearSelection && window.__ikesuClearSelection()", completionHandler: nil)
        }
        upsertPinInWebView(pin, openBubble: true)
        hideSelectionButton()
        updateCommentBadge()
    }

    private func removeQueuedComment(id: UUID) {
        guard !review.sendingIDs.contains(id) else {
            commentTray.showStatus(success: false, message: "送信中のコメントは、送信が終わってから削除してください")
            return
        }
        review.queue.removeAll { $0.id == id }
        review.pins.removeAll { $0.comment.id == id }
        refreshDocumentPins()
        commentTray.updateComments(queuedComments)
        if let quotedID = jsStringLiteral(id.uuidString) {
            webView.evaluateJavaScript("window.__ikesuRemoveCommentHighlight && window.__ikesuRemoveCommentHighlight(\(quotedID))", completionHandler: nil)
            webView.evaluateJavaScript("window.__ikesuRemoveCommentPin && window.__ikesuRemoveCommentPin(\(quotedID))", completionHandler: nil)
        }
        syncSceneCommentsToWebView(webView)
    }

    private func clearAllQueuedComments() {
        let removedIDs = Set(queuedComments.map(\.id))
        review.queue.removeAll()
        review.pins.removeAll { removedIDs.contains($0.comment.id) }
        refreshDocumentPins()
        commentTray.updateComments(queuedComments)
        webView.evaluateJavaScript("window.__ikesuClearCommentHighlights && window.__ikesuClearCommentHighlights()", completionHandler: nil)
        for id in removedIDs {
            if let quotedID = jsStringLiteral(id.uuidString) {
                webView.evaluateJavaScript("window.__ikesuRemoveCommentPin && window.__ikesuRemoveCommentPin(\(quotedID))", completionHandler: nil)
            }
        }
        syncSceneCommentsToWebView(webView)
    }

    private func scrollToQueuedComment(_ item: BrowserReviewComment) {
        if item.selection.location != nil {
            guard let index = currentContextTabs().firstIndex(where: { $0.markup?.document.url.absoluteString == item.selection.pageURL }) else {
                commentTray.showStatus(success: false, message: "元のファイルを開いてください")
                return
            }
            selectBrowserTab(at: index)
            activeTab()?.original = false
            refreshMarkup()
            markup?.canvas.reveal(item.id)
            return
        }
        if let time = item.selection.sceneTime {
            guard item.selection.pageURL == commentPageURL(of: webView) else {
                commentTray.showStatus(success: false, message: "元の動画を開いてください")
                return
            }
            webView.evaluateJavaScript("window.__ikesuShowScene && window.__ikesuShowScene(\(time))", completionHandler: nil)
            return
        }
        if let quotedID = jsStringLiteral(item.id.uuidString) {
            webView.evaluateJavaScript("window.__ikesuScrollToComment && window.__ikesuScrollToComment(\(quotedID))", completionHandler: nil)
        }
    }

    private func sendAllQueuedComments(toPaneID targetPaneID: String?) {
        sendComments(queuedComments, to: targetPaneID)
    }

    func sendComments(_ items: [BrowserReviewComment], to target: String?) {
        let state = review
        let pending = Set(state.queue.map(\.id))
        guard !items.isEmpty, items.allSatisfy({ pending.contains($0.id) }) else { return }
        guard !state.sending else {
            commentTray.showStatus(success: false, message: "送信中のため一覧に追加しました")
            return
        }
        let pane = target ?? selectedTargetPaneID ?? TabPaneTarget.resolveTargetPaneID(preferred: nil, candidates: activeTabPanes)
        guard let pane, let destination = activeTabPanes.first(where: { $0.paneID == pane }),
              let send = onSendReviewTextToPane else {
            commentTray.showStatus(success: false, message: "送信先のペインが見つかりません")
            return
        }
        if items.contains(where: { !$0.attachments.isEmpty }),
           (destination.agent ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            commentTray.showStatus(success: false, message: "画像を受け取る AI ペインを選んでください")
            return
        }
        guard items.flatMap(\.attachments).allSatisfy({ FileManager.default.isReadableFile(atPath: $0.file.path) }) else {
            commentTray.showStatus(success: false, message: "添付画像を読み込めないため送信を中止しました")
            return
        }
        // A screenshot is optional context: never name a file the pane cannot open.
        let items = items.map { item in
            guard let shot = item.screenshot, !FileManager.default.isReadableFile(atPath: shot.path) else { return item }
            return item.droppingScreenshot()
        }
        let ids = Set(items.map(\.id))
        state.sending = true
        state.sendingIDs = ids
        commentTray.setSending(true)
        send(pane, BrowserCommentPromptFormatter.format(comments: items)) { [weak self] ok, msg in
            guard let self else { return }
            state.sending = false
            state.sendingIDs = []
            if ok {
                state.queue.removeAll { ids.contains($0.id) }
                for i in state.pins.indices where ids.contains(state.pins[i].comment.id) {
                    state.pins[i].isSent = true
                }
            }
            guard self.review === state else { return }
            self.commentTray.setSending(false)
            guard ok else {
                self.commentTray.showStatus(success: false, message: msg.isEmpty ? "\(pane) への送信に失敗しました" : msg)
                return
            }
            self.commentTray.updateComments(self.queuedComments)
            for pin in state.pins where ids.contains(pin.comment.id) {
                if pin.comment.selection.location == nil, pin.comment.selection.sceneTime == nil,
                   pin.comment.selection.pageURL == self.commentPageURL(of: self.webView) {
                    self.upsertPinInWebView(pin, openBubble: false)
                }
            }
            self.syncSceneCommentsToWebView(self.webView)
            self.refreshDocumentPins()
            self.commentTray.showStatus(success: true, message: "✅ \(pane) へ \(items.count)件のコメントを送信しました")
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
        if message.name == Self.mediaHandler {
            guard let view = message.webView, let tab = tab(for: view),
                  let body = message.body as? [String: Any], let id = body["id"] as? String,
                  let active = body["active"] as? Bool else { return }
            let wasPlaying = !tab.mediaProgress.isEmpty
            tab.mediaProgress[id] = active ? .now : nil
            let isPlaying = !tab.mediaProgress.isEmpty
            if wasPlaying != isPlaying { samplePlayback() }
            return
        }
        if message.name == AudioEditorBridge.handlerName {
            // Only the audio editor this pane opened in that tab is answered.
            if let sender = message.webView, let bridge = audioBridgesByWebView[ObjectIdentifier(sender)] {
                bridge.userContentController(userContentController, didReceive: message)
            }
            return
        }
        guard message.webView === webView, markup == nil, message.frameInfo.isMainFrame,
              message.name == Self.selectionHandlerName,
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
        case "scene_comment":
            // Asked for by name on one thumbnail, so comment mode need not be on.
            // Only the video viewer has scenes; any page can post this message.
            guard let shown = resolvedOriginalLocalURL(for: webView),
                  shown == videoViewerOriginalURLByWebView[ObjectIdentifier(webView)],
                  let parsed = parseSelectionPayload(body, allowEmptyQuote: true),
                  let time = parsed.context.sceneTime else { return }
            onRequestRefreshPanes?()
            let editing = queuedComments.last {
                $0.selection.pageURL == parsed.context.pageURL && $0.selection.sceneTime.map { abs($0 - time) < 0.001 } == true
            }
            presentCommentPopover(for: parsed.context, rect: anchorRectInWebView(for: parsed.rect), editing: editing)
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

    /// The address comments on this page are kept under: the file itself where
    /// the page is a viewer made for it, as parseSelectionPayload records it.
    private func commentPageURL(of webView: WKWebView) -> String? {
        (resolvedOriginalLocalURL(for: webView) ?? webView.url)?.absoluteString
    }

    private func resolvedOriginalLocalURL(for webView: WKWebView) -> URL? {
        let wvID = ObjectIdentifier(webView)
        if let folder = BrowserFolder.folder(ofPage: webView.url) { return folder }
        // Only while its viewer is still the page: the tab may have moved on.
        let current = webView.url?.standardizedFileURL
        for (originals, viewers) in [(renderedDocOriginalURLByWebView, renderedDocTempFiles),
                                     (videoViewerOriginalURLByWebView, videoViewerTempFiles),
                                     (audioViewerOriginalURLByWebView, audioViewerTempFiles)] {
            if let original = originals[wvID], viewers[wvID]?.standardizedFileURL == current { return original }
        }
        if let current = webView.url, current.isFileURL { return current }
        return nil
    }

    private func parseSelectionPayload(_ dict: [String: Any], allowEmptyQuote: Bool) -> (context: BrowserSelectionContext, rect: CGRect)? {
        let quote = (dict["quote"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !allowEmptyQuote && quote.isEmpty {
            return nil
        }
        let origLocalURL = resolvedOriginalLocalURL(for: webView)
        let rawPageURL = (dict["pageURL"] as? String) ?? webView.url?.absoluteString ?? ""
        let pageURL = origLocalURL?.absoluteString ?? rawPageURL
        let sourceFilePath: String? = origLocalURL?.path ?? {
            if let u = URL(string: rawPageURL), u.isFileURL, !u.path.isEmpty { return u.path }
            return nil
        }()
        let pageTitle = (dict["pageTitle"] as? String) ?? ""
        let heading = (dict["heading"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selector = (dict["selector"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let xpath = (dict["xpath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let elementTag = (dict["elementTag"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let elementText = (dict["elementText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let elementAttributes = (dict["elementAttributes"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let elementHTML = (dict["elementHTML"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let before = (dict["contextBefore"] as? String)
        let after = (dict["contextAfter"] as? String)
        let pageX = (dict["pageX"] as? NSNumber)?.doubleValue
        let pageY = (dict["pageY"] as? NSNumber)?.doubleValue

        let rectDict = dict["rect"] as? [String: Any]
        let x = (rectDict?["x"] as? NSNumber)?.doubleValue ?? 16
        let y = (rectDict?["y"] as? NSNumber)?.doubleValue ?? 40
        let w = (rectDict?["width"] as? NSNumber)?.doubleValue ?? 80
        let h = (rectDict?["height"] as? NSNumber)?.doubleValue ?? 18

        let elementRect: CGRect? = (dict["elementRect"] as? [String: Any]).flatMap { r in
            guard let rx = (r["x"] as? NSNumber)?.doubleValue,
                  let ry = (r["y"] as? NSNumber)?.doubleValue,
                  let rw = (r["width"] as? NSNumber)?.doubleValue,
                  let rh = (r["height"] as? NSNumber)?.doubleValue,
                  rw > 0, rh > 0 else { return nil }
            return CGRect(x: rx, y: ry, width: rw, height: rh)
        }
        let viewportPoint: CGPoint? = (dict["viewportPoint"] as? [String: Any]).flatMap { p in
            guard let vx = (p["x"] as? NSNumber)?.doubleValue,
                  let vy = (p["y"] as? NSNumber)?.doubleValue else { return nil }
            return CGPoint(x: vx, y: vy)
        }
        let viewportSize: CGSize? = (dict["viewportSize"] as? [String: Any]).flatMap { s in
            guard let sw = (s["width"] as? NSNumber)?.doubleValue,
                  let sh = (s["height"] as? NSNumber)?.doubleValue,
                  sw > 0, sh > 0 else { return nil }
            return CGSize(width: sw, height: sh)
        }
        let scrollOffset: CGPoint? = (dict["scrollOffset"] as? [String: Any]).flatMap { s in
            guard let sx = (s["x"] as? NSNumber)?.doubleValue,
                  let sy = (s["y"] as? NSNumber)?.doubleValue else { return nil }
            return CGPoint(x: sx, y: sy)
        }

        let context = BrowserSelectionContext(
            quote: quote,
            pageURL: pageURL,
            pageTitle: pageTitle,
            sourceFilePath: sourceFilePath,
            heading: (heading?.isEmpty == false) ? heading : nil,
            selector: (selector?.isEmpty == false) ? selector : nil,
            xpath: (xpath?.isEmpty == false) ? xpath : nil,
            elementTag: (elementTag?.isEmpty == false) ? elementTag : nil,
            elementText: (elementText?.isEmpty == false) ? elementText : nil,
            elementAttributes: (elementAttributes?.isEmpty == false) ? elementAttributes : nil,
            elementHTML: (elementHTML?.isEmpty == false) ? elementHTML : nil,
            elementRect: elementRect,
            viewportPoint: viewportPoint,
            viewportSize: viewportSize,
            scrollOffset: scrollOffset,
            contextBefore: before,
            contextAfter: after,
            pageX: pageX,
            pageY: pageY,
            sceneTime: (dict["sceneTime"] as? NSNumber)?.doubleValue
        )
        return (context, CGRect(x: x, y: y, width: w, height: h))
    }

    private func jsStringLiteral(_ value: String) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - NSTextFieldDelegate & WKNavigationDelegate

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if control === findField {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                let backwards = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
                performFind(backwards: backwards)
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                closeFindBar()
                return true
            }
            return false
        }
        if control === urlField, commandSelector == #selector(NSResponder.insertNewline(_:)) {
            loadURLString(urlField.stringValue)
            return true
        }
        return false
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if let ctx = pendingNavigationContext.removeValue(forKey: ObjectIdentifier(webView)), let navigation {
            trackedNavigations[ObjectIdentifier(navigation)] = ctx
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let wvID = ObjectIdentifier(webView)
        if let navigation, let ctx = trackedNavigations.removeValue(forKey: ObjectIdentifier(navigation)) {
            LinkOpenLog.log("browser.navigation", ["result": .id("finish"), "context": .id(ctx.isEmpty ? nil : ctx)])
        }
        // Going back shows a kept page without a response; its type is the one
        // it was loaded with, not the type of the page just left.
        if let tab = tab(for: webView), let url = tab.committedURL, let mime = tab.mimeTypeByURL[url] {
            tab.mimeType = mime
        }
        let effectiveURLString: String?
        if let folder = BrowserFolder.folder(ofPage: webView.url) {
            effectiveURLString = folder.absoluteString
        } else if let originalVideo = videoViewerOriginalURLByWebView[wvID],
           let tmpViewer = videoViewerTempFiles[wvID],
           webView.url?.standardizedFileURL == tmpViewer.standardizedFileURL {
            effectiveURLString = originalVideo.absoluteString
            populateBrowserVideoPoster(videoURL: originalVideo, into: webView)
            populateBrowserVideoScenes(videoURL: originalVideo, into: webView)
        } else if let originalAudio = audioViewerOriginalURLByWebView[wvID],
                  let tmpAudio = audioViewerTempFiles[wvID],
                  webView.url?.standardizedFileURL == tmpAudio.standardizedFileURL {
            effectiveURLString = originalAudio.absoluteString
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
            fitPlainImage(in: finishedTab)
            loadMarkup(for: finishedTab)
        }
        guard webView === self.webView else { return }
        if isFindBarVisible && !findField.stringValue.isEmpty {
            performFind(backwards: false)
        }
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

    /// What the pane cannot show is pointed out in Finder instead of being
    /// downloaded as a copy.
    private func openFolderItem(_ item: URL, inNewTab: Bool) {
        if BrowserFolder.kind(of: item) == .other {
            NSWorkspace.shared.activateFileViewerSelecting([item])
        } else if inNewTab {
            openURL(item.absoluteString, inNewTab: true)
        } else {
            loadURLString(item.absoluteString)
        }
    }

    /// WebKit's own image page (an animated GIF, the original view) follows
    /// the pane like the markup view: at 100% it is fitted again on every
    /// resize, zoomed by hand it keeps its size.
    private func fitPlainImage(in tab: BrowserPageTab) {
        guard tab.mimeType.hasPrefix("image/") else { return }
        let pane = tab.webView.bounds.size
        tab.webView.evaluateJavaScript("""
        ((zoom, width, height) => {
          const image = document.querySelector('body > img');
          if (!image?.naturalWidth) return;
          const fit = (w, h) => {
            const tall = image.naturalHeight > image.naturalWidth * 3;
            const scale = tall ? w / image.naturalWidth : Math.min(w / image.naturalWidth, h / image.naturalHeight);
            document.documentElement.style.overflowX = window.__ikesuImageZoom === 1 ? 'hidden' : '';
            document.body.style.cssText = 'margin:0;display:flex;min-height:100vh';
            image.style.cssText = `display:block;flex:none;margin:auto;width:${image.naturalWidth * scale}px;height:${image.naturalHeight * scale}px`;
          };
          if (window.__ikesuImageZoom === undefined)
            addEventListener('resize', () => { if (window.__ikesuImageZoom === 1) fit(innerWidth, innerHeight); });
          const last = window.__ikesuImageZoom;
          if (last === zoom) return;
          window.__ikesuImageZoom = zoom;
          // The page zoom scales a zoomed picture; only to or from 100% is it
          // fitted again (the resize the zoom causes may have come first).
          if (last === undefined || last === 1 || zoom === 1) fit(width, height);
          else document.documentElement.style.overflowX = '';
        })(\(Double(tab.webView.pageZoom)), \(pane.width), \(pane.height))
        """, completionHandler: nil)
    }

    private func populateBrowserVideoPoster(videoURL: URL, into targetWebView: WKWebView) {
        let expectedID = ObjectIdentifier(targetWebView)
        let navigation = tab(for: targetWebView)?.navigationID
        let isCurrent = { [weak self, weak targetWebView] in
            guard let self, let targetWebView else { return false }
            return self.tab(for: targetWebView)?.navigationID == navigation
                && self.videoViewerOriginalURLByWebView[expectedID] == videoURL
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak targetWebView] in
            guard DispatchQueue.main.sync(execute: isCurrent),
                  let dataURL = BrowserVideoScenes.posterDataURL(for: videoURL) else { return }
            DispatchQueue.main.async {
                guard isCurrent(), let targetWebView else { return }
                targetWebView.evaluateJavaScript("window.__ikesuSetVideoPoster && window.__ikesuSetVideoPoster('\(dataURL)')", completionHandler: nil)
            }
        }
    }

    private func populateBrowserVideoScenes(videoURL: URL, into targetWebView: WKWebView) {
        let expectedID = ObjectIdentifier(targetWebView)
        let navigation = tab(for: targetWebView)?.navigationID
        DispatchQueue.global(qos: .utility).async { [weak self, weak targetWebView] in
            let jsonStr = BrowserVideoScenes.payload(for: videoURL)
            DispatchQueue.main.async {
                guard let self, let targetWebView,
                      self.tab(for: targetWebView)?.navigationID == navigation,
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
        if let item = BrowserFolder.clickedItem(url) {
            decisionHandler(.cancel)
            // Only a click in the folder page itself.
            guard BrowserFolder.folder(ofPage: webView.url) != nil else { return }
            openFolderItem(item, inNewTab: navigationAction.modifierFlags.contains(.command) || navigationAction.buttonNumber == 2)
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
        if navigationResponse.isForMainFrame {
            let mime = navigationResponse.response.mimeType?.lowercased() ?? ""
            tab(for: webView)?.mimeType = mime
            if let url = navigationResponse.response.url {
                tab(for: webView)?.mimeTypeByURL[url] = mime
            }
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
        if let navigation, let ctx = trackedNavigations.removeValue(forKey: ObjectIdentifier(navigation)),
           !BrowserDownloadPolicy.shouldIgnoreNavigationError(error) {
            let nsError = error as NSError
            LinkOpenLog.log("browser.navigation", [
                "result": .id("provisional_fail"), "error_domain": .id(nsError.domain),
                "error_code": .int(nsError.code), "context": .id(ctx.isEmpty ? nil : ctx),
            ])
        }
        handleNavigationError(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if let navigation, let ctx = trackedNavigations.removeValue(forKey: ObjectIdentifier(navigation)),
           !BrowserDownloadPolicy.shouldIgnoreNavigationError(error) {
            let nsError = error as NSError
            LinkOpenLog.log("browser.navigation", [
                "result": .id("fail"), "error_domain": .id(nsError.domain),
                "error_code": .int(nsError.code), "context": .id(ctx.isEmpty ? nil : ctx),
            ])
        }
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

      function xpathOf(node) {
        let el = node && node.nodeType === Node.ELEMENT_NODE ? node : node && node.parentElement;
        if (!el || el.nodeType !== Node.ELEMENT_NODE) return null;
        const segments = [];
        while (el && el.nodeType === Node.ELEMENT_NODE) {
          const tag = el.tagName.toLowerCase();
          let index = 1;
          let sibling = el.previousElementSibling;
          while (sibling) {
            if (sibling.tagName === el.tagName) index += 1;
            sibling = sibling.previousElementSibling;
          }
          let hasSameNext = false;
          let next = el.nextElementSibling;
          while (next) {
            if (next.tagName === el.tagName) { hasSameNext = true; break; }
            next = next.nextElementSibling;
          }
          segments.unshift((index > 1 || hasSameNext) ? (tag + '[' + index + ']') : tag);
          el = el.parentElement;
        }
        return segments.length ? '/' + segments.join('/') : null;
      }

      function describeElement(node) {
        const el = node && node.nodeType === Node.ELEMENT_NODE ? node : node && node.parentElement;
        if (!el || el.nodeType !== Node.ELEMENT_NODE) return {};
        let tagSummary = el.tagName.toLowerCase();
        if (el.id) tagSummary += '#' + el.id;
        if (typeof el.className === 'string' && el.className.trim()) {
          const classes = el.className.trim().split(/\s+/).filter(c => !c.startsWith('__ikesu-')).slice(0, 3);
          if (classes.length) tagSummary += '.' + classes.join('.');
        }
        const attrNames = ['role', 'aria-label', 'name', 'alt', 'title', 'type', 'href', 'src'];
        const attrs = [];
        for (const a of attrNames) {
          const v = el.getAttribute && el.getAttribute(a);
          if (v && v.trim()) {
            const clean = v.trim().replace(/\s+/g, ' ').slice(0, 60);
            attrs.push(a + '="' + clean + '"');
          }
        }
        if (el.attributes) {
          for (let i = 0; i < el.attributes.length && attrs.length < 6; i++) {
            const attr = el.attributes[i];
            if (attr && attr.name && attr.name.startsWith('data-') && !attr.name.startsWith('data-ikesu-') && attr.value) {
              attrs.push(attr.name + '="' + String(attr.value).trim().replace(/\s+/g, ' ').slice(0, 40) + '"');
            }
          }
        }
        const rawText = (el.innerText || el.textContent || '').replace(/\s+/g, ' ').trim();
        const elementText = rawText ? rawText.slice(0, 120) : null;
        let elementHTML = null;
        try {
          const clone = el.cloneNode(false);
          const openTag = (clone.outerHTML || '').replace(/\s+/g, ' ').trim();
          elementHTML = openTag ? openTag.slice(0, 200) : null;
        } catch (_) {}
        let elementRect = null;
        try {
          const r = el.getBoundingClientRect();
          if (r && r.width > 0 && r.height > 0) {
            elementRect = { x: r.left, y: r.top, width: r.width, height: r.height };
          }
        } catch (_) {}
        return {
          xpath: xpathOf(el),
          elementTag: tagSummary,
          elementText,
          elementAttributes: attrs.length ? attrs.join(', ').slice(0, 180) : null,
          elementHTML,
          elementRect
        };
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

        const info = describeElement(range.startContainer);
        return {
          type: 'selection',
          quote,
          pageURL: window.location.href,
          pageTitle: document.title || '',
          heading: nearestHeading(range.startContainer),
          selector: cssPath(range.startContainer),
          xpath: info.xpath || null,
          elementTag: info.elementTag || null,
          elementText: info.elementText || null,
          elementAttributes: info.elementAttributes || null,
          elementHTML: info.elementHTML || null,
          elementRect: info.elementRect || null,
          viewportPoint: { x: rect.left + rect.width / 2, y: rect.top + rect.height / 2 },
          viewportSize: { width: window.innerWidth || 0, height: window.innerHeight || 0 },
          scrollOffset: { x: window.scrollX || 0, y: window.scrollY || 0 },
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

      function mediaControl(event) {
        const path = event.composedPath();
        if (path.some(node => node.matches && node.matches('#__ikesu-pin-layer, #timeline-strip, #ikesu-scene-comment'))) return true;
        return !event.altKey && path.some(node => node.matches && node.matches('video, audio'));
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
        if (mediaControl(e)) { mouseDownPoint = null; return; }
        mouseDownPoint = { x: e.clientX, y: e.clientY };
      }, true);

      document.addEventListener('click', (e) => {
        if (!commentModeEnabled) return;
        if (e.button !== 0) return;
        if (mediaControl(e)) { mouseDownPoint = null; return; }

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
        const info = describeElement(e.target);
        handler.postMessage({
          type: 'pin_click',
          quote: '',
          pageURL: window.location.href,
          pageTitle: document.title || '',
          heading: nearestHeading(e.target),
          selector: cssPath(e.target),
          xpath: info.xpath || null,
          elementTag: info.elementTag || null,
          elementText: info.elementText || null,
          elementAttributes: info.elementAttributes || null,
          elementHTML: info.elementHTML || null,
          elementRect: info.elementRect || null,
          viewportPoint: { x: e.clientX, y: e.clientY },
          viewportSize: { width: window.innerWidth || 0, height: window.innerHeight || 0 },
          scrollOffset: { x: window.scrollX || 0, y: window.scrollY || 0 },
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
        if (mediaControl(e)) { mouseDownPoint = null; return; }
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
        deleteBtn.className = '__ikesu-bubble-icon-btn __ikesu-bubble-done';
        deleteBtn.textContent = '✔';
        deleteBtn.title = '完了';
        deleteBtn.setAttribute('aria-label', '完了');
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

/// Green count badge (same green as sent comment pins on the page). Never takes clicks.
final class CommentCountBadgeView: NSView {
    static let green = NSColor(srgbRed: 0x10 / 255.0, green: 0xb9 / 255.0, blue: 0x81 / 255.0, alpha: 1)
    let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = Self.green.cgColor
        layer?.cornerRadius = 7
        label.font = .systemFont(ofSize: 9, weight: .bold)
        label.textColor = .white
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 14),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 14),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3)
        ])
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// nil hides the badge.
    func setLabel(_ text: String?) {
        label.stringValue = text ?? ""
        isHidden = text == nil
        setAccessibilityLabel(text.map { "このページに残っているコメント \($0)件" })
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
