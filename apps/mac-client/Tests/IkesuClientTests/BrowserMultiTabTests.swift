import XCTest
@testable import IkesuClientCore
@testable import IkesuClientUI

final class BrowserMultiTabTests: XCTestCase {
    @MainActor
    func testOpenURLInBrowserOpensDirectlyWithTargetURLAndSupportsMultipleTabs() {
        let store = WorkspaceURLStore()
        let pane = BrowserPaneViewController(urlStore: store, initialURLString: nil)
        _ = pane.view
        let term = FakeTerminalSurface()
        let split = MainSplitViewController(terminalSurface: term, browserPane: pane)
        _ = split.view

        let ctx = BrowserTabContext(workspaceID: "s102", workspaceLabel: "ikesu", tabID: "s102:t530")
        split.switchBrowserContext(ctx)
        XCTAssertTrue(split.isBrowserCollapsed)

        var openedURLs: [String] = []
        split.onManualURLOpened = { (_: Bool, url: String) in
            openedURLs.append(url)
        }

        // First Cmd+Click while browser is collapsed opens directly with that URL (not stale/welcome).
        split.openURLInBrowser("https://github.com/kazuph/ikesu", inNewTab: true)
        XCTAssertFalse(split.isBrowserCollapsed)
        XCTAssertEqual(pane.urlField.stringValue, "https://github.com/kazuph/ikesu")
        XCTAssertEqual(pane.browserTabCount, 1)
        XCTAssertEqual(openedURLs, ["https://github.com/kazuph/ikesu"])

        // Second distinct URL opens in a new browser tab.
        split.openURLInBrowser("https://github.com/kazuph/ikesu/releases", inNewTab: true)
        XCTAssertEqual(pane.browserTabCount, 2)
        XCTAssertEqual(pane.urlField.stringValue, "https://github.com/kazuph/ikesu/releases")
        XCTAssertEqual(pane.browserTabURLs, [
            "https://github.com/kazuph/ikesu",
            "https://github.com/kazuph/ikesu/releases"
        ])

        // Re-opening an already open URL switches back to that tab without duplicating it.
        split.openURLInBrowser("https://github.com/kazuph/ikesu", inNewTab: true)
        XCTAssertEqual(pane.browserTabCount, 2)
        XCTAssertEqual(pane.urlField.stringValue, "https://github.com/kazuph/ikesu")

        // Closing the first tab leaves the second tab active.
        pane.closeBrowserTab(at: 0)
        XCTAssertEqual(pane.browserTabCount, 1)
        XCTAssertEqual(pane.urlField.stringValue, "https://github.com/kazuph/ikesu/releases")

        // Every tab pill always renders a favicon (real or fallback icon).
        XCTAssertEqual(pane.tabBarStack.arrangedSubviews.count, 1)
        let iconViews = pane.tabBarStack.arrangedSubviews[0].subviews.compactMap { $0 as? NSImageView }
        XCTAssertEqual(iconViews.count, 1)
        XCTAssertNotNil(iconViews[0].image)

        // Closing the very last tab collapses the browser pane automatically.
        pane.closeBrowserTab(at: 0)
        XCTAssertTrue(split.isBrowserCollapsed)
    }

    func testLinkNavigationPolicyRoutesPlainClickToCurrentTabAndCmdClickToNewTab() {
        // Normal click on regular http link -> allow in current webView.
        XCTAssertEqual(
            BrowserLinkNavigationPolicy.decide(
                isLinkActivated: true,
                hasTargetFrame: true,
                isCommandPressed: false,
                isMiddleClick: false,
                isFileURL: false
            ),
            .allowInWebView
        )
        // Normal click on target="_blank" link -> navigate in current tab (never silently dropped).
        XCTAssertEqual(
            BrowserLinkNavigationPolicy.decide(
                isLinkActivated: true,
                hasTargetFrame: false,
                isCommandPressed: false,
                isMiddleClick: false,
                isFileURL: false
            ),
            .loadInCurrentTab
        )
        // Normal click on local file link -> load in current tab via loadFileInWebView.
        XCTAssertEqual(
            BrowserLinkNavigationPolicy.decide(
                isLinkActivated: true,
                hasTargetFrame: true,
                isCommandPressed: false,
                isMiddleClick: false,
                isFileURL: true
            ),
            .loadInCurrentTab
        )
        // Cmd+Click on regular link -> open in new tab.
        XCTAssertEqual(
            BrowserLinkNavigationPolicy.decide(
                isLinkActivated: true,
                hasTargetFrame: true,
                isCommandPressed: true,
                isMiddleClick: false,
                isFileURL: false
            ),
            .openInNewTab
        )
        // Cmd+Click on target="_blank" link -> open in new tab.
        XCTAssertEqual(
            BrowserLinkNavigationPolicy.decide(
                isLinkActivated: true,
                hasTargetFrame: false,
                isCommandPressed: true,
                isMiddleClick: false,
                isFileURL: false
            ),
            .openInNewTab
        )
        // Cmd+Click on local file link -> open in new tab.
        XCTAssertEqual(
            BrowserLinkNavigationPolicy.decide(
                isLinkActivated: true,
                hasTargetFrame: true,
                isCommandPressed: true,
                isMiddleClick: false,
                isFileURL: true
            ),
            .openInNewTab
        )
        // Middle click on link -> open in new tab.
        XCTAssertEqual(
            BrowserLinkNavigationPolicy.decide(
                isLinkActivated: true,
                hasTargetFrame: true,
                isCommandPressed: false,
                isMiddleClick: true,
                isFileURL: false
            ),
            .openInNewTab
        )
    }

