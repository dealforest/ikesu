import XCTest
import IkesuCore

// 回答のバーの決まり（固定するか・選んだ内容の1行）の試験。Mac で流す。
final class AnswerBarTests: XCTestCase {

    /// 見えている高さが pinHeight ちょうどなら固定し、1pt でも足りなければ固定しない
    func testPinsAtPinHeightOrMore() {
        XCTAssertFalse(AnswerBar.pinned(visibleHeight: AnswerBar.pinHeight - 1, accessibilitySize: false))
        XCTAssertTrue(AnswerBar.pinned(visibleHeight: AnswerBar.pinHeight, accessibilitySize: false))
    }

    /// アクセシビリティの大きさの文字では、高さが十分でも固定しない
    func testAccessibilitySizeNeverPins() {
        XCTAssertFalse(AnswerBar.pinned(visibleHeight: 2000, accessibilitySize: true))
    }

    /// 選択・コメント・写真の順に、「 ・ 」でつなぐ
    func testSummaryJoinsPartsInOrder() {
        XCTAssertEqual(
            AnswerBar.summary(labels: ["承認", "却下"], unlisted: 0, hasOptions: true, hasComment: true, images: 2),
            "選択: 承認、却下 ・ コメントあり ・ 写真2枚")
    }

    /// 選択肢があり、まだ何も選んでいない
    func testSummaryNothingChosenYet() {
        XCTAssertEqual(
            AnswerBar.summary(labels: [], unlisted: 0, hasOptions: true, hasComment: false, images: 0),
            "まだ選んでいません")
    }

    /// 選択肢が無ければ、選択の部分は出さない
    func testSummaryWithoutOptionsAndChoicesHidesSelectionPart() {
        XCTAssertEqual(
            AnswerBar.summary(labels: [], unlisted: 0, hasOptions: false, hasComment: true, images: 0),
            "コメントあり")
    }

    /// 選択肢の一覧が空でも、送る選択が残っていれば、それを出す
    func testSummaryShowsChoiceEvenWhenOptionListIsEmpty() {
        XCTAssertEqual(
            AnswerBar.summary(labels: [], unlisted: 1, hasOptions: false, hasComment: false, images: 0),
            "選択: 一覧に無い選択1件")
    }

    /// 一覧に無い選択は、件数を後ろに足す
    func testSummaryCountsUnlistedChoices() {
        XCTAssertEqual(
            AnswerBar.summary(labels: ["承認"], unlisted: 2, hasOptions: true, hasComment: false, images: 0),
            "選択: 承認、一覧に無い選択2件")
    }

    /// 出す物が何も無ければ nil
    func testSummaryIsNilWhenNothingToShow() {
        XCTAssertNil(AnswerBar.summary(labels: [], unlisted: 0, hasOptions: false, hasComment: false, images: 0))
    }
}
