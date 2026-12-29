import AppKit
import XCTest
@testable import IkesuClientCore
@testable import IkesuClientUI

private final class DummyTerminalSurface: TerminalSurface {
    let dummyView = NSView(frame: .zero)
    var onProcessTerminated: ((Int32?) -> Void)?

    var view: NSView { dummyView }

    func start(executable: String, args: [String], environment: [String]?, currentDirectory: String?) {}
    func focus() {}
    func terminate() {}
}

final class ClientPreferencesTests: XCTestCase {
    @MainActor
    private func pumpRunLoop(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testClientPreferencesStoreDefaultsAndRoundTrip() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("ui-preferences.json")

        let store = ClientPreferencesStore(fileURL: fileURL)
        let defaults = store.snapshot()
        XCTAssertFalse(defaults.browserOpen)
        XCTAssertFalse(defaults.browserOnLeft)
        XCTAssertEqual(defaults.terminalFontZoomSteps, 0)
        XCTAssertEqual(defaults.browserPageZoom, BrowserZoomPolicy.defaultZoom, accuracy: 0.001)
        XCTAssertNil(defaults.dividerRatio)

        store.setTerminalFontZoomSteps(3)
        store.setBrowserPageZoom(1.25)
        store.setBrowserLayout(open: true, browserOnLeft: true)
        store.setDividerRatio(0.42)

        let reloaded = ClientPreferencesStore(fileURL: fileURL).snapshot()
        XCTAssertEqual(reloaded.terminalFontZoomSteps, 3)
        XCTAssertEqual(reloaded.browserPageZoom, 1.25, accuracy: 0.001)
        XCTAssertTrue(reloaded.browserOpen)
        XCTAssertTrue(reloaded.browserOnLeft)
        XCTAssertEqual(reloaded.dividerRatio ?? -1, 0.42, accuracy: 0.001)

        // Clamping guards
        store.setTerminalFontZoomSteps(999)
        store.setBrowserPageZoom(99.0)
        store.setDividerRatio(0.01)
        let clamped = ClientPreferencesStore(fileURL: fileURL).snapshot()
        XCTAssertEqual(clamped.terminalFontZoomSteps, TerminalFontZoomPolicy.maxSteps)
        XCTAssertEqual(clamped.browserPageZoom, BrowserZoomPolicy.levels.last!, accuracy: 0.001)
        XCTAssertEqual(clamped.dividerRatio ?? -1, 0.15, accuracy: 0.001)
    }

    func testTerminalFontZoomPolicyStepsAndRestoreBinding() {
        var steps = 0
        steps = TerminalFontZoomPolicy.apply(.zoomIn, to: steps)
        steps = TerminalFontZoomPolicy.apply(.zoomIn, to: steps)
        steps = TerminalFontZoomPolicy.apply(.zoomIn, to: steps)
        XCTAssertEqual(steps, 3)
        XCTAssertEqual(TerminalFontZoomPolicy.restoreBindingAction(forSteps: steps), "increase_font_size:3")

        steps = TerminalFontZoomPolicy.apply(.zoomOut, to: steps)
        XCTAssertEqual(steps, 2)
        XCTAssertEqual(TerminalFontZoomPolicy.restoreBindingAction(forSteps: steps), "increase_font_size:2")

        steps = TerminalFontZoomPolicy.apply(.reset, to: steps)
        XCTAssertEqual(steps, 0)
        XCTAssertNil(TerminalFontZoomPolicy.restoreBindingAction(forSteps: steps))

        steps = TerminalFontZoomPolicy.apply(.zoomOut, to: steps)
        steps = TerminalFontZoomPolicy.apply(.zoomOut, to: steps)
        XCTAssertEqual(steps, -2)
        XCTAssertEqual(TerminalFontZoomPolicy.restoreBindingAction(forSteps: steps), "decrease_font_size:2")

        XCTAssertEqual(
            TerminalFontZoomPolicy.apply(.zoomIn, to: TerminalFontZoomPolicy.maxSteps),
            TerminalFontZoomPolicy.maxSteps
        )
        XCTAssertEqual(
            TerminalFontZoomPolicy.apply(.zoomOut, to: TerminalFontZoomPolicy.minSteps),
            TerminalFontZoomPolicy.minSteps
        )
    }

