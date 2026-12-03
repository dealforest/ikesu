import Foundation
import XCTest
@testable import IkesuClientCore

final class AppUpdateTests: XCTestCase {
    func testSemanticVersionParsingAndComparison() {
        XCTAssertEqual(AppSemanticVersion.parse("0.1.3"), AppSemanticVersion(major: 0, minor: 1, patch: 3))
        XCTAssertEqual(AppSemanticVersion.parse("ikesu-app-v0.1.10"), AppSemanticVersion(major: 0, minor: 1, patch: 10))
        XCTAssertEqual(AppSemanticVersion.parse("v1.2.0"), AppSemanticVersion(major: 1, minor: 2, patch: 0))
        XCTAssertNil(AppSemanticVersion.parse("0.1"))
        XCTAssertNil(AppSemanticVersion.parse("invalid"))

        XCTAssertLessThan(AppSemanticVersion(major: 0, minor: 1, patch: 3), AppSemanticVersion(major: 0, minor: 1, patch: 4))
        XCTAssertLessThan(AppSemanticVersion(major: 0, minor: 1, patch: 9), AppSemanticVersion(major: 0, minor: 1, patch: 10))
        XCTAssertLessThan(AppSemanticVersion(major: 0, minor: 9, patch: 9), AppSemanticVersion(major: 1, minor: 0, patch: 0))
    }

    func testSelectLatestUpdateFiltersDraftPrereleaseNonAppTagsAndPicksHighest() throws {
        let json = """
        [
          {
            "tag_name": "ikesu-v0.4.230",
            "draft": false,
            "prerelease": false,
            "html_url": "https://github.com/kazuph/ikesu/releases/tag/ikesu-v0.4.230",
            "body": "cli release",
            "assets": [
              {"name": "Ikesu-darwin-arm64.zip", "browser_download_url": "https://github.com/kazuph/ikesu/releases/download/ikesu-v0.4.230/Ikesu-darwin-arm64.zip"},
              {"name": "SHA256SUMS", "browser_download_url": "https://github.com/kazuph/ikesu/releases/download/ikesu-v0.4.230/SHA256SUMS"}
            ]
          },
          {
            "tag_name": "ikesu-app-v0.2.0",
            "draft": true,
            "prerelease": false,
            "html_url": "https://github.com/kazuph/ikesu/releases/tag/ikesu-app-v0.2.0",
            "body": "draft",
            "assets": [
              {"name": "Ikesu-darwin-arm64.zip", "browser_download_url": "https://github.com/kazuph/ikesu/releases/download/ikesu-app-v0.2.0/Ikesu-darwin-arm64.zip"},
              {"name": "SHA256SUMS", "browser_download_url": "https://github.com/kazuph/ikesu/releases/download/ikesu-app-v0.2.0/SHA256SUMS"}
            ]
          },
          {
            "tag_name": "ikesu-app-v0.1.4",
            "draft": false,
            "prerelease": false,
            "html_url": "https://github.com/kazuph/ikesu/releases/tag/ikesu-app-v0.1.4",
            "body": "stable 0.1.4",
            "assets": [
              {"name": "Ikesu-darwin-arm64.zip", "browser_download_url": "https://github.com/kazuph/ikesu/releases/download/ikesu-app-v0.1.4/Ikesu-darwin-arm64.zip"},
              {"name": "SHA256SUMS", "browser_download_url": "https://github.com/kazuph/ikesu/releases/download/ikesu-app-v0.1.4/SHA256SUMS"}
            ]
          },
          {
            "tag_name": "ikesu-app-v0.1.5",
            "draft": false,
            "prerelease": false,
            "html_url": "https://github.com/kazuph/ikesu/releases/tag/ikesu-app-v0.1.5",
            "body": "stable 0.1.5",
            "assets": [
              {"name": "Ikesu-darwin-arm64.zip", "browser_download_url": "https://github.com/kazuph/ikesu/releases/download/ikesu-app-v0.1.5/Ikesu-darwin-arm64.zip"},
              {"name": "SHA256SUMS", "browser_download_url": "https://github.com/kazuph/ikesu/releases/download/ikesu-app-v0.1.5/SHA256SUMS"}
            ]
          }
        ]
        """
        let data = Data(json.utf8)
        let selected = try AppUpdateSelector.selectLatestUpdate(
            fromReleasesJSON: data,
            currentVersion: AppSemanticVersion(major: 0, minor: 1, patch: 3)
        )
        XCTAssertEqual(selected?.version, AppSemanticVersion(major: 0, minor: 1, patch: 5))
        XCTAssertEqual(selected?.tagName, "ikesu-app-v0.1.5")

        let alreadyLatest = try AppUpdateSelector.selectLatestUpdate(
            fromReleasesJSON: data,
            currentVersion: AppSemanticVersion(major: 0, minor: 1, patch: 5)
        )
        XCTAssertNil(alreadyLatest)
    }

    func testChecksumVerificationMatchesAndRejectsTamperedData() {
        let payload = Data("ikesu-app-binary-payload".utf8)
        let digest = AppUpdateChecksum.sha256Hex(of: payload)
        let sums = """
        0000000000000000000000000000000000000000000000000000000000000000  Ikesu-darwin-arm64.dmg
        \(digest)  Ikesu-darwin-arm64.zip
        """

        XCTAssertTrue(AppUpdateChecksum.verify(data: payload, fileName: "Ikesu-darwin-arm64.zip", sumsText: sums))
        XCTAssertFalse(AppUpdateChecksum.verify(data: Data("tampered".utf8), fileName: "Ikesu-darwin-arm64.zip", sumsText: sums))
        XCTAssertFalse(AppUpdateChecksum.verify(data: payload, fileName: "missing.zip", sumsText: sums))
    }
}
