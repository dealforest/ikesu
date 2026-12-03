import AppKit
import XCTest
@testable import IkesuClientCore
@testable import IkesuClientUI

final class IkesuClientMouseTests: XCTestCase {
    func testMouseCoordinateMapperRetina2xAnd1x() {
        let bounds = CGSize(width: 640, height: 480)
        // 2x Retina: cell is 16x32 physical px -> 8x16 pt. Cell (3, 4) center is x=28pt, topDownY=72pt.
        let hit2x = MouseCoordinateMapper.map(
            localPoint: CGPoint(x: 28, y: bounds.height - 72),
            bounds: bounds,
            backingScale: 2.0,
            cellSizeInPixels: (width: 16, height: 32),
            cols: 80,
            rows: 30
        )
        XCTAssertEqual(hit2x, MouseHitResult(col: 3, row: 4, pixelX: 56, pixelY: 144))

        // 1x non-Retina: cell is 8x16 px. Same center -> (28, 72) px.
        let hit1x = MouseCoordinateMapper.map(
            localPoint: CGPoint(x: 28, y: bounds.height - 72),
            bounds: bounds,
            backingScale: 1.0,
            cellSizeInPixels: (width: 8, height: 16),
            cols: 80,
            rows: 30
        )
        XCTAssertEqual(hit1x, MouseHitResult(col: 3, row: 4, pixelX: 28, pixelY: 72))
    }

    @MainActor
    func testIkesuTerminalViewLeftAndRightClickEmitSGR1016WithBackingScale() throws {
        let termView = IkesuTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentView = termView
        window.layoutIfNeeded()

        // Enable VT200 mouse reporting + SGR pixel (1016) mode directly on the terminal.
        termView.feed(text: "\u{1b}[?1000h\u{1b}[?1016h")

        var captured: [String] = []
        termView.onSendBytes = { bytes in
            if let str = String(bytes: bytes, encoding: .utf8) {
                captured.append(str)
            }
        }

        let scale = window.backingScaleFactor
        let pt = NSPoint(x: 120, y: 400) // topDownY = 80
        let expectedX = Int((120.0 * scale).rounded())
        let expectedY = Int((80.0 * scale).rounded())

        let leftDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: pt,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        ))
        termView.mouseDown(with: leftDown)

        let rightDown = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: pt,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 1.0
        ))
        termView.rightMouseDown(with: rightDown)

        XCTAssertEqual(captured.count, 2)
        XCTAssertEqual(captured[0], "\u{1b}[<0;\(expectedX);\(expectedY)M")
        XCTAssertEqual(captured[1], "\u{1b}[<2;\(expectedX);\(expectedY)M")
    }
}
