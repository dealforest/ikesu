import AppKit
import WebKit
import XCTest
@testable import IkesuClientCore
@testable import IkesuClientUI

/// A test process is never the active app, so its windows never become key.
/// This window reports the key state the test sets and gets the same
/// becomeKey/resignKey calls AppKit makes on a real key change.
private final class KeyStateWindow: IkesuWindow {
    var keyState = false
    override var isKeyWindow: Bool { keyState }

    func simulateBecomeKey() {
        keyState = true
        becomeKey()
    }

    func simulateResignKey() {
        keyState = false
        resignKey()
    }
}

final class BrowserFocusTests: XCTestCase {
    @MainActor
    private final class Harness {
        let folder: URL
        let browser: BrowserPaneViewController
        let terminal: GhosttyTerminalSurface
        let terminalView: GhosttyTerminalView
        let split: MainSplitViewController
        let window: KeyStateWindow
        var terminalActions = [GhosttyControlTabAction]()
        let context = BrowserTabContext(workspaceID: "w1", workspaceLabel: "one", tabID: "t1")
        let otherContext = BrowserTabContext(workspaceID: "w2", workspaceLabel: "two", tabID: "t2")

        init() throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            browser = BrowserPaneViewController(urlStore: WorkspaceURLStore(fileURL: folder.appendingPathComponent("urls.json")),
                                                initialURLString: nil)
            terminal = GhosttyTerminalSurface()
            terminalView = try XCTUnwrap(terminal.view as? GhosttyTerminalView)
            split = MainSplitViewController(terminalSurface: terminal, browserPane: browser)
            window = KeyStateWindow(contentRect: .zero, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.contentViewController = split
            window.setContentSize(NSSize(width: 1400, height: 600))
            window.layoutIfNeeded()
            terminalView.onControlTabAction = { [unowned self] in terminalActions.append($0) }
            split.switchBrowserContext(context)
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        func page(_ name: String) throws -> String {
            let file = folder.appendingPathComponent(name + ".html")
            try "<title>\(name)</title><h1>\(name)</h1>".write(to: file, atomically: true, encoding: .utf8)
            return file.absoluteString
        }

        func image(_ name: String) throws -> String {
            let file = folder.appendingPathComponent(name + ".png")
            try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC")).write(to: file)
            return file.absoluteString
        }

        /// Waits for `condition`, failing the test if it never holds.
        func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                  until condition: () -> Bool) async throws {
            for _ in 0..<300 {
                if condition() { return }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTFail("timed out waiting for \(what)", file: file, line: line)
        }

        /// Waits until the shown page has loaded (and an image has its viewer).
        func settle(file: StaticString = #filePath, line: UInt = #line) async throws {
            try await wait("the shown page to load", file: file, line: line) {
                let shown: WKWebView = browser.webView
                return !shown.isLoading && (shown.url?.pathExtension != "png" || browser.markup != nil)
            }
        }

        /// One more turn of the main loop, for work AppKit or the app defers.
        func turn() async throws {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        /// What a click on the page does: the page (or image viewer) takes the keys.
        func focusPage() {
            XCTAssertTrue(window.makeFirstResponder(browser.markup?.canvas ?? browser.webView))
        }

        var focusIsInBrowser: Bool {
            (window.firstResponder as? NSView)?.isDescendant(of: browser.view) == true
        }

        func controlTab(shift: Bool = false) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: shift ? [.control, .shift] : .control,
                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: shift ? "\u{19}" : "\t", charactersIgnoringModifiers: "\t",
                isARepeat: false, keyCode: GhosttyControlTabPolicy.tabKeyCode))
            window.sendEvent(event)
        }

        /// Ctrl+Tab and Ctrl+Shift+Tab move between browser tabs and never reach the terminal.
        func assertControlTabCyclesBrowser(_ label: String, file: StaticString = #filePath, line: UInt = #line) throws {
            XCTAssertTrue(focusIsInBrowser, "\(label): keys left the browser (first responder \(String(describing: window.firstResponder)))", file: file, line: line)
            let start = browser.webView
            let sent = terminalActions.count
            try controlTab()
            XCTAssertFalse(browser.webView === start, "\(label): Ctrl+Tab did not move to the next browser tab", file: file, line: line)
            try controlTab(shift: true)
            XCTAssertTrue(browser.webView === start, "\(label): Ctrl+Shift+Tab did not come back", file: file, line: line)
            XCTAssertEqual(terminalActions.count, sent, "\(label): the terminal received Ctrl+Tab", file: file, line: line)
            XCTAssertTrue(focusIsInBrowser, "\(label): keys left the browser after Ctrl+Tab", file: file, line: line)
        }

