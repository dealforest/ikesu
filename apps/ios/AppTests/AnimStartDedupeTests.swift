#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import XCTest
@testable import Ikesu

/// 試験用の差し込み口の判断（AnimStartDedupe）。UIKit に触れず、同じ始まりの2回目だけを捨てる事を確かめる
final class AnimStartDedupeTests: XCTestCase {
    func testSecondStartBeforeEndIsDropped() {
        var d = AnimStartDedupe()
        XCTAssertEqual(d.started("state|layer|backgroundColor|1"), .pass)
        XCTAssertEqual(d.started("state|layer|backgroundColor|1"), .drop)
        XCTAssertEqual(d.dropped, 1)
        d.stopped("state|layer|backgroundColor|1")
        XCTAssertEqual(d.started("state|layer|backgroundColor|1"), .pass, "終わりのあとの同じ動きは、新しい動きとして渡す")
    }

    func testStartEndStartEndPassesAll() {
        var d = AnimStartDedupe()
        XCTAssertEqual(d.started("k"), .pass)
        d.stopped("k")
        XCTAssertEqual(d.started("k"), .pass)
        d.stopped("k")
        XCTAssertEqual(d.dropped, 0)
    }

    func testDifferentLayerWithSameKeyAndBeginIsNotDropped() {
        var d = AnimStartDedupe()
        XCTAssertEqual(d.started("state|layerA|opacity|5"), .pass)
        XCTAssertEqual(d.started("state|layerB|opacity|5"), .pass, "別の層の同じ鍵・同じ開始時刻は、別の動き")
        XCTAssertEqual(d.dropped, 0)
    }
}
#endif
