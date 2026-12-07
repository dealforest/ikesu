import AppKit
import XCTest
@testable import IkesuClientCore
@testable import IkesuClientUI

private final class StubCommentTestTerminalSurface: TerminalSurface {
    let dummyView = NSView(frame: .zero)
    var onProcessTerminated: ((Int32?) -> Void)?

    var view: NSView { dummyView }

    func start(executable: String, args: [String], environment: [String]?, currentDirectory: String?) {}
    func focus() {}
    func terminate() {}
}

final class IkesuClientCommentTests: XCTestCase {
    func testPromptFormatterSingleComment() {
        let selection = BrowserSelectionContext(
            quote: "ショートカット",
            pageURL: "file:///tmp/proposal.html",
            pageTitle: "ikesu Browser Proposal",
            heading: "基本操作とレイアウト",
            selector: "section#ops > p:nth-of-type(2)",
            contextBefore: "直感的な",
            contextAfter: "でも切り替えられます"
        )
        let comment = BrowserReviewComment(selection: selection, comment: "Cmd+Shift+B の表記に変えてください")
        let formatted = BrowserCommentPromptFormatter.format(comments: [comment])

        XCTAssertTrue(formatted.contains("[ブラウザレビューコメント]"))
        XCTAssertTrue(formatted.contains("対象ページ: ikesu Browser Proposal (file:///tmp/proposal.html)"))
        XCTAssertTrue(formatted.contains("箇所: 基本操作とレイアウト (section#ops > p:nth-of-type(2))"))
        XCTAssertTrue(formatted.contains("> ショートカット"))
        XCTAssertTrue(formatted.contains("前後文脈: ...直感的な 【ショートカット】 でも切り替えられます..."))
        XCTAssertTrue(formatted.contains("Cmd+Shift+B の表記に変えてください"))
    }

    func testPromptFormatterBatchCommentsSameAndDifferentPages() {
        let c1 = BrowserReviewComment(
            selection: BrowserSelectionContext(
                quote: "右側に固定表示",
                pageURL: "http://localhost:5173/dashboard",
                pageTitle: "Dashboard",
                heading: "概要"
            ),
            comment: "ここは左右切替可能と書く"
        )
        let c2 = BrowserReviewComment(
            selection: BrowserSelectionContext(
                quote: "1行目\n2行目",
                pageURL: "http://localhost:5173/dashboard",
                pageTitle: "Dashboard",
                selector: "pre.code"
            ),
            comment: "サンプルコマンドを追記"
        )
        let samePage = BrowserCommentPromptFormatter.format(comments: [c1, c2])
        XCTAssertTrue(samePage.contains("[ブラウザレビューコメント (2件)]"))
        XCTAssertTrue(samePage.contains("対象ページ: Dashboard (http://localhost:5173/dashboard)"))
        XCTAssertTrue(samePage.contains("### 1. 概要"))
        XCTAssertTrue(samePage.contains("### 2. pre.code"))
        XCTAssertTrue(samePage.contains("> 1行目\n> 2行目"))

        let c3 = BrowserReviewComment(
            selection: BrowserSelectionContext(
                quote: "別のページ",
                pageURL: "http://localhost:5173/settings",
                pageTitle: "Settings"
            ),
            comment: "余白を広げる"
        )
        let mixedPages = BrowserCommentPromptFormatter.format(comments: [c1, c3])
        XCTAssertTrue(mixedPages.contains("対象ページ: Dashboard (http://localhost:5173/dashboard)"))
        XCTAssertTrue(mixedPages.contains("対象ページ: Settings (http://localhost:5173/settings)"))
    }

