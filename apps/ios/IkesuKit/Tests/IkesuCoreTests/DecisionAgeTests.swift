import IkesuCore
import XCTest

/// 判断待ちの行に出す「経った時間」の文。時計は引数で渡す（本物の時刻には頼まない）
final class DecisionAgeTests: XCTestCase {
    private let now: Int64 = 10_000_000_000

    private func age(_ diffMs: Int64) -> String? {
        DecisionAge.text(createdMs: now - diffMs, nowMs: now)
    }

    func testJustNowUnderAMinute() {
        XCTAssertEqual(age(0), "たった今")
        XCTAssertEqual(age(59_000), "たった今")
    }

    func testMinutesFromSixtySeconds() {
        XCTAssertEqual(age(60_000), "1分前")
        XCTAssertEqual(age(59 * 60_000 + 59_000), "59分前")
    }

    func testHoursFromSixtyMinutes() {
        XCTAssertEqual(age(60 * 60_000), "1時間前")
        XCTAssertEqual(age(23 * 3_600_000 + 59 * 60_000), "23時間前", "23時間59分は、まだ23時間")
    }

    func testDaysFromTwentyFourHours() {
        XCTAssertEqual(age(24 * 3_600_000), "1日前")
        XCTAssertEqual(age(3 * 24 * 3_600_000 + 5 * 3_600_000), "3日前")
    }

    func testFutureWithinAMinuteCountsAsJustNow() {
        XCTAssertEqual(age(-59_000), "たった今", "未来59秒は、時計のずれとして「たった今」")
    }

    func testFutureBeyondAMinuteHasNoText() {
        XCTAssertNil(age(-61_000), "未来61秒は、無い物として文を出さない")
    }

    func testMissingOrNonPositiveTimeHasNoText() {
        XCTAssertNil(DecisionAge.text(createdMs: nil, nowMs: now))
        XCTAssertNil(DecisionAge.text(createdMs: 0, nowMs: now))
        XCTAssertNil(DecisionAge.text(createdMs: -5, nowMs: now))
    }
}
