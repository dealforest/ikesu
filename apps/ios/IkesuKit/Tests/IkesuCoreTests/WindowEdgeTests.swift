import XCTest
import IkesuCore

/// iPad の窓の下の縁の空き（WindowEdge）の試験
final class WindowEdgeTests: XCTestCase {
    func testPadKeepsTheKeysAboveTheResizeBand() {
        XCTAssertEqual(WindowEdge.bottomGap(isPad: true, safeBottom: 0), 56)
        XCTAssertEqual(WindowEdge.bottomGap(isPad: true, safeBottom: 20), 36, "安全領域と合わせて 56")
        XCTAssertEqual(WindowEdge.bottomGap(isPad: true, safeBottom: 420), 4, "キーボードが出ている間は、ふだんの空き")
    }

    func testPhoneKeepsThePlainGap() {
        for safe in [0.0, 21, 34, 300] {
            XCTAssertEqual(WindowEdge.bottomGap(isPad: false, safeBottom: safe), 4)
        }
    }
}
