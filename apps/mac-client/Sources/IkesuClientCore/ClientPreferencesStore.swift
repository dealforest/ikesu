import Foundation

/// Clamps and maps terminal font zoom step adjustments to Ghostty binding actions.
/// Whether the terminal tells ikesu that it lost focus when the keyboard leaves it inside the same window.
/// Ikesu.app's own browser, comment box or search field taking the keys is not leaving: the user is still in front
/// of this window and the space it shows. A blur there made ikesu think the user had gone, so a pending question's
/// dialog opened over the video they had just started in the browser. Only another terminal taking the keys is a
/// blur; leaving the app does not change the terminal's focus (as before).
public enum TerminalFocusPolicy {
    public static func reportsBlur(stillFirstResponder: Bool, anotherTerminalTookKeys: Bool) -> Bool {
        !stillFirstResponder && anotherTerminalTookKeys
    }
}

public enum TerminalFontZoomPolicy {
    public static let minSteps = -12
    public static let maxSteps = 24

    public static func clamped(_ steps: Int) -> Int {
        min(max(steps, minSteps), maxSteps)
    }

    public static func apply(_ action: BrowserZoomAction, to steps: Int) -> Int {
        let current = clamped(steps)
        switch action {
        case .zoomIn:
            return clamped(current + 1)
        case .zoomOut:
            return clamped(current - 1)
        case .reset:
            return 0
        }
    }

    public static func restoreBindingAction(forSteps steps: Int) -> String? {
        let clampedSteps = clamped(steps)
        if clampedSteps > 0 {
            return "increase_font_size:\(clampedSteps)"
        }
        if clampedSteps < 0 {
            return "decrease_font_size:\(-clampedSteps)"
        }
        return nil
    }
}

/// Browser state for one space or terminal tab.
public struct TabBrowserState: Codable, Equatable {
    public var open: Bool
    public var browserOnLeft: Bool
    public var url: String?
    public var pageZoom: Double
    public var dividerRatio: Double?

    public init(
        open: Bool = false,
        browserOnLeft: Bool = false,
        url: String? = nil,
        pageZoom: Double = BrowserZoomPolicy.defaultZoom,
        dividerRatio: Double? = nil
    ) {
        self.open = open
        self.browserOnLeft = browserOnLeft
        let trimmed = url?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.url = (trimmed?.isEmpty == false) ? trimmed : nil
        self.pageZoom = BrowserZoomPolicy.clamped(pageZoom)
        self.dividerRatio = ClientPreferences.clampedDividerRatio(dividerRatio)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let open = try container.decodeIfPresent(Bool.self, forKey: .open) ?? false
        let onLeft = try container.decodeIfPresent(Bool.self, forKey: .browserOnLeft) ?? false
        let url = try container.decodeIfPresent(String.self, forKey: .url)
        let zoom = try container.decodeIfPresent(Double.self, forKey: .pageZoom) ?? BrowserZoomPolicy.defaultZoom
        let ratio = try container.decodeIfPresent(Double.self, forKey: .dividerRatio)
        self.init(
            open: open,
            browserOnLeft: onLeft,
            url: url,
            pageZoom: zoom,
            dividerRatio: ratio
        )
    }
}

/// Persisted UI preferences for the Mac client across restarts and updates.
public struct ClientPreferences: Codable, Equatable {
    public var terminalFontZoomSteps: Int
    public var browserPageZoom: Double
    public var browserOpen: Bool
    public var browserOnLeft: Bool
    public var dividerRatio: Double?
    public var browserScope: BrowserScope
    public var tabBrowsers: [String: TabBrowserState]
    public var openMarkdownWithYunomi: Bool
    public var openFileLinksExternally: Bool

    public init(
        terminalFontZoomSteps: Int = 0,
        browserPageZoom: Double = BrowserZoomPolicy.defaultZoom,
        browserOpen: Bool = false,
        browserOnLeft: Bool = false,
        dividerRatio: Double? = nil,
        browserScope: BrowserScope = .space,
        tabBrowsers: [String: TabBrowserState] = [:],
        openMarkdownWithYunomi: Bool = true,
        openFileLinksExternally: Bool = false
    ) {
        self.terminalFontZoomSteps = TerminalFontZoomPolicy.clamped(terminalFontZoomSteps)
        self.browserPageZoom = BrowserZoomPolicy.clamped(browserPageZoom)
        self.browserOpen = browserOpen
        self.browserOnLeft = browserOnLeft
        self.dividerRatio = Self.clampedDividerRatio(dividerRatio)
        self.browserScope = browserScope
        self.tabBrowsers = tabBrowsers
        self.openMarkdownWithYunomi = openMarkdownWithYunomi
        self.openFileLinksExternally = openFileLinksExternally
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let steps = try container.decodeIfPresent(Int.self, forKey: .terminalFontZoomSteps) ?? 0
        let zoom = try container.decodeIfPresent(Double.self, forKey: .browserPageZoom) ?? BrowserZoomPolicy.defaultZoom
        let open = try container.decodeIfPresent(Bool.self, forKey: .browserOpen) ?? false
        let onLeft = try container.decodeIfPresent(Bool.self, forKey: .browserOnLeft) ?? false
        let ratio = try container.decodeIfPresent(Double.self, forKey: .dividerRatio)
        let tabBrowsers = try container.decodeIfPresent([String: TabBrowserState].self, forKey: .tabBrowsers) ?? [:]
        let openMarkdownWithYunomi = try container.decodeIfPresent(Bool.self, forKey: .openMarkdownWithYunomi) ?? true
        let openFileLinksExternally = try container.decodeIfPresent(Bool.self, forKey: .openFileLinksExternally) ?? false
        self.init(
            terminalFontZoomSteps: steps,
            browserPageZoom: zoom,
            browserOpen: open,
            browserOnLeft: onLeft,
            dividerRatio: ratio,
            browserScope: (try? container.decode(BrowserScope.self, forKey: .browserScope)) ?? .space,
            tabBrowsers: tabBrowsers,
            openMarkdownWithYunomi: openMarkdownWithYunomi,
            openFileLinksExternally: openFileLinksExternally
        )
    }

