import AppKit
import XCTest
@testable import IkesuClientCore
@testable import IkesuClientUI

private final class FakeTerminalSurface: TerminalSurface {
    let dummyView = NSView(frame: .zero)
    var onProcessTerminated: ((Int32?) -> Void)?

    var view: NSView { dummyView }

    func start(executable: String, args: [String], environment: [String]?, currentDirectory: String?) {}
    func focus() {}
    func terminate() {}
}

final class IkesuClientLayoutTests: XCTestCase {
    @MainActor
    private func pumpRunLoop(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    func testInitialSplitWidthUrlFieldAndTerminalInsets() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = WorkspaceURLStore(fileURL: tempDir.appendingPathComponent("urls.json"))

        let terminal = FakeTerminalSurface()
        let browser = BrowserPaneViewController(urlStore: store, initialURLString: nil)
        let splitVC = MainSplitViewController(terminalSurface: terminal, browserPane: browser)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.collectionBehavior = [.fullScreenPrimary]
        window.contentViewController = splitVC
        window.setContentSize(NSSize(width: 1440, height: 900))
        window.layoutIfNeeded()
        pumpRunLoop()

        XCTAssertEqual(splitVC.preferredContentSize, .zero)
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenPrimary))
        XCTAssertGreaterThanOrEqual(browser.view.frame.width, 620)
        XCTAssertGreaterThanOrEqual(browser.urlField.frame.width, 200)
        XCTAssertEqual(terminal.view.frame.minX, 10, accuracy: 0.5)
        XCTAssertEqual(terminal.view.frame.minY, 12, accuracy: 0.5)
        XCTAssertEqual(browser.decisionBar.frame.height, 0, accuracy: 0.5)
    }

    @MainActor
    func testRealSwiftTermSurfaceKeepsExactSplitWhenDecisionAppearsAndResolves() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = WorkspaceURLStore(fileURL: tempDir.appendingPathComponent("urls.json"))

        let terminal = SwiftTermSurface()
        let browser = BrowserPaneViewController(urlStore: store, initialURLString: "http://localhost:5173/preview")
        let splitVC = MainSplitViewController(terminalSurface: terminal, browserPane: browser)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1381, height: 880),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = splitVC
        window.setContentSize(NSSize(width: 1381, height: 880))
        window.layoutIfNeeded()
        pumpRunLoop()

        let initialLeftWidth = splitVC.terminalContainerVC.view.frame.width
        let initialRightWidth = browser.view.frame.width
        XCTAssertGreaterThanOrEqual(initialRightWidth, 620)

        let decision = DecisionPayload(
            decisionID: "dec-real-swiftterm",
            kind: "ask",
            title: "プロトタイプ確認: この画面で進めますか？",
            body: "WebView の内容を見ながら下部バーから回答できます",
            options: [
                DecisionOption(id: "approve", label: "承認して次へ", role: "approve"),
                DecisionOption(id: "rework", label: "差し戻す", role: "reject")
            ],
            allowText: true,
            multiSelect: false,
            origin: DecisionOrigin(workspaceLabel: "kazuph", tabLabel: "tab 1", paneID: "p1", agent: "codex"),
            status: "pending"
        )
        browser.decisionBar.applyEvent(DecisionWatchEvent(event: "created", decision: decision))
        window.layoutIfNeeded()
        pumpRunLoop(0.1)

        XCTAssertEqual(splitVC.terminalContainerVC.view.frame.width, initialLeftWidth, accuracy: 0.5)
        XCTAssertEqual(browser.view.frame.width, initialRightWidth, accuracy: 0.5)
        XCTAssertGreaterThan(browser.decisionBar.frame.height, 40)

        let resolved = DecisionPayload(decisionID: "dec-real-swiftterm", title: decision.title, options: [], status: "answered")
        browser.decisionBar.applyEvent(DecisionWatchEvent(event: "resolved", decision: resolved))
        window.layoutIfNeeded()
        pumpRunLoop(0.1)

        XCTAssertEqual(browser.decisionBar.frame.height, 0, accuracy: 0.5)
        XCTAssertEqual(splitVC.terminalContainerVC.view.frame.width, initialLeftWidth, accuracy: 0.5)
        XCTAssertEqual(browser.view.frame.width, initialRightWidth, accuracy: 0.5)
    }

    @MainActor
    func testWidenedBrowserPaneDoesNotSnapBackAcrossRunLoopAndDecisions() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = WorkspaceURLStore(fileURL: tempDir.appendingPathComponent("urls.json"))

        let terminal = SwiftTermSurface()
        let browser = BrowserPaneViewController(urlStore: store, initialURLString: "http://localhost:5173/very/long/path/that/should/never/force/layout")
        let splitVC = MainSplitViewController(terminalSurface: terminal, browserPane: browser)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = splitVC
        window.setContentSize(NSSize(width: 1440, height: 900))
        window.layoutIfNeeded()
        pumpRunLoop()

        // Widen the browser pane by moving the divider left.
        splitVC.splitView.setPosition(460, ofDividerAt: 0)
        window.layoutIfNeeded()
        pumpRunLoop(0.1)

        XCTAssertGreaterThanOrEqual(browser.view.frame.width, 900)

        let decision = DecisionPayload(
            decisionID: "dec-wide-check",
            kind: "ask",
            title: "非常に長い確認タイトルでもブラウザ側の横幅を押し戻さないことを確認する",
            body: "長い説明文と URL http://localhost:5173/preview が入ってもスプリット位置を維持します。",
            options: [
                DecisionOption(id: "approve", label: "承認して次へ", role: "approve"),
                DecisionOption(id: "rework", label: "修正を差し戻す", role: "reject")
            ],
            allowText: true,
            multiSelect: false,
            origin: DecisionOrigin(workspaceLabel: "ikesu-very-long-workspace-name", tabLabel: "main", paneID: "p1", agent: "codex"),
            status: "pending"
        )
        browser.decisionBar.applyEvent(DecisionWatchEvent(event: "created", decision: decision))
        window.layoutIfNeeded()
        pumpRunLoop(0.1)

        XCTAssertFalse(browser.decisionBar.isHidden)
        XCTAssertGreaterThan(browser.decisionBar.frame.height, 40)
        XCTAssertGreaterThanOrEqual(browser.view.frame.width, 900)

        let resolved = DecisionPayload(decisionID: "dec-wide-check", title: decision.title, options: [], status: "answered")
        browser.decisionBar.applyEvent(DecisionWatchEvent(event: "resolved", decision: resolved))
        window.layoutIfNeeded()
        pumpRunLoop(0.1)

        XCTAssertEqual(browser.decisionBar.frame.height, 0, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(browser.view.frame.width, 900)
    }

    @MainActor
    func testWindowExpansionScalesBothPanes() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = WorkspaceURLStore(fileURL: tempDir.appendingPathComponent("urls.json"))

        let terminal = SwiftTermSurface()
        let browser = BrowserPaneViewController(urlStore: store, initialURLString: nil)
        let splitVC = MainSplitViewController(terminalSurface: terminal, browserPane: browser)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = splitVC
        window.setContentSize(NSSize(width: 1440, height: 900))
        window.layoutIfNeeded()
        pumpRunLoop()

        window.setContentSize(NSSize(width: 1720, height: 1080))
        window.layoutIfNeeded()
        pumpRunLoop()

        let totalPaneWidth = splitVC.terminalContainerVC.view.frame.width + browser.view.frame.width
        XCTAssertGreaterThanOrEqual(totalPaneWidth, 1700)
        XCTAssertGreaterThanOrEqual(splitVC.terminalContainerVC.view.frame.height, 1070)
    }

    @MainActor
    func testSwapPanesPlacesBrowserOnLeftAndPreservesSplitOnDecision() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = WorkspaceURLStore(fileURL: tempDir.appendingPathComponent("urls.json"))

        let terminal = SwiftTermSurface()
        let browser = BrowserPaneViewController(urlStore: store, initialURLString: "http://localhost:5173/preview")
        let splitVC = MainSplitViewController(terminalSurface: terminal, browserPane: browser)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = splitVC
        window.setContentSize(NSSize(width: 1440, height: 900))
        window.layoutIfNeeded()
        pumpRunLoop()

        XCTAssertEqual(browser.openExternalButton.title, "")
        XCTAssertNotNil(browser.openExternalButton.image)

        let expectedTheme = IkesuThemeLoader.palette(named: "tokyo-night")
        let titlebarControls = TitlebarControlsAccessoryViewController(theme: expectedTheme)
        window.addTitlebarAccessoryViewController(titlebarControls)
        window.layoutIfNeeded()

        XCTAssertEqual(titlebarControls.swapButton.title, "")
        XCTAssertNotNil(titlebarControls.swapButton.image)
        XCTAssertEqual(titlebarControls.toggleBrowserButton.title, "")
        XCTAssertNotNil(titlebarControls.toggleBrowserButton.image)

        titlebarControls.updateState(isBrowserOnLeft: false, isBrowserCollapsed: false)
        XCTAssertEqual(titlebarControls.toggleBrowserButton.contentTintColor, expectedTheme.text.nsColor)

        splitVC.swapPanes()
        titlebarControls.updateState(isBrowserOnLeft: splitVC.isBrowserOnLeft, isBrowserCollapsed: splitVC.isBrowserCollapsed)
        window.layoutIfNeeded()
        pumpRunLoop()

        XCTAssertTrue(splitVC.isBrowserOnLeft)
        XCTAssertEqual(titlebarControls.toggleBrowserButton.contentTintColor, expectedTheme.text.nsColor)
        XCTAssertEqual(browser.view.frame.minX, 0, accuracy: 0.5)
        XCTAssertGreaterThan(splitVC.terminalContainerVC.view.frame.minX, browser.view.frame.width)

        let leftBrowserWidth = browser.view.frame.width
        let rightTermWidth = splitVC.terminalContainerVC.view.frame.width

        let decision = DecisionPayload(
            decisionID: "dec-swapped",
            kind: "ask",
            title: "入れ替え後も仕切り位置を維持するか確認",
            body: "ブラウザが左側にある状態でも幅を押し戻しません。",
            options: [DecisionOption(id: "approve", label: "承認", role: "approve")],
            allowText: true,
            status: "pending"
        )
        browser.decisionBar.applyEvent(DecisionWatchEvent(event: "created", decision: decision))
        window.layoutIfNeeded()
        pumpRunLoop(0.1)

        XCTAssertEqual(browser.view.frame.width, leftBrowserWidth, accuracy: 0.5)
        XCTAssertEqual(splitVC.terminalContainerVC.view.frame.width, rightTermWidth, accuracy: 0.5)

        let resolved = DecisionPayload(decisionID: "dec-swapped", title: decision.title, options: [], status: "answered")
        browser.decisionBar.applyEvent(DecisionWatchEvent(event: "resolved", decision: resolved))
        window.layoutIfNeeded()
        pumpRunLoop(0.1)

        XCTAssertEqual(browser.decisionBar.frame.height, 0, accuracy: 0.5)
        XCTAssertEqual(browser.view.frame.width, leftBrowserWidth, accuracy: 0.5)

        splitVC.swapPanes()
        window.layoutIfNeeded()
        pumpRunLoop()

        XCTAssertFalse(splitVC.isBrowserOnLeft)
        XCTAssertEqual(splitVC.terminalContainerVC.view.frame.minX, 0, accuracy: 0.5)
    }

    @MainActor
    func testCollapseAndExpandRemovesSplitDividerInBothOrientations() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = WorkspaceURLStore(fileURL: tempDir.appendingPathComponent("urls.json"))

        let terminal = SwiftTermSurface()
        let browser = BrowserPaneViewController(urlStore: store, initialURLString: "http://localhost:5173/preview")
        let splitVC = MainSplitViewController(terminalSurface: terminal, browserPane: browser)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = splitVC
        window.setContentSize(NSSize(width: 1440, height: 900))
        window.layoutIfNeeded()
        pumpRunLoop()

        let initialWebView = try XCTUnwrap(browser.webView)

        // Normal orientation (terminal left, browser right): collapse -> reopen -> collapse
        let initialBrowserWidth = browser.view.frame.width
        splitVC.toggleBrowserPane()
        window.layoutIfNeeded()
        pumpRunLoop()

        XCTAssertTrue(splitVC.isBrowserCollapsed)
        XCTAssertEqual(splitVC.splitView.subviews.count, 1)
        XCTAssertEqual(splitVC.terminalContainerVC.view.frame, splitVC.splitView.bounds)
        XCTAssertTrue(splitVC.splitView(splitVC.splitView, shouldHideDividerAt: 0))

        splitVC.toggleBrowserPane()
        window.layoutIfNeeded()
        pumpRunLoop()

        XCTAssertFalse(splitVC.isBrowserCollapsed)
        XCTAssertEqual(splitVC.splitView.subviews.count, 2)
        XCTAssertEqual(browser.view.frame.width, initialBrowserWidth, accuracy: 0.5)
        XCTAssertTrue(browser.webView === initialWebView)

        // Swapped orientation (browser left, terminal right): collapse -> reopen -> collapse
        splitVC.swapPanes()
        window.layoutIfNeeded()
        pumpRunLoop()
        let swappedBrowserWidth = browser.view.frame.width

        splitVC.toggleBrowserPane()
        window.layoutIfNeeded()
        pumpRunLoop()

        XCTAssertTrue(splitVC.isBrowserCollapsed)
        XCTAssertEqual(splitVC.splitView.subviews.count, 1)
        XCTAssertEqual(splitVC.terminalContainerVC.view.frame, splitVC.splitView.bounds)

        splitVC.toggleBrowserPane()
        window.layoutIfNeeded()
        pumpRunLoop()

        XCTAssertFalse(splitVC.isBrowserCollapsed)
        XCTAssertEqual(splitVC.splitView.subviews.count, 2)
        XCTAssertEqual(browser.view.frame.minX, 0, accuracy: 0.5)
        XCTAssertEqual(browser.view.frame.width, swappedBrowserWidth, accuracy: 0.5)
        XCTAssertTrue(browser.webView === initialWebView)

        splitVC.toggleBrowserPane()
        window.layoutIfNeeded()
        pumpRunLoop()

        XCTAssertEqual(splitVC.splitView.subviews.count, 1)
        XCTAssertEqual(splitVC.terminalContainerVC.view.frame, splitVC.splitView.bounds)
    }
}
