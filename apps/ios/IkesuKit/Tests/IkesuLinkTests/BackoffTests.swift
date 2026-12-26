import XCTest
@testable import IkesuLink

/// つなぎ直しの待ち時間（設計 7.6 E19・E21・C9）。式は Skeleton のコメントどおり
final class BackoffTests: XCTestCase {
    /// 2・4・8・16・32・60・60 秒（attempt 5 以降は 60 秒）
    func testDelayDoublesThenCapsAtSixtySeconds() {
        let expected: [Int] = [2, 4, 8, 16, 32, 60, 60, 60]
        for (attempt, secs) in expected.enumerated() {
            XCTAssertEqual(Backoff.delay(attempt: attempt, bridgeAway: false, slow: false), .seconds(secs), "attempt \(attempt)")
        }
    }

    /// 負の回数・とても大きい回数でも、2秒と60秒の範囲に収まる（あふれて落ちない）
    func testDelayClampsOutOfRangeAttempts() {
        XCTAssertEqual(Backoff.delay(attempt: -1, bridgeAway: false, slow: false), .seconds(2))
        XCTAssertEqual(Backoff.delay(attempt: Int.min, bridgeAway: false, slow: false), .seconds(2))
        XCTAssertEqual(Backoff.delay(attempt: Int.max, bridgeAway: false, slow: false), .seconds(60))
    }

    /// 相手が居ない終わり（1001・1012・1013）は、回数に関係なく 2 秒
    func testBridgeAwayIsAlwaysTwoSeconds() {
        for attempt in [0, 3, 9, Int.max] {
            XCTAssertEqual(Backoff.delay(attempt: attempt, bridgeAway: true, slow: false), .seconds(2))
        }
    }

    /// HTTP 401・1008 rate limit は、初回から 60 秒に固定する
    func testSlowIsSixtySecondsFromTheFirstTry() {
        for attempt in [0, 1, 4] {
            XCTAssertEqual(Backoff.delay(attempt: attempt, bridgeAway: false, slow: true), .seconds(60))
        }
    }
}
