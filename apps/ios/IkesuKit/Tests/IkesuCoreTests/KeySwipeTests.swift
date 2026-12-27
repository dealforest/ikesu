import XCTest
import IkesuCore

// KeySwipe の試験。期待値は Android の KeySwipeTest.kt（threshold 24）と同じ。
// 2026-11-17 の不具合（ESC を上へはじくと、動くたびに exit を打ち直した）を、1回だけ打つ試験で守る。
final class KeySwipeTests: XCTestCase {

    func testQuickSwipeTypesTheAlternativeOnceHoweverManyMovesFollow() {
        let swipe = KeySwipe(hasAlternative: true, threshold: 24)
        swipe.down(y: 500)
        var presses = 0
        for y in [495.0, 480, 470, 460, 450, 440, 430, 420, 410] {
            if swipe.move(y: y, bubbleShown: false).press == .alternative { presses += 1 }
        }
        XCTAssertEqual(presses, 1)
        XCTAssertNil(swipe.release(bubbleShown: false))
    }

    func testTapTypesTheMainKey() {
        let swipe = KeySwipe(hasAlternative: true, threshold: 24)
        swipe.down(y: 500)
        XCTAssertNil(swipe.move(y: 498, bubbleShown: false).press)
        XCTAssertEqual(swipe.release(bubbleShown: false), .main)
    }

    func testHoldThenSlideUpTypesTheAlternativeOnRelease() {
        let swipe = KeySwipe(hasAlternative: true, threshold: 24)
        swipe.down(y: 500)
        let first = swipe.move(y: 450, bubbleShown: true)
        XCTAssertTrue(first.changed)
        XCTAssertNil(first.press)
        XCTAssertNil(swipe.move(y: 440, bubbleShown: true).press)
        XCTAssertEqual(swipe.release(bubbleShown: true), .alternative)
        XCTAssertNil(swipe.release(bubbleShown: true))
    }

    func testHoldAndReleaseBelowTypesNothing() {
        let swipe = KeySwipe(hasAlternative: true, threshold: 24)
        swipe.down(y: 500)
        XCTAssertNil(swipe.release(bubbleShown: true))
    }

    func testKeyWithoutAlternativeNeverSwipes() {
        let swipe = KeySwipe(hasAlternative: false, threshold: 24)
        swipe.down(y: 500)
        XCTAssertFalse(swipe.move(y: 100, bubbleShown: false).changed)
        XCTAssertFalse(swipe.up)
        XCTAssertEqual(swipe.release(bubbleShown: false), .main)
    }

    func testCancelTypesNothing() {
        let swipe = KeySwipe(hasAlternative: true, threshold: 24)
        swipe.down(y: 500)
        swipe.cancel()
        XCTAssertNil(swipe.move(y: 400, bubbleShown: false).press)
        XCTAssertNil(swipe.release(bubbleShown: false))
    }

    func testNewTouchIsNotUpBeforeItMoves() {
        let swipe = KeySwipe(hasAlternative: true, threshold: 24)
        swipe.down(y: 500)
        _ = swipe.move(y: 400, bubbleShown: true)
        swipe.cancel()
        swipe.down(y: 500)
        XCTAssertFalse(swipe.up)
        XCTAssertNil(swipe.release(bubbleShown: true), "動かさずに泡を出して離したら、何も打たない")
    }

    func testEachTouchStartsFresh() {
        let swipe = KeySwipe(hasAlternative: true, threshold: 24)
        swipe.down(y: 500)
        _ = swipe.move(y: 400, bubbleShown: false)
        _ = swipe.release(bubbleShown: false)
        swipe.down(y: 500)
        XCTAssertEqual(swipe.move(y: 400, bubbleShown: false).press, .alternative)
    }

    func testThresholdIsStrictlyGreaterThan() {
        // ちょうど 24 上は、まだ「上」ではない。1 超えると「上」になる。
        let swipe = KeySwipe(hasAlternative: true, threshold: 24)
        swipe.down(y: 500)
        XCTAssertFalse(swipe.move(y: 476, bubbleShown: true).changed)
        XCTAssertFalse(swipe.up)
        XCTAssertTrue(swipe.move(y: 475, bubbleShown: true).changed)
        XCTAssertTrue(swipe.up)
    }

    func testReleaseBelowAfterGoingUpTypesNothing() {
        // 泡を出したまま上へ行き、下へ戻して離すと、何も打たない。
        let swipe = KeySwipe(hasAlternative: true, threshold: 24)
        swipe.down(y: 500)
        _ = swipe.move(y: 450, bubbleShown: true)
        XCTAssertTrue(swipe.move(y: 499, bubbleShown: true).changed)
        XCTAssertFalse(swipe.up)
        XCTAssertNil(swipe.release(bubbleShown: true))
    }

    func testUpChangesAreReported() {
        // 上の状態が変わったときだけ changed が true（泡の色を変えるため）。
        let swipe = KeySwipe(hasAlternative: true, threshold: 24)
        swipe.down(y: 500)
        XCTAssertTrue(swipe.move(y: 470, bubbleShown: true).changed)
        XCTAssertFalse(swipe.move(y: 465, bubbleShown: true).changed)
        XCTAssertTrue(swipe.up)
    }

    // MARK: 離した時だけ打つキー（ESC の exit）

    func testWaitingKeyTypesNothingUntilReleased() {
        let swipe = KeySwipe(hasAlternative: true, threshold: 24, waitsForRelease: true)
        swipe.down(y: 500)
        for y in [480.0, 460, 440, 400] {
            XCTAssertNil(swipe.move(y: y, bubbleShown: false).press, "動かしただけでは打たない")
        }
        XCTAssertEqual(swipe.release(bubbleShown: true), .alternative)
        XCTAssertNil(swipe.release(bubbleShown: true), "1回だけ")
    }

    func testWaitingKeyTypesNothingWhenTheBubbleWasNeverShown() {
        let swipe = KeySwipe(hasAlternative: true, threshold: 24, waitsForRelease: true)
        swipe.down(y: 500)
        XCTAssertTrue(swipe.move(y: 400, bubbleShown: false).changed)
        XCTAssertNil(swipe.release(bubbleShown: false), "何が打たれるかを見せないまま、打った")
    }

    func testWaitingKeyBroughtBackDownTypesNothing() {
        let swipe = KeySwipe(hasAlternative: true, threshold: 24, waitsForRelease: true)
        swipe.down(y: 500)
        XCTAssertTrue(swipe.move(y: 460, bubbleShown: false).changed)
        XCTAssertTrue(swipe.move(y: 499, bubbleShown: true).changed)
        XCTAssertNil(swipe.release(bubbleShown: true))
    }

    func testWaitingKeyTapStillTypesTheMainKey() {
        let swipe = KeySwipe(hasAlternative: true, threshold: 24, waitsForRelease: true)
        swipe.down(y: 500)
        XCTAssertEqual(swipe.release(bubbleShown: false), .main)
    }
}
