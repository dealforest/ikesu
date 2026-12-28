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

extension IkesuClientBrowserBridgeTests {
    // Run the real command and NDJSON watch paths against a private CLI. Each
    // command returns a revision, but watch delivery waits until after navigation.
    @MainActor
    private func checkWatch(
        commands: [String], events: [BrowserWatchEvent], delivered: [UInt64], revisionBase: Int = 0,
        prepare: (IkesuBridge, MainSplitViewController) -> Void,
        check: (MainSplitViewController) -> Void
    ) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = dir.appendingPathComponent("ikesu")
        let script = #"""
        #!/bin/sh
        cd "$(dirname "$0")" || exit 1
        shift 3
        if [ "$1" = watch ]; then
            cat events
            for i in $(seq 1 200); do
                [ -e done ] || [ ! -e events ] && break
                sleep 0.02
            done
            exit 2
        fi
        echo "$*" >> commands
        case "$*" in close*|"sync close"*) open=false ;; *) open=true ;; esac
        while [ "$#" -gt 1 ] && [ "$1" != --workspace ]; do shift; done
        printf '{"result":{"browser":{"workspace_id":"%s","open":%s,"side":"right","url":"","reload_seq":0,"revision":%d}}}\n' "$2" "$open" "$((\#(revisionBase) + $(wc -l < commands)))"
        """#
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        var stream = Data()
        for event in events {
            stream.append(try JSONEncoder().encode(event))
            stream.append(10)
        }
        try stream.write(to: dir.appendingPathComponent("events"))
        let bridge = IkesuBridge(explicitBin: tool.path, sessionName: "test")
        let pane = BrowserPaneViewController(urlStore: WorkspaceURLStore(fileURL: dir.appendingPathComponent("urls")), initialURLString: nil)
        let split = MainSplitViewController(terminalSurface: StubBrowserTestTerminalSurface(), browserPane: pane, browserCollapsed: true)
        _ = split.view
        split.connectBrowser(to: bridge)
        let received = expectation(description: "last watch event")
        let apply = bridge.onBrowserEvent
        var revisions: [UInt64] = []
        bridge.onBrowserEvent = { event in
            apply?(event)
            revisions.append(event.browser.revision)
            if event.browser.revision == delivered.last { received.fulfill() }
        }
        let workspace = WorkspaceItem(workspaceID: "s1", label: "test", focused: true)
        bridge.updateBrowserSelection(workspace: workspace, tabID: "s1:t1", targets: [])
        prepare(bridge, split)
        bridge.startBrowserWatch()
        await fulfillment(of: [received], timeout: 5)
        try Data().write(to: dir.appendingPathComponent("done"))
        bridge.stop()
        XCTAssertEqual(revisions, delivered)
        let sent = try String(contentsOf: dir.appendingPathComponent("commands"), encoding: .utf8)
        XCTAssertEqual(sent.components(separatedBy: "\n").filter { !$0.isEmpty }, commands)
        check(split)
    }

    @MainActor
    func testWatchRestoresServerOpenAcrossScopeAndTerminalTabChanges() async throws {
        let open = "open --workspace s1 --side right"
        let hide = "sync close --workspace s1"
        let show = "sync open --workspace s1"
        try await checkWatch(commands: [hide, open, hide, open, hide, show, "close --workspace s1", show], events: [
            BrowserWatchEvent(event: "updated", action: "side", browser: BrowserStateModel(
                open: false, side: "left", url: "", workspaceID: "s1", revision: 9)),
            BrowserWatchEvent(event: "updated", action: "reload", browser: BrowserStateModel(
                open: false, side: "right", url: "", workspaceID: "s1", reloadSeq: 1, revision: 10))
        ], delivered: [9, 10]) { bridge, split in
            split.toggleBrowserPane()
            bridge.browserScope = .tab
            split.toggleBrowserPane()
            let ws = WorkspaceItem(workspaceID: "s1", label: "test", focused: true)
            bridge.updateBrowserSelection(workspace: ws, tabID: "s1:t2", targets: [])
            bridge.updateBrowserSelection(workspace: ws, tabID: "s1:t1", targets: [])
            split.toggleBrowserPane()
            bridge.browserScope = .space
        } check: { split in
            XCTAssertFalse(split.isBrowserCollapsed)
            XCTAssertTrue(split.isBrowserOnLeft)
            XCTAssertTrue(split.tabState(for: "s1").open)
            XCTAssertFalse(split.tabState(for: "s1::s1:t1").open)
        }
    }

    @MainActor
    func testWatchRestoresEachSpacesServerStateWhenAdjacentViewsMatch() async throws {
        let hide1 = "sync close --workspace s1"
        let hide2 = "sync close --workspace s2"
        try await checkWatch(commands: [
            hide1, "open --workspace s1 --side right", hide2, "open --workspace s2 --side right",
            hide1, hide2, "sync open --workspace s2", "sync open --workspace s1"
        ], events: [
            BrowserWatchEvent(event: "updated", action: "reload", browser: BrowserStateModel(
                open: true, side: "right", url: "", workspaceID: "s1", reloadSeq: 1, revision: 9))
        ], delivered: [9]) { bridge, split in
            func select(_ id: String) {
                bridge.updateBrowserSelection(workspace: WorkspaceItem(workspaceID: id, label: id, focused: true),
                                              tabID: "\(id):t1", targets: [])
            }
            split.toggleBrowserPane()
            select("s2")
            split.toggleBrowserPane()
            select("s1")
            bridge.browserScope = .tab
            select("s2")
            bridge.browserScope = .space
            select("s1")
        } check: { split in
            XCTAssertFalse(split.isBrowserCollapsed)
            for ws in ["s1", "s2"] {
                XCTAssertTrue(split.tabState(for: ws).open)
                XCTAssertFalse(split.tabState(for: "\(ws)::\(ws):t1").open)
            }
        }
    }

    @MainActor
    func testWatchDropsOlderExternalUpdateOnlyInLocallyConfirmedSpace() async throws {
        let url = "https://other.example.test"
        try await checkWatch(commands: ["sync close --workspace s1", "open --workspace s1 --side right"], events: [
            BrowserWatchEvent(event: "updated", action: "open", browser: BrowserStateModel(
                open: true, side: "right", url: url, workspaceID: "s2", revision: 7)),
            BrowserWatchEvent(event: "updated", action: "close", browser: BrowserStateModel(
                open: false, side: "right", url: "", workspaceID: "s1", revision: 8)),
            BrowserWatchEvent(event: "updated", action: "open", browser: BrowserStateModel(
                open: true, side: "right", url: "", workspaceID: "s1", revision: 9)),
            BrowserWatchEvent(event: "updated", action: "side", browser: BrowserStateModel(
                open: true, side: "left", url: "", workspaceID: "s1", revision: 10))
        ], delivered: [7, 10], revisionBase: 7) { _, split in
            split.toggleBrowserPane()
        } check: { split in
            XCTAssertFalse(split.isBrowserCollapsed)
            XCTAssertTrue(split.isBrowserOnLeft)
            split.switchBrowserContext(BrowserTabContext(workspaceID: "s2", workspaceLabel: "other", tabID: "s2:t1", scope: .space))
            XCTAssertFalse(split.isBrowserCollapsed)
            XCTAssertEqual(split.tabState(for: "s2").url, url)
        }
    }

    @MainActor
    func testWatchWindowALayoutReportDoesNotCloseWindowBTab() async throws {
        try await checkWatch(commands: ["sync close --workspace s1", "open --workspace s1 --side right"], events: [
            // Window A selected a closed tab. Window B is still on its open tab.
            BrowserWatchEvent(event: "updated", action: "sync", browser: BrowserStateModel(
                open: false, side: "left", url: "", workspaceID: "s1", revision: 3)),
            BrowserWatchEvent(event: "updated", action: "reload", browser: BrowserStateModel(
                open: false, side: "left", url: "", workspaceID: "s1", reloadSeq: 1, revision: 4))
        ], delivered: [3, 4]) { bridge, split in
            bridge.browserScope = .tab
            split.toggleBrowserPane()
        } check: { split in
            XCTAssertFalse(split.isBrowserCollapsed)
            XCTAssertFalse(split.isBrowserOnLeft)
            XCTAssertTrue(split.tabState(for: "s1::s1:t1").open)
            split.applyBrowserEvent(BrowserWatchEvent(event: "updated", action: "close", browser: BrowserStateModel(
                open: false, side: "right", url: "", workspaceID: "s1", revision: 5)))
            XCTAssertTrue(split.isBrowserCollapsed)
        }
    }

    @MainActor
    func testWatchDelayedOwnOpenDoesNotLeakIntoTabOrSuppressExternalOpen() async throws {
        let url = "https://source.example.test"
        let own = BrowserStateModel(open: true, side: "right", url: url, workspaceID: "s1", revision: 2)
        try await checkWatch(commands: ["sync close --workspace s1", "open \(url) --side right --workspace s1", "sync close --workspace s1"], events: [
            BrowserWatchEvent(event: "updated", action: "open", browser: own),
            BrowserWatchEvent(event: "updated", action: "sync", browser: BrowserStateModel(
                open: false, side: "right", url: url, workspaceID: "s1", revision: 3)),
            BrowserWatchEvent(event: "updated", action: "reload", browser: BrowserStateModel(
                open: true, side: "right", url: url, workspaceID: "s1", reloadSeq: 1, revision: 4)),
            BrowserWatchEvent(event: "updated", action: "open", browser: BrowserStateModel(
                open: true, side: "right", url: url, workspaceID: "s2", revision: 5)),
            BrowserWatchEvent(event: "updated", action: "side", browser: BrowserStateModel(
                open: false, side: "left", url: url, workspaceID: "s2", revision: 6))
        ], delivered: [4, 5, 6]) { bridge, split in
            split.openURLInBrowser(url)
            bridge.browserScope = .tab
        } check: { split in
            XCTAssertTrue(split.isBrowserCollapsed)
            XCTAssertEqual(split.tabState(for: "s1").url, url)
            XCTAssertNil(split.tabState(for: "s1::s1:t1").url)
            XCTAssertFalse(split.tabState(for: "s1::s1:t1").open)
            split.switchBrowserContext(BrowserTabContext(workspaceID: "s2", workspaceLabel: "other", tabID: "s2:t1", scope: .tab))
            XCTAssertFalse(split.isBrowserCollapsed)
            XCTAssertTrue(split.isBrowserOnLeft)
            XCTAssertEqual(split.browserPane.urlField.stringValue, url)
        }
    }
}
