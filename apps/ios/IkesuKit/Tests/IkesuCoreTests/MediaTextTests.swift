import Foundation
import IkesuCore
import XCTest

final class MediaTextTests: XCTestCase {
    func testSizeRoundsLikeAndroid() {
        XCTAssertEqual(MediaText.size(0), "")
        XCTAssertEqual(MediaText.size(-5), "")
        XCTAssertEqual(MediaText.size(12), "12 B")
        XCTAssertEqual(MediaText.size(1023), "1023 B")
        XCTAssertEqual(MediaText.size(1024), "1 KB")
        XCTAssertEqual(MediaText.size(340 * 1024), "340 KB")
        XCTAssertEqual(MediaText.size(1_048_575), "1024 KB")
        XCTAssertEqual(MediaText.size(1_048_576), "1.0 MB")
        XCTAssertEqual(MediaText.size(1_258_291), "1.2 MB")
    }

    func testLengthIsMinutesAndSeconds() {
        XCTAssertEqual(MediaText.length(milliseconds: 0), "")
        XCTAssertEqual(MediaText.length(milliseconds: -1), "")
        XCTAssertEqual(MediaText.length(milliseconds: 4000), "0:04")
        XCTAssertEqual(MediaText.length(milliseconds: 4600), "0:05")
        XCTAssertEqual(MediaText.length(milliseconds: 750_000), "12:30")
    }

    func testRemainingRoundsUpToMinutesAndShowsHours() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(MediaText.remaining(until: now.addingTimeInterval(23 * 3600 + 30 * 60), now: now),
                       "あと23時間で自動削除")
        XCTAssertEqual(MediaText.remaining(until: now.addingTimeInterval(59 * 60 + 1), now: now),
                       "あと1時間で自動削除")
        XCTAssertEqual(MediaText.remaining(until: now.addingTimeInterval(30), now: now),
                       "あと1分で自動削除")
        XCTAssertEqual(MediaText.remaining(until: now, now: now), "あと1分で自動削除")
        XCTAssertEqual(MediaText.remaining(until: now.addingTimeInterval(-600), now: now),
                       "あと1分で自動削除")
    }
}
