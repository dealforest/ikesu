import AppKit
import XCTest
@testable import IkesuClientCore
@testable import IkesuClientUI

final class TerminalPasteAndDropTests: XCTestCase {
    func testShellPathEscapingMatchesGhosttyStyle() {
        XCTAssertEqual(
            TerminalShellPathEscaper.escapePath("/Users/kazuph/src/app/main.swift"),
            "/Users/kazuph/src/app/main.swift"
        )
        XCTAssertEqual(
            TerminalShellPathEscaper.escapePath("/Users/kazuph/My Folder/shot (1).png"),
            "/Users/kazuph/My\\ Folder/shot\\ \\(1\\).png"
        )
        XCTAssertEqual(
            TerminalShellPathEscaper.escapePath("/tmp/a'b\"$c!d"),
            "/tmp/a\\'b\\\"\\$c\\!d"
        )
        XCTAssertEqual(TerminalShellPathEscaper.escapePath(""), "''")
    }

    func testClipboardResolverPrefersFileURLsOverFinderBareFilenameString() {
        let urls = [
            URL(fileURLWithPath: "/Users/kazuph/Desktop/report final.pdf"),
            URL(fileURLWithPath: "/Users/kazuph/Desktop/img(2).png")
        ]
        // Finder Cmd+C puts bare filenames in .string alongside .fileURL.
        let resolved = TerminalClipboardResolver.resolvePasteText(
            fileURLs: urls,
            plainText: "report final.pdf\nimg(2).png"
        )
        XCTAssertEqual(
            resolved,
            "/Users/kazuph/Desktop/report\\ final.pdf /Users/kazuph/Desktop/img\\(2\\).png"
        )
    }

    func testClipboardResolverFallsBackToPlainTextAndThenImagePNG() throws {
        let plain = TerminalClipboardResolver.resolvePasteText(
            fileURLs: [],
            plainText: "hello world",
            imagePNGData: { Data([0x89, 0x50, 0x4E, 0x47]) }
        )
        XCTAssertEqual(plain, "hello world")

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-paste-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let imgPath = TerminalClipboardResolver.resolvePasteText(
            fileURLs: [],
            plainText: nil,
            imagePNGData: { fakePNG },
            saveImage: { data in
                try TerminalClipboardImageStore.savePNGData(data, directory: tempDir)
            }
        )
        let unwrapped = try XCTUnwrap(imgPath)
        XCTAssertTrue(unwrapped.hasSuffix(".png"))
        let savedData = try Data(contentsOf: URL(fileURLWithPath: unwrapped))
        XCTAssertEqual(savedData, fakePNG)
    }

    func testDroppedFormatterHandlesFilesWebURLsAndPlainText() {
        let fileDrop = TerminalShellPathEscaper.formatDropped(
            fileURLs: [URL(fileURLWithPath: "/Users/kazuph/a b.txt")],
            webURLs: [URL(string: "https://example.com")!],
            fallbackText: "ignored"
        )
        XCTAssertEqual(fileDrop, "/Users/kazuph/a\\ b.txt")

        let webDrop = TerminalShellPathEscaper.formatDropped(
            fileURLs: [],
            webURLs: [URL(string: "https://example.com/docs?q=1")!],
            fallbackText: "ignored"
        )
        XCTAssertEqual(webDrop, "https://example.com/docs?q=1")

        let textDrop = TerminalShellPathEscaper.formatDropped(
            fileURLs: [],
            webURLs: [],
            fallbackText: "echo hi"
        )
        XCTAssertEqual(textDrop, "echo hi")
    }

    func testProgressStateMapping() {
        XCTAssertEqual(TerminalProgressState(rawState: 0, progress: 50), .hidden)
        XCTAssertFalse(TerminalProgressState(rawState: 0, progress: 50).isVisible)

        XCTAssertEqual(TerminalProgressState(rawState: 1, progress: 42), .determinate(0.42))
        XCTAssertEqual(TerminalProgressState(rawState: 1, progress: 120), .determinate(1.0))
        XCTAssertEqual(TerminalProgressState(rawState: 2, progress: -1), .error(nil))
        XCTAssertEqual(TerminalProgressState(rawState: 2, progress: 75), .error(0.75))
        XCTAssertEqual(TerminalProgressState(rawState: 3, progress: -1), .indeterminate)
        XCTAssertEqual(TerminalProgressState(rawState: 4, progress: 30), .paused(0.30))
        XCTAssertTrue(TerminalProgressState(rawState: 3, progress: -1).isVisible)
    }

    @MainActor
    func testGhosttyTerminalViewHoverLinkAndProgressOverlays() {
        let view = GhosttyTerminalView(theme: IkesuThemeLoader.palette(named: "tokyo-night"))
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)

        view.updateHoveredLink("https://github.com/kazuph/ikesu/pull/294")
        XCTAssertEqual(view.hoveredLinkURL, "https://github.com/kazuph/ikesu/pull/294")

        view.updateHoveredLink(nil)
        XCTAssertNil(view.hoveredLinkURL)

        view.updateProgressReport(.determinate(0.6))
        XCTAssertEqual(view.currentProgressState, .determinate(0.6))

        view.updateProgressReport(.indeterminate)
        XCTAssertEqual(view.currentProgressState, .indeterminate)

        view.updateProgressReport(.hidden)
        XCTAssertEqual(view.currentProgressState, .hidden)
    }

    @MainActor
    func testGhosttyTerminalSurfaceExposesFontZoomAction() {
        var reportedSteps: [Int] = []
        let surface = GhosttyTerminalSurface(
            theme: IkesuThemeLoader.palette(named: "tokyo-night"),
            initialFontZoomSteps: 0,
            onFontZoomStepsChanged: { reportedSteps.append($0) }
        )
        _ = surface.performFontZoomAction(.zoomIn)
        _ = surface.performFontZoomAction(.zoomIn)
        _ = surface.performFontZoomAction(.zoomOut)
        _ = surface.performFontZoomAction(.reset)
        XCTAssertEqual(reportedSteps, [1, 2, 1, 0])
    }
}