    @MainActor
    func testCloseActiveBrowserTabOrCollapseClosesActiveTabThenCollapsesBrowser() {
        let store = WorkspaceURLStore()
        let pane = BrowserPaneViewController(urlStore: store, initialURLString: nil)
        _ = pane.view
        let term = FakeTerminalSurface()
        let split = MainSplitViewController(terminalSurface: term, browserPane: pane)
        _ = split.view

        let ctx = BrowserTabContext(workspaceID: "s200", workspaceLabel: "ikesu", tabID: "s200:t1")
        split.switchBrowserContext(ctx)
        XCTAssertTrue(split.isBrowserCollapsed)

        // When browser is already collapsed, Cmd+W is a safe no-op.
        split.closeActiveBrowserTabOrCollapse()
        XCTAssertTrue(split.isBrowserCollapsed)

        // Open 2 tabs -> first Cmd+W closes only the active tab.
        split.openURLInBrowser("https://example.com/first", inNewTab: true)
        split.openURLInBrowser("https://example.com/second", inNewTab: true)
        XCTAssertFalse(split.isBrowserCollapsed)
        XCTAssertEqual(pane.browserTabCount, 2)
        XCTAssertEqual(pane.urlField.stringValue, "https://example.com/second")

        split.closeActiveBrowserTabOrCollapse()
        XCTAssertFalse(split.isBrowserCollapsed)
        XCTAssertEqual(pane.browserTabCount, 1)
        XCTAssertEqual(pane.urlField.stringValue, "https://example.com/first")

        // Second Cmd+W closes the last tab and collapses the browser pane.
        split.closeActiveBrowserTabOrCollapse()
        XCTAssertTrue(split.isBrowserCollapsed)
    }

    @MainActor
    func testOpenNewBrowserTabExpandsBrowserAndFocusesURLBarWithoutDuplicateBlankTab() {
        let store = WorkspaceURLStore()
        let pane = BrowserPaneViewController(urlStore: store, initialURLString: nil)
        _ = pane.view
        let term = FakeTerminalSurface()
        let split = MainSplitViewController(terminalSurface: term, browserPane: pane)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = split
        split.view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        window.layoutIfNeeded()
        split.applyFrames()

        let ctx = BrowserTabContext(workspaceID: "s300", workspaceLabel: "ikesu", tabID: "s300:t1")
        split.switchBrowserContext(ctx)
        XCTAssertTrue(split.isBrowserCollapsed)

        // Cmd+T from a collapsed empty context opens the browser with 1 blank tab and focuses URL bar.
        split.openNewBrowserTab()
        XCTAssertFalse(split.isBrowserCollapsed)
        XCTAssertEqual(pane.browserTabCount, 1)
        XCTAssertEqual(pane.urlField.stringValue, "")
        let firstResponder = window.firstResponder
        XCTAssertTrue(firstResponder === pane.urlField || firstResponder === pane.urlField.currentEditor())

        // Cmd+T while already open appends a new blank tab and keeps focus in URL bar.
        split.openNewBrowserTab()
        XCTAssertEqual(pane.browserTabCount, 2)
        XCTAssertEqual(pane.urlField.stringValue, "")

        // Collapse via toggle while holding a real URL, then Cmd+T expands and opens a new blank tab.
        pane.closeBrowserTab(at: 1)
        pane.loadURLString("https://example.com/keep")
        XCTAssertEqual(pane.browserTabURLs, ["https://example.com/keep"])
        split.toggleBrowserPane()
        XCTAssertTrue(split.isBrowserCollapsed)

        split.openNewBrowserTab()
        XCTAssertFalse(split.isBrowserCollapsed)
        XCTAssertEqual(pane.browserTabURLs, ["https://example.com/keep", ""])
        XCTAssertEqual(pane.urlField.stringValue, "")
    }