        private func border(in pane: NSView) -> PaneFocusBorderView? {
            pane.subviews.compactMap { $0 as? PaneFocusBorderView }.first { !$0.isHidden }
        }

        /// Checks the border as the window left it: nothing here refreshes it.
        func assertBorder(_ side: PaneFocusSide, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
            let browserBorder = border(in: browser.view)
            let terminalBorder = border(in: split.terminalContainerVC.view)
            XCTAssertEqual(browserBorder != nil, side == .browser, "\(label): browser border", file: file, line: line)
            XCTAssertEqual(terminalBorder != nil, side == .terminal, "\(label): terminal border", file: file, line: line)
            for shown in [browserBorder, terminalBorder].compactMap({ $0 }) {
                XCTAssertTrue(shown.superview?.subviews.last === shown, "\(label): border is under the pane content", file: file, line: line)
                XCTAssertEqual(shown.frame, shown.superview?.bounds, "\(label): border does not cover the pane", file: file, line: line)
                XCTAssertNil(shown.hitTest(NSPoint(x: 1, y: 1)), "\(label): border takes clicks", file: file, line: line)
            }
        }
    }

    @MainActor
    func testBrowserKeepsTheKeysWhenItsShownPageChanges() async throws {
        let h = try Harness()
        h.split.openURLInBrowser(try h.page("A"), inNewTab: false)
        h.split.openURLInBrowser(try h.page("B"), inNewTab: true)
        try await h.settle()
        h.browser.selectBrowserTab(at: 0)
        h.focusPage()
        try h.assertControlTabCyclesBrowser("page clicked")

        // An agent opens a page (ikesu browser open) while the user reads the browser.
        h.split.openURLInBrowser(try h.page("C"), inNewTab: true)
        try await h.settle()
        try h.assertControlTabCyclesBrowser("after a page opened in a new tab")

        // The user closes the tab they are reading.
        h.focusPage()
        h.browser.closeBrowserTab(at: h.browser.browserTabCount - 1)
        try await h.settle()
        try h.assertControlTabCyclesBrowser("after closing the shown tab")

        // An image tab is focused when the space's state is applied again.
        h.split.openURLInBrowser(try h.image("I"), inNewTab: true)
        try await h.settle()
        XCTAssertNotNil(h.browser.markup)
        h.focusPage()
        XCTAssertTrue(h.window.firstResponder === h.browser.markup?.canvas)
        h.split.switchBrowserContext(h.context)
        try await h.settle()
        try h.assertControlTabCyclesBrowser("image viewer after the space was applied again")
    }

    private final class PressHandler: NSView {
        var onPress: (() -> Void)?
        override func mouseDown(with event: NSEvent) { onPress?() }
    }

    /// A real click anywhere in the browser pane gives it the keys: on the
    /// picture, the empty space around a fitted picture, the bars and buttons.
    @MainActor
    func testAnyClickInTheBrowserGivesItTheKeys() async throws {
        let h = try Harness()
        h.split.openURLInBrowser(try h.image("I"), inNewTab: false)
        try await h.settle()
        h.window.orderFrontRegardless() // AppKit delivers clicks only to a window on screen.
        defer { h.window.orderOut(nil) }
        h.window.simulateBecomeKey()
        h.window.layoutIfNeeded()
        let pane = h.browser.view
        let viewer = try XCTUnwrap(h.browser.markup)
        func center(_ view: NSView) -> NSPoint { view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil) }
        func click(_ point: NSPoint) throws {
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: h.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            // A button waits for the release while it handles the press.
            h.window.postEvent(try event(.leftMouseUp), atStart: false)
            h.window.sendEvent(try event(.leftMouseDown))
            while let left = h.window.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) {
                h.window.sendEvent(left)
            }
        }
        let canvas = viewer.canvas.convert(viewer.canvas.bounds, to: viewer)
        // The pane's shape decides whether the space is beside or above the square.
        let space = canvas.minX > canvas.minY
            ? NSPoint(x: canvas.minX / 2, y: viewer.bounds.midY) : NSPoint(x: viewer.bounds.midX, y: canvas.minY / 2)
        XCTAssertGreaterThan(max(canvas.minX, canvas.minY), 4, "no empty space around the picture: \(canvas) in \(viewer.bounds)")
        let margin = viewer.convert(space, to: nil)
        let places: [(String, NSPoint)] = [
            ("the picture", center(viewer.canvas)),
            ("the space around the picture", margin),
            ("the empty tab bar", pane.convert(NSPoint(x: pane.bounds.midX, y: pane.isFlipped ? 14 : pane.bounds.maxY - 14), to: nil)),
            ("the comment button", center(h.browser.commentModeButton)),
            ("the pencil", center(h.browser.pencilButton)),
        ]
        for (name, point) in places {
            h.terminal.focus()
            h.assertBorder(.terminal, "before clicking \(name)")
            try click(point)
            h.assertBorder(.browser, "clicked \(name) (hit \(String(describing: h.window.contentView?.hitTest(point))))")
        }
        // The URL field keeps the keys it takes, and the terminal still gets its own clicks.
        try click(center(h.browser.urlField))
        XCTAssertNotNil(h.browser.urlField.currentEditor(), "the URL field lost the keys")
        try click(center(h.terminalView))
        h.assertBorder(.terminal, "clicked the terminal")

        // Dragging the divider into the terminal widens the browser over the
        // point pressed while the press is handled: that was not a click in it.
        let paneLeft = pane.convert(pane.bounds, to: nil).minX
        let grip = PressHandler(frame: NSRect(x: h.terminalView.bounds.maxX - 40, y: 100, width: 40, height: 40))
        grip.onPress = { h.split.splitView.setPosition(paneLeft - 200, ofDividerAt: 0) }
        h.terminalView.addSubview(grip)
        let pressed = center(grip)
        try click(pressed)
        XCTAssertGreaterThan(pressed.x, pane.convert(pane.bounds, to: nil).minX, "the browser did not widen over the press")
        h.assertBorder(.terminal, "dragged the divider")
    }

    @MainActor
    func testReloadingAnImageKeepsTheKeysInItsViewer() async throws {
        let h = try Harness()
        h.split.openURLInBrowser(try h.page("A"), inNewTab: false)
        h.split.openURLInBrowser(try h.image("I"), inNewTab: true)
        try await h.settle()
        let first = try XCTUnwrap(h.browser.markup)
        h.focusPage()
        XCTAssertTrue(h.window.firstResponder === first.canvas)

        // ⌘R on the image: its viewer is dropped and built again.
        h.browser.reloadPage()
        try await h.wait("a new image viewer") { h.browser.markup != nil && h.browser.markup !== first }
        let second = try XCTUnwrap(h.browser.markup)
        try await h.wait("the keys to reach the new viewer") { h.window.firstResponder === second.canvas }
        try h.assertControlTabCyclesBrowser("after reloading the image")
        XCTAssertTrue(h.window.firstResponder === second.canvas)

        // Moving to the terminal while the image reloads keeps the keys there.
        h.focusPage()
        h.browser.reloadPage()
        h.terminal.focus()
        try await h.wait("another new image viewer") { h.browser.markup != nil && h.browser.markup !== second }
        try await h.turn()
        XCTAssertTrue(h.window.firstResponder === h.terminalView)
    }

    /// A control in the browser that takes the keys (a tab or comment-row button).
    private final class FocusableControl: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    @MainActor
    func testKeysDroppedByTheBrowserComeBackToIt() async throws {
        let h = try Harness()
        h.split.openURLInBrowser(try h.page("A"), inNewTab: false)
        h.split.openURLInBrowser(try h.page("B"), inNewTab: true)
        try await h.settle()
        h.window.simulateBecomeKey()
        // A control of the browser holds the keys and is rebuilt away.
        let control = FocusableControl(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        h.browser.view.addSubview(control)
        XCTAssertTrue(h.window.makeFirstResponder(control))
        XCTAssertTrue(h.window.firstResponder === control)
        control.removeFromSuperview()
        XCTAssertTrue(h.window.firstResponder === h.window, "the keys did not fall to the window")
        try await h.wait("the browser to take its keys back") { h.focusIsInBrowser }
        XCTAssertEqual(h.split.takeBackAttempts, 1)
        h.assertBorder(.browser, "keys taken back")
        try h.assertControlTabCyclesBrowser("after a focused browser control went away")
    }

    @MainActor
    func testKeysTakenElsewhereBeforeTheTakeBackStayThere() async throws {
        let h = try Harness()
        h.split.openURLInBrowser(try h.page("A"), inNewTab: false)
        h.split.openURLInBrowser(try h.page("B"), inNewTab: true)
        try await h.settle()
        let control = FocusableControl(frame: NSRect(x: 0, y: 0, width: 10, height: 10))

        // The terminal is clicked between the drop and the take-back.
        h.browser.view.addSubview(control)
        XCTAssertTrue(h.window.makeFirstResponder(control))
        control.removeFromSuperview()
        XCTAssertTrue(h.window.firstResponder === h.window)
        h.terminal.focus()
        try await h.turn()
        try await h.turn()
        XCTAssertTrue(h.window.firstResponder === h.terminalView)

        // The URL bar is chosen between the drop and the take-back.
        h.browser.view.addSubview(control)
        XCTAssertTrue(h.window.makeFirstResponder(control))
        control.removeFromSuperview()
        h.browser.focusURLBar()
        try await h.turn()
        try await h.turn()
        XCTAssertTrue(h.window.firstResponder === h.browser.urlField.currentEditor())
    }

    @MainActor
    func testTakeBackTriesOnceWhenTheBrowserCannotTakeTheKeys() async throws {
        let h = try Harness()
        h.split.openURLInBrowser(try h.page("A"), inNewTab: false)
        try await h.settle()
        h.focusPage()
        // The page holding the keys leaves the window and nothing can take them back.
        let shown: WKWebView = h.browser.webView
        shown.removeFromSuperview()
        XCTAssertTrue(h.window.firstResponder === h.window)
        for _ in 0..<10 { try await h.turn() }
        XCTAssertLessThanOrEqual(h.split.takeBackAttempts, 1, "the browser keeps retrying to take the keys back")
        XCTAssertTrue(h.window.firstResponder === h.window)

        // The terminal takes the keys and keeps them.
        h.terminal.focus()
        for _ in 0..<3 { try await h.turn() }
        XCTAssertTrue(h.window.firstResponder === h.terminalView)
        XCTAssertLessThanOrEqual(h.split.takeBackAttempts, 1)
    }

    @MainActor
    func testTerminalKeepsTheKeysWhenTheBrowserPageChanges() async throws {
        let h = try Harness()
        h.split.openURLInBrowser(try h.page("A"), inNewTab: false)
        h.split.openURLInBrowser(try h.page("B"), inNewTab: true)
        try await h.settle()
        h.terminal.focus()
        h.split.openURLInBrowser(try h.page("C"), inNewTab: true)
        try await h.settle()
        h.browser.closeBrowserTab(at: 2)
        h.split.switchBrowserContext(h.context)
        try await h.turn()
        XCTAssertTrue(h.window.firstResponder === h.terminalView)
        try h.controlTab()
        XCTAssertEqual(h.terminalActions, [.nextTab])
    }

    @MainActor
    func testCommandWClosesATabOnlyWhileTheBrowserHasTheKeys() async throws {
        let harness = try Harness()
        harness.split.openURLInBrowser(try harness.page("one"), inNewTab: true)
        harness.split.openURLInBrowser(try harness.page("two"), inNewTab: true)
        XCTAssertEqual(harness.browser.browserTabCount, 2)

        // Typing in the terminal: no tab closes and the browser stays open.
        XCTAssertTrue(harness.window.makeFirstResponder(harness.terminalView))
        XCTAssertFalse(harness.split.closeBrowserTabIfFocused())
        XCTAssertEqual(harness.browser.browserTabCount, 2)
        XCTAssertFalse(harness.split.isBrowserCollapsed)

        // The address bar belongs to the browser too.
        XCTAssertTrue(harness.window.makeFirstResponder(harness.browser.urlField))
        XCTAssertTrue(harness.split.closeBrowserTabIfFocused())
        XCTAssertEqual(harness.browser.browserTabCount, 1)

        // The last tab closes the browser, which gives the keys to the terminal;
        // one more ⌘W does nothing.
        XCTAssertTrue(harness.window.makeFirstResponder(harness.browser.urlField))
        XCTAssertTrue(harness.split.closeBrowserTabIfFocused())
        XCTAssertTrue(harness.split.isBrowserCollapsed)
        XCTAssertFalse(harness.split.closeBrowserTabIfFocused())
    }

    @MainActor
    func testCommandWWorksWhileThePageDroppedTheKeys() async throws {
        let harness = try Harness()
        harness.split.openURLInBrowser(try harness.page("one"), inNewTab: true)
        harness.split.openURLInBrowser(try harness.page("two"), inNewTab: true)
        XCTAssertTrue(harness.window.makeFirstResponder(harness.browser.urlField))
        harness.split.refreshFocusHighlight()
        XCTAssertTrue(harness.window.makeFirstResponder(nil))
        XCTAssertTrue(harness.split.closeBrowserTabIfFocused())
        XCTAssertEqual(harness.browser.browserTabCount, 1)

        // Dropped by the terminal, they are not the browser's.
        XCTAssertTrue(harness.window.makeFirstResponder(harness.terminalView))
        harness.split.refreshFocusHighlight()
        XCTAssertTrue(harness.window.makeFirstResponder(nil))
        XCTAssertFalse(harness.split.closeBrowserTabIfFocused())
        XCTAssertEqual(harness.browser.browserTabCount, 1)
    }

    func testFocusBorderPolicy() {
        for side in [PaneFocusSide.terminal, .browser, .none] {
            XCTAssertEqual(PaneFocusHighlightPolicy.highlighted(responderSide: side, browserVisible: true, windowIsKey: true), side)
            XCTAssertEqual(PaneFocusHighlightPolicy.highlighted(responderSide: side, browserVisible: false, windowIsKey: true), .none)
            XCTAssertEqual(PaneFocusHighlightPolicy.highlighted(responderSide: side, browserVisible: true, windowIsKey: false), .none)
        }
    }

    @MainActor
    func testFocusBorderFollowsTheKeysOnItsOwn() async throws {
        let h = try Harness()
        h.split.openURLInBrowser(try h.page("A"), inNewTab: false)
        h.split.openURLInBrowser(try h.page("B"), inNewTab: true)
        try await h.settle()
        h.terminal.focus()
        h.assertBorder(.none, "window not key yet")
        h.window.simulateBecomeKey()
        h.assertBorder(.terminal, "window became key with the terminal focused")

        h.focusPage()
        h.assertBorder(.browser, "page clicked")
        if let path = ProcessInfo.processInfo.environment["IKESU_FOCUS_SCREENSHOT"] {
            h.window.displayIfNeeded()
            let root = h.split.view
            let rep = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
            root.cacheDisplay(in: root.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        try h.controlTab()
        h.assertBorder(.browser, "after Ctrl+Tab")
        h.browser.focusURLBar()
        h.assertBorder(.browser, "URL bar focused")
        h.terminal.focus()
        h.assertBorder(.terminal, "terminal clicked")

        // Another window (a decision panel, a comment popover) takes the keys and gives them back.
        h.focusPage()
        h.window.simulateResignKey()
        h.assertBorder(.none, "another window took the keys")
        h.window.simulateBecomeKey()
        h.assertBorder(.browser, "keys came back")

        // The shown tab closes while the page holds the keys.
        let shownBeforeClose: WKWebView = h.browser.webView
        let shownIndex = try XCTUnwrap(h.browser.browserTabURLs.firstIndex(of: shownBeforeClose.url?.absoluteString ?? ""))
        h.browser.closeBrowserTab(at: shownIndex)
        XCTAssertFalse(h.browser.webView === shownBeforeClose, "the shown tab did not close")
        XCTAssertTrue(h.focusIsInBrowser)
        h.assertBorder(.browser, "after closing the shown tab")

        // Move to a space whose browser is closed, then open one there.
        h.split.switchBrowserContext(h.otherContext)
        try await h.turn()
        XCTAssertTrue(h.split.isBrowserCollapsed)
        XCTAssertTrue(h.window.firstResponder === h.terminalView)
        h.assertBorder(.none, "space without a browser")
        h.split.openURLInBrowser(try h.page("C"), inNewTab: false)
        h.split.openURLInBrowser(try h.page("D"), inNewTab: true)
        try await h.settle()
        h.assertBorder(.terminal, "browser opened while the terminal has the keys")

        // Back to the first space: the terminal keeps the keys.
        h.split.switchBrowserContext(h.context)
        try await h.settle()
        h.assertBorder(.terminal, "back in the first space")

        // Reading the browser, switch to the other space with its browser open.
        h.focusPage()
        h.split.switchBrowserContext(h.otherContext)
        try await h.settle()
        h.assertBorder(.browser, "moved to a space with its browser open")
        try h.assertControlTabCyclesBrowser("in the other space")

        // Closing the last tab closes the browser and gives the terminal the keys.
        h.browser.closeBrowserTab(at: 1)
        h.browser.closeBrowserTab(at: 0)
        try await h.turn()
        XCTAssertTrue(h.split.isBrowserCollapsed)
        XCTAssertTrue(h.window.firstResponder === h.terminalView)
        h.assertBorder(.none, "browser closed with its last tab")
        h.split.toggleBrowserPane()
        try await h.settle()
        h.assertBorder(.terminal, "browser opened again")
    }
}