    @MainActor
    func testGhosttyTerminalViewTracksAndNotifiesFontZoomSteps() {
        let terminalView = GhosttyTerminalView(
            theme: IkesuThemeLoader.palette(named: "tokyo-night"),
            initialFontZoomSteps: 2
        )
        XCTAssertEqual(terminalView.fontZoomSteps, 2)

        var recordedSteps: [Int] = []
        terminalView.onFontZoomStepsChanged = { steps in
            recordedSteps.append(steps)
        }
        var dispatchedBindings: [String] = []
        terminalView.onFontZoomBindingAction = { binding in
            dispatchedBindings.append(binding)
        }

        XCTAssertTrue(terminalView.performFontZoomAction(.zoomIn))
        XCTAssertTrue(terminalView.performFontZoomAction(.zoomOut))
        XCTAssertTrue(terminalView.performFontZoomAction(.reset))

        XCTAssertEqual(recordedSteps, [3, 2, 0])
        XCTAssertEqual(dispatchedBindings, ["increase_font_size:1", "decrease_font_size:1", "reset_font_size"])
        XCTAssertEqual(terminalView.fontZoomSteps, 0)
    }

    @MainActor
    func testBrowserPaneRestoresInitialPageZoomAndNotifiesChanges() {
        let store = WorkspaceURLStore()
        let browserPane = BrowserPaneViewController(
            urlStore: store,
            initialURLString: nil,
            initialPageZoom: 1.25
        )
        _ = browserPane.view

        XCTAssertEqual(Double(browserPane.webView.pageZoom), 1.25, accuracy: 0.001)
        XCTAssertFalse(browserPane.zoomResetButton.isHidden)
        XCTAssertEqual(browserPane.zoomResetButton.title, "125%")

        var changedZooms: [Double] = []
        browserPane.onPageZoomChanged = { zoom in
            changedZooms.append(zoom)
        }

        browserPane.zoomInBrowser()
        browserPane.resetBrowserZoom()

        XCTAssertEqual(changedZooms.count, 2)
        XCTAssertEqual(changedZooms[0], 1.5, accuracy: 0.001)
        XCTAssertEqual(changedZooms[1], 1.0, accuracy: 0.001)
        XCTAssertTrue(browserPane.zoomResetButton.isHidden)
    }

    @MainActor
    func testMainSplitViewDefaultsCollapsedAndIgnoresClosedSnapshots() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = WorkspaceURLStore(fileURL: tempDir.appendingPathComponent("urls.json"))

        let terminal = DummyTerminalSurface()
        let browser = BrowserPaneViewController(urlStore: store, initialURLString: nil)
        let splitVC = MainSplitViewController(
            terminalSurface: terminal,
            browserPane: browser,
            browserCollapsed: true
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = splitVC
        window.setContentSize(NSSize(width: 1200, height: 800))
        window.layoutIfNeeded()
        pumpRunLoop()

        XCTAssertTrue(splitVC.isBrowserCollapsed)
        XCTAssertEqual(splitVC.splitView.subviews, [splitVC.terminalContainerVC.view])
        XCTAssertEqual(splitVC.terminalContainerVC.view.frame.width, 1200, accuracy: 0.5)

        // Snapshot with revision == 0 keeps browser collapsed.
        splitVC.applyBrowserEvent(BrowserWatchEvent(
            event: "snapshot",
            browser: BrowserStateModel(open: false, side: "right", url: "", revision: 0)
        ))
        pumpRunLoop()
        XCTAssertTrue(splitVC.isBrowserCollapsed)
        XCTAssertEqual(splitVC.splitView.subviews, [splitVC.terminalContainerVC.view])

        // Snapshot with open == false also keeps browser collapsed.
        splitVC.applyBrowserEvent(BrowserWatchEvent(
            event: "snapshot",
            browser: BrowserStateModel(open: false, side: "right", url: "https://example.com", revision: 2)
        ))
        pumpRunLoop()
        XCTAssertTrue(splitVC.isBrowserCollapsed)
        XCTAssertEqual(splitVC.splitView.subviews, [splitVC.terminalContainerVC.view])

        // Explicit open event opens the browser split.
        splitVC.applyBrowserEvent(BrowserWatchEvent(
            event: "updated",
            action: "open",
            browser: BrowserStateModel(open: true, side: "left", url: "https://example.com", revision: 3)
        ))
        pumpRunLoop()
        XCTAssertFalse(splitVC.isBrowserCollapsed)
        XCTAssertTrue(splitVC.isBrowserOnLeft)
        XCTAssertEqual(splitVC.splitView.subviews, [browser.view, splitVC.terminalContainerVC.view])
    }

