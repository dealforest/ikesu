import Foundation
import XCTest
@testable import IkesuClientUI

final class BrowserDownloadTests: XCTestCase {
    func testUniqueDestinationURLSanitizesAndDeduplicates() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ikesu-download-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let first = BrowserDownloadPolicy.uniqueDestinationURL(
            in: dir,
            suggestedFilename: "../../Ikesu-darwin-arm64.dmg"
        )
        XCTAssertEqual(first.lastPathComponent, "Ikesu-darwin-arm64.dmg")
        XCTAssertEqual(first.deletingLastPathComponent().standardizedFileURL, dir.standardizedFileURL)

        FileManager.default.createFile(atPath: first.path, contents: Data())
        let second = BrowserDownloadPolicy.uniqueDestinationURL(
            in: dir,
            suggestedFilename: "Ikesu-darwin-arm64.dmg"
        )
        XCTAssertEqual(second.lastPathComponent, "Ikesu-darwin-arm64 (1).dmg")

        FileManager.default.createFile(atPath: second.path, contents: Data())
        let third = BrowserDownloadPolicy.uniqueDestinationURL(
            in: dir,
            suggestedFilename: "Ikesu-darwin-arm64.dmg"
        )
        XCTAssertEqual(third.lastPathComponent, "Ikesu-darwin-arm64 (2).dmg")

        let fallback = BrowserDownloadPolicy.uniqueDestinationURL(in: dir, suggestedFilename: "  ")
        XCTAssertEqual(fallback.lastPathComponent, "download")
    }

    func testShouldIgnoreNavigationErrorIgnoresFrameLoadInterruptedAndCancel() {
        let frameInterrupted = NSError(
            domain: "WebKitErrorDomain",
            code: 102,
            userInfo: [NSLocalizedDescriptionKey: "Frame load interrupted"]
        )
        let pluginHandled = NSError(domain: "WebKitErrorDomain", code: 204)
        let cancelled = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)

        XCTAssertTrue(BrowserDownloadPolicy.shouldIgnoreNavigationError(frameInterrupted))
        XCTAssertTrue(BrowserDownloadPolicy.shouldIgnoreNavigationError(pluginHandled))
        XCTAssertTrue(BrowserDownloadPolicy.shouldIgnoreNavigationError(cancelled))
        XCTAssertFalse(BrowserDownloadPolicy.shouldIgnoreNavigationError(offline))
    }
}