    func testActiveTabPaneFilteringFromRealPaneListJSON() throws {
        let json = #"""
        {
          "id": "cli:pane:list",
          "result": {
            "type": "pane_list",
            "panes": [
              {
                "agent": "agy",
                "agent_status": "idle",
                "focused": false,
                "pane_id": "p1",
                "tab_id": "s1:t1",
                "workspace_id": "s1"
              },
              {
                "agent": "codex",
                "agent_status": "working",
                "focused": true,
                "label": "implementer",
                "pane_id": "p2",
                "tab_id": "s1:t1",
                "workspace_id": "s1"
              },
              {
                "agent": "claude",
                "agent_status": "idle",
                "focused": false,
                "pane_id": "p3",
                "tab_id": "s1:t2",
                "workspace_id": "s1"
              },
              {
                "agent": "gemini",
                "agent_status": "idle",
                "focused": false,
                "pane_id": "p4",
                "tab_id": "s2:t1",
                "workspace_id": "s2"
              }
            ]
          }
        }
        """#
        let envelope = try JSONDecoder().decode(PaneListEnvelope.self, from: Data(json.utf8))
        let focusedWs = WorkspaceItem(
            workspaceID: "s1",
            label: "ikesu",
            focused: true,
            activeTabID: "s1:t1",
            paneCount: 3
        )

        let targets = TabPaneTarget.filterActiveTabPanes(panes: envelope.result.panes, focusedWorkspace: focusedWs)
        XCTAssertEqual(targets.map(\.paneID), ["p1", "p2"])
        XCTAssertEqual(targets[0].displayLabel, "p1 · agy (idle)")
        XCTAssertEqual(targets[1].displayLabel, "p2 · implementer (working) ★")
        XCTAssertEqual(TabPaneTarget.resolveTargetPaneID(preferred: nil, candidates: targets), "p2")
        XCTAssertEqual(TabPaneTarget.resolveTargetPaneID(preferred: "p1", candidates: targets), "p1")
        XCTAssertEqual(TabPaneTarget.resolveTargetPaneID(preferred: "gone", candidates: targets), "p2")
    }

    @MainActor
    func testConditionalTargetPickerVisibilityAndSplitStability() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = WorkspaceURLStore(fileURL: tempDir.appendingPathComponent("urls.json"))

        let terminal = StubCommentTestTerminalSurface()
        let browser = BrowserPaneViewController(urlStore: store, initialURLString: "about:blank")
        let splitVC = MainSplitViewController(terminalSurface: terminal, browserPane: browser, browserOnLeft: false)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = splitVC
        window.setContentSize(NSSize(width: 1200, height: 800))
        window.layoutIfNeeded()

        XCTAssertTrue(browser.commentTray.isHidden)
        XCTAssertEqual(browser.commentTray.frame.height, 0, accuracy: 0.5)
        let initialTerminalWidth = splitVC.terminalContainerVC.view.frame.width

        let selection = BrowserSelectionContext(
            quote: "重要なボタン説明",
            pageURL: "https://example.com",
            pageTitle: "Example"
        )
        let comment = BrowserReviewComment(selection: selection, comment: "文言を簡潔にする")

        let pane1 = TabPaneTarget(paneID: "p1", workspaceID: "s1", tabID: "s1:t1", focused: true, agent: "agy", agentStatus: "idle")
        let pane2 = TabPaneTarget(paneID: "p2", workspaceID: "s1", tabID: "s1:t1", focused: false, agent: "codex", agentStatus: "working")
        let pane3 = TabPaneTarget(paneID: "p3", workspaceID: "s1", tabID: "s1:t1", focused: false)

        // With 1 pane: tray & popover both hide target dropdown.
        browser.updateActiveTabPanes([pane1])
        browser.commentTray.updateComments([comment])
        window.layoutIfNeeded()

        XCTAssertFalse(browser.commentTray.isHidden)
        XCTAssertGreaterThan(browser.commentTray.frame.height, 40)
        XCTAssertFalse(browser.commentTray.isTargetPickerVisible)
        XCTAssertEqual(splitVC.terminalContainerVC.view.frame.width, initialTerminalWidth, accuracy: 1.0)

        let popoverSingle = BrowserCommentPopoverViewController(selection: selection, tabPanes: [pane1], selectedPaneID: "p1")
        _ = popoverSingle.view
        XCTAssertFalse(popoverSingle.isTargetPickerVisible)
        popoverSingle.setDraftText("テストコメント")
        XCTAssertTrue(popoverSingle.addButton.isEnabled)
        XCTAssertTrue(popoverSingle.sendNowButton.isEnabled)

        // With 2 or 3 panes in the same tab: target dropdown becomes visible!
        browser.updateActiveTabPanes([pane1, pane2, pane3])
        window.layoutIfNeeded()
        XCTAssertTrue(browser.commentTray.isTargetPickerVisible)
        XCTAssertEqual(browser.commentTray.targetPopup.numberOfItems, 3)

        popoverSingle.updateTabPanes([pane1, pane2, pane3], selectedPaneID: "p2")
        XCTAssertTrue(popoverSingle.isTargetPickerVisible)
        XCTAssertEqual(popoverSingle.targetPopup.numberOfItems, 3)
        XCTAssertEqual(popoverSingle.targetPopup.selectedPaneID, "p2")

        // Collapsing back to 1 pane hides dropdown again.
        browser.updateActiveTabPanes([pane1])
        window.layoutIfNeeded()
        XCTAssertFalse(browser.commentTray.isTargetPickerVisible)

        // Clearing comments collapses tray cleanly without disturbing split divider.
        browser.commentTray.updateComments([])
        window.layoutIfNeeded()
        XCTAssertTrue(browser.commentTray.isHidden)
        XCTAssertEqual(browser.commentTray.frame.height, 0, accuracy: 0.5)
        XCTAssertEqual(splitVC.terminalContainerVC.view.frame.width, initialTerminalWidth, accuracy: 1.0)
    }

    func testPromptFormatterPointPinWithFixedCoordinates() {
        let selection = BrowserSelectionContext(
            quote: "",
            pageURL: "file:///tmp/arch.html",
            pageTitle: "Architecture",
            heading: "全体構成",
            selector: "div.pane:nth-of-type(1)",
            pageX: 240.4,
            pageY: 512.7
        )
        let comment = BrowserReviewComment(selection: selection, comment: "ここに余白を追加")
        let formatted = BrowserCommentPromptFormatter.format(comments: [comment])

        XCTAssertTrue(formatted.contains("座標: (240, 513)"))
        XCTAssertFalse(formatted.contains("選択箇所:"))
        XCTAssertTrue(formatted.contains("ここに余白を追加"))
    }

    @MainActor
    func testPopoverHasNoAccentBarAndHidesEmptyQuoteAndAlignsPlaceholder() {
        let quoteSelection = BrowserSelectionContext(
            quote: "左ペイン：ネイティブ端末",
            pageURL: "https://example.com",
            pageTitle: "Example",
            pageX: 120,
            pageY: 300
        )
        let popoverWithQuote = BrowserCommentPopoverViewController(
            selection: quoteSelection,
            tabPanes: [],
            selectedPaneID: nil
        )
        _ = popoverWithQuote.view
        XCTAssertFalse(popoverWithQuote.quoteContainer.isHidden)
        // Only quoteLabel inside quoteContainer (no left blue accent bar).
        XCTAssertEqual(popoverWithQuote.quoteContainer.subviews.count, 1)
        XCTAssertTrue(popoverWithQuote.quoteContainer.subviews.first === popoverWithQuote.quoteLabel)
        // Placeholder origin matches textContainerOrigin + lineFragmentPadding (6 + 5 = 11, y = 6).
        XCTAssertEqual(popoverWithQuote.placeholderOrigin.x, 11, accuracy: 0.5)
        XCTAssertEqual(popoverWithQuote.placeholderOrigin.y, 6, accuracy: 0.5)

        let pinSelection = BrowserSelectionContext(
            quote: "",
            pageURL: "https://example.com",
            pageTitle: "Example",
            pageX: 400,
            pageY: 220
        )
        let popoverForPin = BrowserCommentPopoverViewController(
            selection: pinSelection,
            tabPanes: [],
            selectedPaneID: nil
        )
        _ = popoverForPin.view
        XCTAssertTrue(popoverForPin.quoteContainer.isHidden)
        XCTAssertEqual(popoverForPin.titleLabel.stringValue, "この位置にコメント")
    }

    @MainActor
    func testCommentModeButtonPlacementAndGating() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = WorkspaceURLStore(fileURL: tempDir.appendingPathComponent("urls.json"))

        let browser = BrowserPaneViewController(urlStore: store, initialURLString: "about:blank")
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = browser
        window.setContentSize(NSSize(width: 900, height: 600))
        window.layoutIfNeeded()

        // Comment mode button sits directly to the right of reloadButton, before urlField.
        // Compare alignmentRect (Auto Layout constrains alignment rects, while macOS 15 rounded NSButton frames include shadow bezel insets).
        let reloadAlign = browser.reloadButton.alignmentRect(forFrame: browser.reloadButton.frame)
        let commentAlign = browser.commentModeButton.alignmentRect(forFrame: browser.commentModeButton.frame)
        let urlAlign = browser.urlField.alignmentRect(forFrame: browser.urlField.frame)
        XCTAssertGreaterThanOrEqual(commentAlign.minX, reloadAlign.maxX)
        XCTAssertLessThanOrEqual(commentAlign.maxX, urlAlign.minX)

        // Default is OFF; selection messages do not open popover or show any intermediate button.
        XCTAssertFalse(browser.isCommentModeEnabled)
        let payload: [String: Any] = [
            "type": "selection",
            "quote": "テスト選択",
            "pageURL": "https://example.com",
            "pageTitle": "Example",
            "pageX": 180.0,
            "pageY": 240.0,
            "rect": ["x": 80.0, "y": 120.0, "width": 100.0, "height": 20.0]
        ]
        browser.handleBridgeMessage(type: "selection", body: payload)
        XCTAssertTrue(browser.selectionCommentButton.isHidden)
        XCTAssertFalse(browser.isCommentPopoverOpen)

        // Turning ON opens the comment popover directly on text selection without showing the intermediate button.
        browser.toggleCommentMode()
        XCTAssertTrue(browser.isCommentModeEnabled)
        browser.handleBridgeMessage(type: "selection", body: payload)
        XCTAssertTrue(browser.selectionCommentButton.isHidden)
        XCTAssertTrue(browser.isCommentPopoverOpen)

        // Turning OFF closes the popover cleanly.
        browser.toggleCommentMode()
        XCTAssertFalse(browser.isCommentModeEnabled)
        XCTAssertTrue(browser.selectionCommentButton.isHidden)
        XCTAssertFalse(browser.isCommentPopoverOpen)
    }

    @MainActor
    func testPopoverAnchorRectRespectsFlippedWKWebViewCoordinatesAndZoom() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = WorkspaceURLStore(fileURL: tempDir.appendingPathComponent("urls.json"))

        let browser = BrowserPaneViewController(urlStore: store, initialURLString: "about:blank")
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 700),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = browser
        window.setContentSize(NSSize(width: 800, height: 700))
        window.layoutIfNeeded()

        browser.toggleCommentMode()
        // Click near the bottom of the viewport (clientY = 500 on a ~620pt tall webView).
        browser.handleBridgeMessage(type: "pin_click", body: [
            "type": "pin_click",
            "quote": "",
            "pageURL": "https://example.com",
            "pageTitle": "Example",
            "pageX": 220.0,
            "pageY": 500.0,
            "rect": ["x": 220.0, "y": 500.0, "width": 2.0, "height": 2.0]
        ])

        let anchor = browser.anchorRectInWebView()
        XCTAssertEqual(anchor.origin.x, 220.0, accuracy: 1.0)
        if browser.webView.isFlipped {
            // In flipped WKWebView, bottom clicks stay near y = 500 (not inverted to the top).
            XCTAssertEqual(anchor.origin.y, 500.0, accuracy: 1.0)
        } else {
            XCTAssertEqual(anchor.origin.y, browser.webView.bounds.height - 500.0 - anchor.height, accuracy: 1.0)
        }
    }

    @MainActor
    func testPopoverCommandReturnSendsImmediatelyAndCommandShiftReturnAdds() throws {
        let pane1 = TabPaneTarget(paneID: "p1", workspaceID: "s1", tabID: "s1:t1", focused: true, agent: "claude", agentStatus: "idle")
        let selection = BrowserSelectionContext(
            quote: "",
            pageURL: "https://example.com",
            pageTitle: "Example",
            heading: "Section",
            selector: "main"
        )
        let vc = BrowserCommentPopoverViewController(selection: selection, tabPanes: [pane1], selectedPaneID: "p1")
        _ = vc.view
        vc.setDraftText("ここを直して")

        var sentNow: [(String, String?)] = []
        var added: [String] = []
        vc.onSendNow = { (_: BrowserSelectionContext, text: String, target: String?) in sentNow.append((text, target)) }
        vc.onAddComment = { (_: BrowserSelectionContext, text: String) in added.append(text) }

        let cmdReturn = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ))
        vc.sendInputKeyDown(cmdReturn)
        XCTAssertEqual(sentNow.count, 1)
        XCTAssertEqual(sentNow.first?.0, "ここを直して")
        XCTAssertEqual(sentNow.first?.1, "p1")
        XCTAssertTrue(added.isEmpty)

        let cmdShiftReturn = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ))
        vc.sendInputKeyDown(cmdShiftReturn)
        XCTAssertEqual(added, ["ここを直して"])
    }

    @MainActor
    func testDelayedPopoverDidCloseFromOldPopoverDoesNotBreakCurrentPopover() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = WorkspaceURLStore(fileURL: tempDir.appendingPathComponent("urls.json"))

        let browser = BrowserPaneViewController(urlStore: store, initialURLString: "about:blank")
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = browser
        window.layoutIfNeeded()

        browser.toggleCommentMode()
        browser.handleBridgeMessage(type: "selection", body: [
            "type": "selection",
            "quote": "テスト選択",
            "pageURL": "https://example.com",
            "pageTitle": "Example",
            "heading": "H1",
            "selector": "main",
            "pageX": 120.0,
            "pageY": 160.0,
            "rect": ["x": 120.0, "y": 160.0, "width": 20.0, "height": 20.0]
        ])
        XCTAssertTrue(browser.isCommentPopoverOpen)

        // Simulate a stale NSPopover firing popoverDidClose after a new popover is already active.
        let stalePopover = NSPopover()
        browser.popoverDidClose(Notification(name: NSPopover.didCloseNotification, object: stalePopover))
        XCTAssertTrue(browser.isCommentPopoverOpen)
    }

    @MainActor
    func testRightClickContextMenuAddsCommentItemOnlyWhenSelectedEvenWithCommentModeOff() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = WorkspaceURLStore(fileURL: tempDir.appendingPathComponent("urls.json"))

        let browser = BrowserPaneViewController(urlStore: store, initialURLString: "about:blank")
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = browser
        window.layoutIfNeeded()

        XCTAssertFalse(browser.isCommentModeEnabled)
        let webView = try XCTUnwrap(browser.webView as? IkesuBrowserWebView)
        let dummyEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: NSPoint(x: 100, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))

        // No selection -> no comment menu item.
        let menuWithoutSelection = NSMenu()
        webView.willOpenMenu(menuWithoutSelection, with: dummyEvent)
        XCTAssertFalse(menuWithoutSelection.items.contains { $0.identifier == IkesuBrowserWebView.commentSelectionMenuItemIdentifier })

        // With selection (reported via JS selectionchange) and comment mode still OFF -> item appears!
        browser.handleBridgeMessage(type: "selection_state", body: ["hasSelection": true])
        let menuWithSelection = NSMenu()
        webView.willOpenMenu(menuWithSelection, with: dummyEvent)
        XCTAssertEqual(menuWithSelection.items.first?.identifier, IkesuBrowserWebView.commentSelectionMenuItemIdentifier)

        // Selection cleared -> item disappears again.
        browser.handleBridgeMessage(type: "selection_state", body: ["hasSelection": false])
        let menuAfterClear = NSMenu()
        webView.willOpenMenu(menuAfterClear, with: dummyEvent)
        XCTAssertFalse(menuAfterClear.items.contains { $0.identifier == IkesuBrowserWebView.commentSelectionMenuItemIdentifier })
    }
}