    @MainActor
    func testReopenClosedBrowserTabRestoresTabsInLIFOOrderAndExpandsBrowser() {
        let store = WorkspaceURLStore()
        let pane = BrowserPaneViewController(urlStore: store, initialURLString: nil)
        _ = pane.view
        let term = FakeTerminalSurface()
        let split = MainSplitViewController(terminalSurface: term, browserPane: pane)
        _ = split.view

        let ctxA = BrowserTabContext(workspaceID: "s400", workspaceLabel: "ikesu", tabID: "s400:t1")
        let ctxB = BrowserTabContext(workspaceID: "s401", workspaceLabel: "other", tabID: "s401:t1")
        split.switchBrowserContext(ctxA)
        XCTAssertTrue(split.isBrowserCollapsed)

        // Safe no-op when no closed tabs exist.
        XCTAssertFalse(split.reopenClosedBrowserTab())
        XCTAssertTrue(split.isBrowserCollapsed)

        // Open 3 URL tabs + 1 blank tab; closing the blank tab must not enter closed history.
        split.openURLInBrowser("https://example.com/a", inNewTab: true)
        split.openURLInBrowser("https://example.com/b", inNewTab: true)
        split.openURLInBrowser("https://example.com/c", inNewTab: true)
        split.openNewBrowserTab()
        XCTAssertEqual(pane.browserTabCount, 4)
        split.closeActiveBrowserTabOrCollapse() // closes blank tab
        XCTAssertFalse(pane.hasClosedTabsInCurrentContext)
        XCTAssertEqual(pane.browserTabURLs, [
            "https://example.com/a",
            "https://example.com/b",
            "https://example.com/c"
        ])

        // Close middle tab via × button path, then rightmost tab via Cmd+W, then last tab via Cmd+W.
        pane.closeBrowserTab(at: 1) // closes b @ index 1
        XCTAssertEqual(pane.browserTabURLs, ["https://example.com/a", "https://example.com/c"])
        pane.selectBrowserTab(at: 1)
        split.closeActiveBrowserTabOrCollapse() // closes c @ index 1
        XCTAssertEqual(pane.browserTabURLs, ["https://example.com/a"])
        split.closeActiveBrowserTabOrCollapse() // closes a @ index 0 -> collapses browser
        XCTAssertTrue(split.isBrowserCollapsed)

        // Closed history is isolated per context.
        split.switchBrowserContext(ctxB)
        XCTAssertFalse(split.reopenClosedBrowserTab())
        XCTAssertTrue(split.isBrowserCollapsed)

        // Switch back to ctxA and reopen in LIFO order: a -> c -> b.
        split.switchBrowserContext(ctxA)
        XCTAssertTrue(split.reopenClosedBrowserTab())
        XCTAssertFalse(split.isBrowserCollapsed)
        XCTAssertEqual(pane.browserTabURLs, ["https://example.com/a"])
        XCTAssertEqual(pane.urlField.stringValue, "https://example.com/a")

        XCTAssertTrue(split.reopenClosedBrowserTab())
        XCTAssertEqual(pane.browserTabURLs, ["https://example.com/a", "https://example.com/c"])
        XCTAssertEqual(pane.urlField.stringValue, "https://example.com/c")

        XCTAssertTrue(split.reopenClosedBrowserTab())
        XCTAssertEqual(pane.browserTabURLs, [
            "https://example.com/a",
            "https://example.com/b",
            "https://example.com/c"
        ])
        XCTAssertEqual(pane.urlField.stringValue, "https://example.com/b")

        // Stack is now empty.
        XCTAssertFalse(split.reopenClosedBrowserTab())
    }
}

private final class FakeTerminalSurface: TerminalSurface {
    let view = NSView()
    var onProcessTerminated: ((Int32?) -> Void)?
    func start(executable: String, args: [String], environment: [String]?, currentDirectory: String?) {}
    func terminate() {}
    func focus() {}
}
