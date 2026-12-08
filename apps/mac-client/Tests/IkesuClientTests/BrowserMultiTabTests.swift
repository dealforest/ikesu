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
}

private final class FakeTerminalSurface: TerminalSurface {
    let view = NSView()
    var onProcessTerminated: ((Int32?) -> Void)?
    func start(executable: String, args: [String], environment: [String]?, currentDirectory: String?) {}
    func terminate() {}
    func focus() {}
}
