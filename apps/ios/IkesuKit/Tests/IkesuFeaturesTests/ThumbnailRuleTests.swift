import XCTest
@testable import IkesuFeatures

final class ThumbnailRuleTests: XCTestCase {
    /// 5つの値の全部の組（32通り）。載せるのは、全部が「良い」の組だけ
    func testOnlyTheAllGoodCombinationAccepts() {
        for mask in 0..<32 {
            let cancelled = mask & 1 != 0
            let isCurrent = mask & 2 != 0
            let locked = mask & 4 != 0
            let photoStillThere = mask & 8 != 0
            let sameData = mask & 16 != 0
            let expected = !cancelled && isCurrent && !locked && photoStillThere && sameData
            XCTAssertEqual(
                ThumbnailRule.accepts(cancelled: cancelled, isCurrent: isCurrent, locked: locked,
                                      photoStillThere: photoStillThere, sameData: sameData),
                expected,
                "cancelled=\(cancelled) isCurrent=\(isCurrent) locked=\(locked) photo=\(photoStillThere) same=\(sameData)")
        }
    }

    func testTheGoodCaseAccepts() {
        XCTAssertTrue(ThumbnailRule.accepts(cancelled: false, isCurrent: true, locked: false, photoStillThere: true, sameData: true))
    }
}