    func testResolveActiveTabIDPrefersFocusedVisiblePaneThenFirstPaneThenWorkspace() {
        let ws = WorkspaceItem(workspaceID: "s102", label: "ikesu", focused: true, activeTabID: "s102:t999")
        let panes = [
            TabPaneTarget(paneID: "p1", workspaceID: "s102", tabID: "s102:t530", focused: false),
            TabPaneTarget(paneID: "p2", workspaceID: "s102", tabID: "s102:t531", focused: true)
        ]
        XCTAssertEqual(
            ActiveClientViewResolver.resolveActiveTabID(visiblePanes: panes, focusedWorkspace: ws),
            "s102:t531"
        )

        let unfocusedPanes = [
            TabPaneTarget(paneID: "p1", workspaceID: "s102", tabID: "s102:t530", focused: false)
        ]
        XCTAssertEqual(
            ActiveClientViewResolver.resolveActiveTabID(visiblePanes: unfocusedPanes, focusedWorkspace: ws),
            "s102:t530"
        )

        XCTAssertEqual(
            ActiveClientViewResolver.resolveActiveTabID(visiblePanes: [], focusedWorkspace: ws),
            "s102:t999"
        )
    }

    func testLegacyBrowsersPreferOpenPageAndNeverReplaceSavedSpace() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("ui-preferences.json")
        try Data("""
        {"tabBrowsers":{
          "s1::s1:t1":{"open":false,"url":"closed"},
          "s1::s1:t2":{"open":true},
          "s1::s1:t3":{"open":true,"url":"page","dividerRatio":0.32,"pageZoom":1.5,"browserOnLeft":true},
          "s10":{"open":false},"s10::s10:t1":{"open":true,"url":"other"}
        }}
        """.utf8).write(to: file)
        let store = ClientPreferencesStore(fileURL: file)
        XCTAssertEqual(store.snapshot().browserScope, .space)
        let page = store.tabBrowserState(for: "s1::s1:t3")
        XCTAssertEqual(page.url, "page")
        XCTAssertEqual(store.tabBrowserState(for: "s1"), page)
        XCTAssertFalse(store.tabBrowserState(for: "s10").open)
        store.updateTabBrowserState(for: "s1") { $0.open = false }
        store.setBrowserScope(.tab)
        let restored = ClientPreferencesStore(fileURL: file)
        XCTAssertEqual(restored.snapshot().browserScope, .tab)
        XCTAssertEqual(restored.tabBrowserState(for: "s1::s1:t3"), page)
        restored.setBrowserScope(.space)
        XCTAssertFalse(restored.tabBrowserState(for: "s1").open)
    }

    func testBrowserOpenPublicationUsesLiveTabsAndReplacesFileAtomically() throws {
        var publisher: BrowserOpenPublisher? = BrowserOpenPublisher(instance: UUID().uuidString)
        let file = try XCTUnwrap(publisher?.file)
        var prefs = ClientPreferences(tabBrowsers: [
            "s1": TabBrowserState(open: true), "s1::s1:t2": TabBrowserState(open: true),
            "s1::s1:t3": TabBrowserState(open: true), "s2": TabBrowserState(open: true)
        ])
        let live: [String: Set<String>] = ["s1": ["s1:t1", "s1:t2"]]
        publisher?.publish(prefs, liveTabs: live, pending: [:])
        let original = try FileHandle(forReadingFrom: file)
        defer { try? original.close() }
        prefs.browserScope = .tab
        publisher?.publish(prefs, liveTabs: live, pending: [:])
        let decoder = JSONDecoder()
        typealias Snapshot = BrowserOpenPublisher.Snapshot
        XCTAssertEqual(try decoder.decode(Snapshot.self, from: original.readDataToEndOfFile()),
                       Snapshot(scope: .space, workspaces: ["s1"], tabs: []))
        XCTAssertEqual(try decoder.decode(Snapshot.self, from: Data(contentsOf: file)),
                       Snapshot(scope: .tab, workspaces: ["s1"], tabs: ["s1:t2"]))
        publisher?.publish(prefs, liveTabs: ["s1": ["s1:t1"]], pending: [:])
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        publisher?.publish(prefs, liveTabs: live, pending: [:])
        publisher = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testTabBrowserStatePersistenceIsolatesSpacesAndTabs() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("ui-preferences.json")

        let store = ClientPreferencesStore(fileURL: fileURL)
        store.setBrowserScope(.tab)
        let ctx1Key = BrowserTabContext(workspaceID: "s102", workspaceLabel: "ikesu", tabID: "s102:t530", scope: .tab).key
        let ctx2Key = BrowserTabContext(workspaceID: "s102", workspaceLabel: "ikesu", tabID: "s102:t531", scope: .tab).key
        let otherSpaceKey = BrowserTabContext(workspaceID: "s133", workspaceLabel: "sampleapp", tabID: "s133:t690", scope: .tab).key

        store.updateTabBrowserState(for: ctx1Key) { state in
            state.open = true
            state.browserOnLeft = true
            state.url = "http://localhost:5173/tab1"
            state.pageZoom = 1.25
        }

        let reloaded = ClientPreferencesStore(fileURL: fileURL)
        let s1 = reloaded.tabBrowserState(for: ctx1Key)
        let s2 = reloaded.tabBrowserState(for: ctx2Key)
        let sOther = reloaded.tabBrowserState(for: otherSpaceKey)

        XCTAssertTrue(s1.open)
        XCTAssertTrue(s1.browserOnLeft)
        XCTAssertEqual(s1.url, "http://localhost:5173/tab1")
        XCTAssertEqual(s1.pageZoom, 1.25, accuracy: 0.001)

        XCTAssertFalse(s2.open)
        XCTAssertNil(s2.url)
        XCTAssertFalse(sOther.open)
        XCTAssertNil(sOther.url)
    }

    @MainActor
    func testSharedBrowserFollowsTerminalTargetsAndScopeChanges() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let urlStore = WorkspaceURLStore(fileURL: tempDir.appendingPathComponent("urls.json"))
        let prefStore = ClientPreferencesStore(fileURL: tempDir.appendingPathComponent("prefs.json"))

        let terminal = DummyTerminalSurface()
        let browser = BrowserPaneViewController(urlStore: urlStore, initialURLString: nil)
        let splitVC = MainSplitViewController(
            terminalSurface: terminal,
            browserPane: browser,
            browserCollapsed: true,
            preferencesStore: prefStore
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = splitVC
        window.setContentSize(NSSize(width: 1200, height: 800))
        window.layoutIfNeeded()
        pumpRunLoop()

        let ctx1 = BrowserTabContext(workspaceID: "s102", workspaceLabel: "ikesu", tabID: "t1")
        let ctx2 = BrowserTabContext(workspaceID: "s102", workspaceLabel: "ikesu", tabID: "t2")
        let ctxOther = BrowserTabContext(workspaceID: "s133", workspaceLabel: "sampleapp", tabID: "t9")

        let publisher = BrowserOpenPublisher(instance: UUID().uuidString)
        splitVC.browserOpenPublisher = publisher
        splitVC.liveTabs = ["s102": ["t1", "t2"], "s133": ["t9"]]
        let bridge = IkesuBridge(explicitBin: nil, sessionName: "test")
        var switches = 0
        bridge.onActiveContextChanged = { context in
            switches += 1
            splitVC.switchBrowserContext(context)
        }
        bridge.onActiveTabPanesChanged = { browser.updateActiveTabPanes($0) }
        func select(_ context: BrowserTabContext, pane: String) {
            let workspace = WorkspaceItem(workspaceID: context.workspaceID, label: context.workspaceLabel, focused: true)
            let target = TabPaneTarget(paneID: pane, workspaceID: context.workspaceID, tabID: context.tabID, focused: true)
            bridge.updateBrowserSelection(workspace: workspace, tabID: context.tabID, targets: [target])
        }
        select(ctx1, pane: "p1")
        XCTAssertTrue(splitVC.isBrowserCollapsed)

        splitVC.toggleBrowserPane()
        browser.loadURLString("https://tab1.example.test")
        pumpRunLoop()
        XCTAssertFalse(splitVC.isBrowserCollapsed)
        XCTAssertEqual(browser.urlField.stringValue, "https://tab1.example.test")

        XCTAssertTrue(FileManager.default.fileExists(atPath: publisher.file.path))
        let shared = browser.webView
        let count = browser.browserTabCount
        select(ctx2, pane: "p2")
        XCTAssertEqual(switches, 1)
        XCTAssertEqual(ctx1.key, ctx2.key)
        XCTAssertEqual(browser.activeTabPanes.map(\.paneID), ["p2"])
        XCTAssertFalse(splitVC.isBrowserCollapsed)
        XCTAssertTrue(browser.webView === shared)
        XCTAssertEqual(browser.browserTabCount, count)
        XCTAssertEqual(browser.urlField.stringValue, "https://tab1.example.test")

        var layoutChanges = 0
        splitVC.onLayoutStateChanged = { _, _ in layoutChanges += 1 }
        splitVC.switchBrowserContext(BrowserTabContext(workspaceID: "s102", workspaceLabel: "renamed", tabID: "t2"))
        XCTAssertEqual(splitVC.currentBrowserContext?.workspaceLabel, "renamed")
        XCTAssertEqual(layoutChanges, 0)
        splitVC.toggleBrowserPane()
        XCTAssertFalse(FileManager.default.fileExists(atPath: publisher.file.path))
        select(ctx1, pane: "p1")
        XCTAssertTrue(splitVC.isBrowserCollapsed)
        select(ctx2, pane: "p2")
        splitVC.toggleBrowserPane()
        XCTAssertTrue(browser.webView === shared)

        prefStore.setBrowserScope(.tab)
        bridge.browserScope = .tab
        XCTAssertEqual(splitVC.currentBrowserContext?.key, "s102::t2")
        XCTAssertEqual(browser.activeTabPanes.map(\.paneID), ["p2"])
        XCTAssertTrue(splitVC.isBrowserCollapsed)
        splitVC.openURLInBrowser("https://tab2.example.test")
        let separate = browser.webView
        XCTAssertFalse(separate === shared)
        select(ctx1, pane: "p1")
        XCTAssertTrue(splitVC.isBrowserCollapsed)
        XCTAssertEqual(splitVC.splitView.subviews, [splitVC.terminalContainerVC.view])
        select(ctx2, pane: "p2")
        XCTAssertFalse(splitVC.isBrowserCollapsed)
        XCTAssertTrue(browser.webView === separate)
        XCTAssertEqual(browser.urlField.stringValue, "https://tab2.example.test")
        prefStore.setBrowserScope(.space)
        bridge.browserScope = .space
        XCTAssertTrue(browser.webView === shared)
        XCTAssertEqual(browser.activeTabPanes.map(\.paneID), ["p2"])
        XCTAssertEqual(browser.urlField.stringValue, "https://tab1.example.test")

        // Different space -> stays closed.
        splitVC.switchBrowserContext(ctxOther)
        pumpRunLoop()
        XCTAssertTrue(splitVC.isBrowserCollapsed)

        // Manually opening browser in ctxOther shows blank/welcome URL, NOT ctx1's URL.
        splitVC.toggleBrowserPane()
        pumpRunLoop()
        XCTAssertFalse(splitVC.isBrowserCollapsed)
        XCTAssertEqual(browser.urlField.stringValue, "")

        // Switching back to ctx1 restores open browser + tab1 URL.
        splitVC.switchBrowserContext(ctx1)
        pumpRunLoop()
        XCTAssertFalse(splitVC.isBrowserCollapsed)
        XCTAssertEqual(browser.urlField.stringValue, "https://tab1.example.test")
    }

    @MainActor
    func testApplyBrowserEventIgnoresOtherWorkspaceAndStartupSnapshot() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let urlStore = WorkspaceURLStore(fileURL: tempDir.appendingPathComponent("urls.json"))
        let prefStore = ClientPreferencesStore(fileURL: tempDir.appendingPathComponent("prefs.json"))

        let terminal = DummyTerminalSurface()
        let browser = BrowserPaneViewController(urlStore: urlStore, initialURLString: nil)
        let splitVC = MainSplitViewController(
            terminalSurface: terminal,
            browserPane: browser,
            browserCollapsed: true,
            preferencesStore: prefStore
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = splitVC
        window.setContentSize(NSSize(width: 1200, height: 800))
        window.layoutIfNeeded()
        pumpRunLoop()

        let ctxOther = BrowserTabContext(workspaceID: "s133", workspaceLabel: "sampleapp", tabID: "t9")
        splitVC.switchBrowserContext(ctxOther)
        XCTAssertTrue(splitVC.isBrowserCollapsed)

        // Startup snapshot with open == true must not open browser unprompted.
        splitVC.applyBrowserEvent(BrowserWatchEvent(
            event: "snapshot",
            browser: BrowserStateModel(open: true, side: "right", url: "https://stale.example.test", workspaceID: "s102", revision: 5)
        ))
        pumpRunLoop()
        XCTAssertTrue(splitVC.isBrowserCollapsed)

        // Updated event targeting s102 must not open browser while viewing s133.
        splitVC.applyBrowserEvent(BrowserWatchEvent(
            event: "updated",
            action: "open",
            browser: BrowserStateModel(open: true, side: "right", url: "https://s102.example.test", workspaceID: "s102", revision: 6)
        ))
        pumpRunLoop()
        XCTAssertTrue(splitVC.isBrowserCollapsed)

        // Updated event targeting s133 opens browser for s133 with its URL.
        splitVC.applyBrowserEvent(BrowserWatchEvent(
            event: "updated",
            action: "open",
            browser: BrowserStateModel(
                open: true,
                side: "left",
                url: "https://s133.example.test",
                workspaceID: "s133",
                workspaceURLs: ["s133": "https://s133.example.test"],
                revision: 7
            )
        ))
        pumpRunLoop()
        XCTAssertFalse(splitVC.isBrowserCollapsed)
        XCTAssertTrue(splitVC.isBrowserOnLeft)
        XCTAssertEqual(browser.urlField.stringValue, "https://s133.example.test")

        // Switching to s102 applies the queued background open event for s102.
        let ctxS102 = BrowserTabContext(workspaceID: "s102", workspaceLabel: "ikesu", tabID: "t1")
        splitVC.switchBrowserContext(ctxS102)
        pumpRunLoop()
        XCTAssertFalse(splitVC.isBrowserCollapsed)
        XCTAssertFalse(splitVC.isBrowserOnLeft)
        XCTAssertEqual(browser.urlField.stringValue, "https://s102.example.test")
    }
}
