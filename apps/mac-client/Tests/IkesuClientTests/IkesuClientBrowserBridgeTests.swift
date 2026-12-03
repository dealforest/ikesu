import AppKit
import XCTest
@testable import IkesuClientCore
@testable import IkesuClientUI

private final class StubBrowserTestTerminalSurface: TerminalSurface {
    let dummyView = NSView(frame: .zero)
    var onProcessTerminated: ((Int32?) -> Void)?

    var view: NSView { dummyView }

    func start(executable: String, args: [String], environment: [String]?, currentDirectory: String?) {}
    func focus() {}
    func terminate() {}
}

final class IkesuClientBrowserBridgeTests: XCTestCase {
    func testDecodeBrowserWatchEventNDJSON() throws {
        let lines = [
            #"{"event":"snapshot","action":"snapshot","browser":{"open":true,"side":"right","url":"","reload_seq":0,"revision":0}}"#,
            #"{"event":"updated","action":"open","browser":{"open":true,"side":"left","url":"http://localhost:5173/preview","workspace_id":"s1","workspace_urls":{"s1":"http://localhost:5173/preview"},"reload_seq":0,"revision":1}}"#,
            #"{"event":"updated","action":"close","browser":{"open":false,"side":"left","url":"http://localhost:5173/preview","reload_seq":0,"revision":2}}"#,
            #"{"event":"updated","action":"side","browser":{"open":true,"side":"right","url":"http://localhost:5173/preview","reload_seq":0,"revision":3}}"#,
            #"{"event":"updated","action":"reload","browser":{"open":true,"side":"right","url":"http://localhost:5173/preview","reload_seq":1,"revision":4}}"#
        ]

        let decoder = JSONDecoder()
        let decoded = try lines.map { line in
            try decoder.decode(BrowserWatchEvent.self, from: Data(line.utf8))
        }

        XCTAssertEqual(decoded[0].event, "snapshot")
        XCTAssertEqual(decoded[0].browser.revision, 0)
        XCTAssertEqual(decoded[1].action, "open")
        XCTAssertEqual(decoded[1].browser.side, "left")
        XCTAssertEqual(decoded[1].browser.url, "http://localhost:5173/preview")
        XCTAssertEqual(decoded[2].action, "close")
        XCTAssertFalse(decoded[2].browser.open)
        XCTAssertEqual(decoded[3].browser.side, "right")
        XCTAssertEqual(decoded[4].browser.reloadSeq, 1)
    }

    @MainActor
    func testApplyBrowserEventControlsLayoutAndPreservesZeroRevisionSnapshot() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = WorkspaceURLStore(fileURL: tempDir.appendingPathComponent("urls.json"))

        let terminal = StubBrowserTestTerminalSurface()
        let browser = BrowserPaneViewController(
            urlStore: store,
            initialURLString: "http://localhost:4000/initial"
        )
        let splitVC = MainSplitViewController(
            terminalSurface: terminal,
            browserPane: browser,
            browserOnLeft: false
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

        // Revision 0 snapshot must not overwrite launch URL or side.
        splitVC.applyBrowserEvent(
            BrowserWatchEvent(
                event: "snapshot",
                action: "snapshot",
                browser: BrowserStateModel(open: false, side: "left", url: "", revision: 0)
            )
        )
        XCTAssertFalse(splitVC.isBrowserOnLeft)
        XCTAssertFalse(splitVC.isBrowserCollapsed)
        XCTAssertEqual(browser.urlField.stringValue, "http://localhost:4000/initial")

        // Open on left with new URL.
        splitVC.applyBrowserEvent(
            BrowserWatchEvent(
                event: "updated",
                action: "open",
                browser: BrowserStateModel(open: true, side: "left", url: "http://localhost:5173/next", revision: 1)
            )
        )
        window.layoutIfNeeded()
        XCTAssertTrue(splitVC.isBrowserOnLeft)
        XCTAssertFalse(splitVC.isBrowserCollapsed)
        XCTAssertEqual(browser.urlField.stringValue, "http://localhost:5173/next")
        XCTAssertEqual(splitVC.splitView.subviews.first, browser.view)

        // Move back to right.
        splitVC.applyBrowserEvent(
            BrowserWatchEvent(
                event: "updated",
                action: "side",
                browser: BrowserStateModel(open: true, side: "right", url: "http://localhost:5173/next", revision: 2)
            )
        )
        window.layoutIfNeeded()
        XCTAssertFalse(splitVC.isBrowserOnLeft)
        XCTAssertEqual(splitVC.splitView.subviews.last, browser.view)

        // Close collapses browser and removes divider subview cleanly.
        splitVC.applyBrowserEvent(
            BrowserWatchEvent(
                event: "updated",
                action: "close",
                browser: BrowserStateModel(open: false, side: "right", url: "http://localhost:5173/next", revision: 3)
            )
        )
        window.layoutIfNeeded()
        XCTAssertTrue(splitVC.isBrowserCollapsed)
        XCTAssertEqual(splitVC.splitView.subviews.count, 1)
        XCTAssertEqual(splitVC.splitView.subviews.first, splitVC.terminalContainerVC.view)
    }
}