    // Retain the tab keys so switching back restores all of the user's tabs.
    // A saved space (even a closed one) always wins over its legacy entries.
    fileprivate mutating func inheritTabBrowsers() {
        guard browserScope == .space else { return }
        var best: [String: (key: String, rank: Int)] = [:]
        for (key, state) in tabBrowsers {
            guard let delimiter = key.range(of: "::") else { continue }
            let space = String(key[..<delimiter.lowerBound])
            guard !space.isEmpty, tabBrowsers[space] == nil else { continue }
            let rank = (state.open ? 2 : 0) + (state.url != nil ? 1 : 0)
            if let old = best[space], old.rank > rank || (old.rank == rank && old.key < key) { continue }
            best[space] = (key, rank)
        }
        for (space, winner) in best { tabBrowsers[space] = tabBrowsers[winner.key] }
    }

    public static func clampedDividerRatio(_ ratio: Double?) -> Double? {
        guard let ratio, ratio.isFinite else { return nil }
        return min(max(ratio, 0.15), 0.85)
    }
}

/// Thread-safe JSON store for persisting `ClientPreferences`.
public final class ClientPreferencesStore {
    private let fileURL: URL
    private var preferences: ClientPreferences = ClientPreferences()
    private let lock = NSLock()

    public static func defaultFileURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("IkesuClientDev", isDirectory: true)
            .appendingPathComponent("ui-preferences.json", isDirectory: false)
    }

    public init(fileURL: URL = ClientPreferencesStore.defaultFileURL()) {
        self.fileURL = fileURL
        load()
    }

    public func snapshot() -> ClientPreferences {
        lock.lock()
        defer { lock.unlock() }
        return preferences
    }

    public func setTerminalFontZoomSteps(_ steps: Int) {
        update { prefs in
            prefs.terminalFontZoomSteps = TerminalFontZoomPolicy.clamped(steps)
        }
    }

    public func setBrowserScope(_ scope: BrowserScope) {
        update { prefs in
            prefs.browserScope = scope
            prefs.inheritTabBrowsers()
        }
    }

    public func setBrowserPageZoom(_ zoom: Double) {
        update { prefs in
            prefs.browserPageZoom = BrowserZoomPolicy.clamped(zoom)
        }
    }

    public func setBrowserLayout(open: Bool, browserOnLeft: Bool) {
        update { prefs in
            prefs.browserOpen = open
            prefs.browserOnLeft = browserOnLeft
        }
    }

    public func setDividerRatio(_ ratio: Double) {
        update { prefs in
            prefs.dividerRatio = ClientPreferences.clampedDividerRatio(ratio)
        }
    }

    public func setOpenMarkdownWithYunomi(_ enabled: Bool) {
        update { prefs in
            prefs.openMarkdownWithYunomi = enabled
        }
    }

    public func setOpenFileLinksExternally(_ enabled: Bool) {
        update { prefs in
            prefs.openFileLinksExternally = enabled
        }
    }

    public func tabBrowserState(for contextKey: String) -> TabBrowserState {
        lock.lock()
        defer { lock.unlock() }
        if let existing = preferences.tabBrowsers[contextKey] {
            return existing
        }
        return TabBrowserState(
            open: false,
            browserOnLeft: preferences.browserOnLeft,
            url: nil,
            pageZoom: preferences.browserPageZoom,
            dividerRatio: preferences.dividerRatio
        )
    }

    public func updateTabBrowserState(for contextKey: String, _ mutate: (inout TabBrowserState) -> Void) {
        guard !contextKey.isEmpty else { return }
        update { prefs in
            var state = prefs.tabBrowsers[contextKey] ?? TabBrowserState(
                open: false,
                browserOnLeft: prefs.browserOnLeft,
                url: nil,
                pageZoom: prefs.browserPageZoom,
                dividerRatio: prefs.dividerRatio
            )
            mutate(&state)
            let trimmed = state.url?.trimmingCharacters(in: .whitespacesAndNewlines)
            state.url = (trimmed?.isEmpty == false) ? trimmed : nil
            state.pageZoom = BrowserZoomPolicy.clamped(state.pageZoom)
            state.dividerRatio = ClientPreferences.clampedDividerRatio(state.dividerRatio)
            prefs.tabBrowsers[contextKey] = state
        }
    }

    private func update(_ mutate: (inout ClientPreferences) -> Void) {
        lock.lock()
        var next = preferences
        mutate(&next)
        let changed = (next != preferences)
        preferences = next
        lock.unlock()

        if changed {
            persist(next)
        }
    }

    private func load() {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(ClientPreferences.self, from: data) else {
            preferences = ClientPreferences()
            return
        }
        preferences = decoded
        preferences.inheritTabBrowsers()
    }

    private func persist(_ snapshot: ClientPreferences) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
