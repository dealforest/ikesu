import AppKit
import XCTest
@testable import IkesuClientCore
@testable import IkesuClientUI

final class BrowserZoomTests: XCTestCase {
    func testZoomPolicyStepsAndClamping() {
        XCTAssertEqual(BrowserZoomPolicy.nextZoomIn(from: 1.0), 1.1, accuracy: 0.001)
        XCTAssertEqual(BrowserZoomPolicy.nextZoomIn(from: 1.1), 1.25, accuracy: 0.001)
        XCTAssertEqual(BrowserZoomPolicy.nextZoomIn(from: 3.0), 3.0, accuracy: 0.001)

        XCTAssertEqual(BrowserZoomPolicy.nextZoomOut(from: 1.0), 0.9, accuracy: 0.001)
        XCTAssertEqual(BrowserZoomPolicy.nextZoomOut(from: 0.9), 0.8, accuracy: 0.001)
        XCTAssertEqual(BrowserZoomPolicy.nextZoomOut(from: 0.5), 0.5, accuracy: 0.001)

        XCTAssertEqual(BrowserZoomPolicy.percentLabel(for: 1.25), "125%")
        XCTAssertEqual(BrowserZoomPolicy.percentLabel(for: 0.67), "67%")
    }

    func testZoomPolicyKeyMatching() {
        // US ⌘=, ⌘⇧= (+), JIS ⌘+
        XCTAssertEqual(
            BrowserZoomPolicy.action(
                characters: "=",
                charactersIgnoringModifiers: "=",
                hasCommand: true,
                hasControl: false,
                hasOption: false,
                hasShift: false,
                keyCode: 24
            ),
            .zoomIn
        )
        XCTAssertEqual(
            BrowserZoomPolicy.action(
                characters: "+",
                charactersIgnoringModifiers: "=",
                hasCommand: true,
                hasControl: false,
                hasOption: false,
                hasShift: true,
                keyCode: 24
            ),
            .zoomIn
        )
        XCTAssertEqual(
            BrowserZoomPolicy.action(
                characters: "+",
                charactersIgnoringModifiers: "+",
                hasCommand: true,
                hasControl: false,
                hasOption: false,
                hasShift: true,
                keyCode: 30
            ),
            .zoomIn
        )
        // ⌘- and numpad -
        XCTAssertEqual(
            BrowserZoomPolicy.action(
                characters: "-",
                charactersIgnoringModifiers: "-",
                hasCommand: true,
                hasControl: false,
                hasOption: false,
                hasShift: false,
                keyCode: 27
            ),
            .zoomOut
        )
        XCTAssertEqual(
            BrowserZoomPolicy.action(
                characters: nil,
                charactersIgnoringModifiers: nil,
                hasCommand: true,
                hasControl: false,
                hasOption: false,
                hasShift: false,
                keyCode: 0x4E
            ),
            .zoomOut
        )
        // ⌘0 and numpad 0
        XCTAssertEqual(
            BrowserZoomPolicy.action(
                characters: "0",
                charactersIgnoringModifiers: "0",
                hasCommand: true,
                hasControl: false,
                hasOption: false,
                hasShift: false,
                keyCode: 29
            ),
            .reset
        )
        XCTAssertEqual(
            BrowserZoomPolicy.action(
                characters: nil,
                charactersIgnoringModifiers: nil,
                hasCommand: true,
                hasControl: false,
                hasOption: false,
                hasShift: false,
                keyCode: 0x52
            ),
            .reset
        )
        // Reject invalid modifier combinations
        XCTAssertNil(
            BrowserZoomPolicy.action(
                characters: "+",
                charactersIgnoringModifiers: "+",
                hasCommand: false,
                hasControl: false,
                hasOption: false,
                hasShift: false,
                keyCode: 24
            )
        )
        XCTAssertNil(
            BrowserZoomPolicy.action(
                characters: "+",
                charactersIgnoringModifiers: "+",
                hasCommand: true,
                hasControl: true,
                hasOption: false,
                hasShift: false,
                keyCode: 24
            )
        )
        XCTAssertNil(
            BrowserZoomPolicy.action(
                characters: ")",
                charactersIgnoringModifiers: "0",
                hasCommand: true,
                hasControl: false,
                hasOption: false,
                hasShift: true,
                keyCode: 29
            )
        )
    }

    @MainActor
    func testBrowserPaneZoomScopedToBrowserFocus() {
        let store = WorkspaceURLStore()
        let browserPane = BrowserPaneViewController(urlStore: store, initialURLString: nil)
        let outsideView = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        browserPane.view.frame = NSRect(x: 200, y: 0, width: 600, height: 500)
        container.addSubview(outsideView)
        container.addSubview(browserPane.view)

        let window = NSWindow(
            contentRect: NSRect(x: -2000, y: -2000, width: 800, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = container
        window.layoutIfNeeded()

        XCTAssertEqual(Double(browserPane.webView.pageZoom), 1.0, accuracy: 0.001)
        XCTAssertTrue(browserPane.zoomResetButton.isHidden)
        XCTAssertTrue(browserPane.webView.allowsMagnification)

        let plusEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "+",
            charactersIgnoringModifiers: "=",
            isARepeat: false,
            keyCode: 24
        )!
        let minusEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "-",
            charactersIgnoringModifiers: "-",
            isARepeat: false,
            keyCode: 27
        )!
        let resetEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "0",
            charactersIgnoringModifiers: "0",
            isARepeat: false,
            keyCode: 29
        )!

        // When focus is outside the browser pane (e.g., terminal pane), do not intercept.
        XCTAssertTrue(window.makeFirstResponder(outsideView))
        XCTAssertFalse(browserPane.view.performKeyEquivalent(with: plusEvent))
        XCTAssertEqual(Double(browserPane.webView.pageZoom), 1.0, accuracy: 0.001)

        // When focus is inside the browser pane (webView or urlField), zoom responds cleanly.
        XCTAssertTrue(window.makeFirstResponder(browserPane.webView))
        XCTAssertTrue(browserPane.view.performKeyEquivalent(with: plusEvent))
        XCTAssertEqual(Double(browserPane.webView.pageZoom), 1.1, accuracy: 0.001)
        XCTAssertFalse(browserPane.zoomResetButton.isHidden)
        XCTAssertEqual(browserPane.zoomResetButton.title, "110%")

        XCTAssertTrue(browserPane.view.performKeyEquivalent(with: resetEvent))
        XCTAssertEqual(Double(browserPane.webView.pageZoom), 1.0, accuracy: 0.001)
        XCTAssertTrue(browserPane.zoomResetButton.isHidden)

        XCTAssertTrue(browserPane.view.performKeyEquivalent(with: minusEvent))
        XCTAssertEqual(Double(browserPane.webView.pageZoom), 0.9, accuracy: 0.001)
        XCTAssertFalse(browserPane.zoomResetButton.isHidden)
        XCTAssertEqual(browserPane.zoomResetButton.title, "90%")

        XCTAssertTrue(browserPane.view.performKeyEquivalent(with: plusEvent))
        XCTAssertEqual(Double(browserPane.webView.pageZoom), 1.0, accuracy: 0.001)
        XCTAssertTrue(browserPane.zoomResetButton.isHidden)
    }

    @MainActor
    func testGhosttyTerminalViewDispatchesFontZoomBindingsOnlyWhenFocused() {
        let terminalView = GhosttyTerminalView(theme: IkesuThemeLoader.palette(named: "tokyo-night"))
        terminalView.frame = NSRect(x: 0, y: 0, width: 400, height: 400)
        let outsideView = NSView(frame: NSRect(x: 400, y: 0, width: 400, height: 400))

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        container.addSubview(terminalView)
        container.addSubview(outsideView)

        let window = NSWindow(
            contentRect: NSRect(x: -2000, y: -2000, width: 800, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = container

        var dispatched: [String] = []
        terminalView.onFontZoomBindingAction = { binding in
            dispatched.append(binding)
        }

        let plusEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "+",
            charactersIgnoringModifiers: "=",
            isARepeat: false,
            keyCode: 24
        )!
        let equalsEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "=",
            charactersIgnoringModifiers: "=",
            isARepeat: false,
            keyCode: 24
        )!
        let jisPlusEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "+",
            charactersIgnoringModifiers: "+",
            isARepeat: false,
            keyCode: 30
        )!
        let minusEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "-",
            charactersIgnoringModifiers: "-",
            isARepeat: false,
            keyCode: 27
        )!
        let resetEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "0",
            charactersIgnoringModifiers: "0",
            isARepeat: false,
            keyCode: 29
        )!

        // Focused terminal view dispatches Ghostty font zoom bindings.
        XCTAssertTrue(window.makeFirstResponder(terminalView))
        XCTAssertTrue(terminalView.performKeyEquivalent(with: plusEvent))
        XCTAssertTrue(terminalView.performKeyEquivalent(with: equalsEvent))
        XCTAssertTrue(terminalView.performKeyEquivalent(with: jisPlusEvent))
        XCTAssertTrue(terminalView.performKeyEquivalent(with: minusEvent))
        XCTAssertTrue(terminalView.performKeyEquivalent(with: resetEvent))
        XCTAssertEqual(dispatched, [
            "increase_font_size:1",
            "increase_font_size:1",
            "increase_font_size:1",
            "decrease_font_size:1",
            "reset_font_size"
        ])

        // When another view (e.g., browser pane) becomes first responder, terminal does not intercept.
        dispatched.removeAll()
        XCTAssertTrue(window.makeFirstResponder(outsideView))
        XCTAssertFalse(terminalView.performKeyEquivalent(with: plusEvent))
        XCTAssertFalse(terminalView.performKeyEquivalent(with: minusEvent))
        XCTAssertFalse(terminalView.performKeyEquivalent(with: resetEvent))
        XCTAssertTrue(dispatched.isEmpty)
    }
}
