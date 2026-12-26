import XCTest
import IkesuCore

// ScreenRouting・UnsequencedError・ScreenSizing の試験。
// 期待値は Android の ScreenRouteTest.kt（screenSendBlock）と ScreenHeaderLabelTest.kt、設計 6.7・7.6 の表に合わせる。
final class ScreenRoutingTests: XCTestCase {

    // MARK: UnsequencedError.classify（設計 7.6「キーが無い error の分け方」の表。上の行から順）

    func testClassifyOperateRequired() {
        XCTAssertEqual(UnsequencedError.classify(message: "operate required"), .operateRequired)
    }

    func testClassifyOperateRejected() {
        XCTAssertEqual(UnsequencedError.classify(message: "operate rejected"), .operateRejected)
    }

    func testClassifyLaterNotFound() {
        XCTAssertEqual(UnsequencedError.classify(message: "判断待ちが見つかりません"), .laterNotFound)
    }

    func testClassifyFileSaveFailedByPrefix() {
        // bridge は「保存できませんでした: <理由>」を返すので、先頭の一致で分ける。
        XCTAssertEqual(UnsequencedError.classify(message: "保存できませんでした"), .fileSaveFailed)
        XCTAssertEqual(UnsequencedError.classify(message: "保存できませんでした: base64 が不正です"), .fileSaveFailed)
    }

    func testClassifyFileTooLarge() {
        XCTAssertEqual(UnsequencedError.classify(message: "ファイルが大きすぎます"), .fileSaveFailed)
    }

    func testClassifyStaleBeat() {
        XCTAssertEqual(UnsequencedError.classify(message: "stale beat"), .staleBeat)
    }

    func testClassifyPermissionDenied() {
        XCTAssertEqual(UnsequencedError.classify(message: "permission denied"), .permissionDenied)
    }

    func testClassifyUnknownTextIsOther() {
        XCTAssertEqual(UnsequencedError.classify(message: "something else"), .other)
        // 空の文は、どの行にも当たらない。
        XCTAssertEqual(UnsequencedError.classify(message: ""), .other)
        // 「保存できませんでした」を途中に含むだけの文は、頭でないので当たらない。
        XCTAssertEqual(UnsequencedError.classify(message: "x 保存できませんでした"), .other)
        // 完全一致の行は、余分な文字が付くと当たらない（末尾の空白）。
        XCTAssertEqual(UnsequencedError.classify(message: "operate required "), .other)
        XCTAssertEqual(UnsequencedError.classify(message: "stale beat2"), .other)
    }

    // MARK: ScreenRouting.sendBlock（条件は1つずつ。ほかは送れる状態にする）

    func testSendBlockNoneWhenEverythingIsReady() {
        XCTAssertEqual(ScreenRouting.sendBlock(connected: true, operable: true, screenId: 2), .none)
    }

    func testSendBlockScreenIdZeroIsAScreen() {
        // 番号 0 は、ちゃんと番号のある画面（nil ではない）。
        XCTAssertEqual(ScreenRouting.sendBlock(connected: true, operable: true, screenId: 0), .none)
    }

    func testSendBlockDisconnectedOnlyWhenNotConnected() {
        XCTAssertEqual(ScreenRouting.sendBlock(connected: false, operable: true, screenId: 2), .disconnected)
    }

    func testSendBlockLockedOnlyWhenNotOperable() {
        XCTAssertEqual(ScreenRouting.sendBlock(connected: true, operable: false, screenId: 2), .locked)
    }

    func testSendBlockScreenNotOpenOnlyWhenNoScreenId() {
        XCTAssertEqual(ScreenRouting.sendBlock(connected: true, operable: true, screenId: nil), .screenNotOpen)
    }

    func testSendBlockOrderDisconnectedBeforeLockedBeforeScreen() {
        // 2つ以上の理由が当たるとき、順は 切れている → 鍵 → 画面の番号 の順。
        XCTAssertEqual(ScreenRouting.sendBlock(connected: false, operable: false, screenId: nil), .disconnected)
        XCTAssertEqual(ScreenRouting.sendBlock(connected: true, operable: false, screenId: nil), .locked)
    }

    // MARK: ScreenSendBlock.failureText（文は設計 6.7 の「一時の知らせ」の表）

    func testFailureTextPerReason() {
        XCTAssertEqual(ScreenSendBlock.disconnected.failureText, "回線が切れています。再接続後に送り直してください")
        XCTAssertEqual(ScreenSendBlock.locked.failureText, "閲覧のみです。顔・指紋で操作再開してから送ってください")
        XCTAssertEqual(ScreenSendBlock.screenNotOpen.failureText, "PC の画面が開いていないので、送れませんでした")
        XCTAssertEqual(ScreenSendBlock.none.failureText, "送信できませんでした。もう一度送ってください")
    }

    func testFileFailureText() {
        XCTAssertEqual(ScreenSendBlock.fileFailureText, "ファイルを送れませんでした")
    }

    // MARK: ScreenRouting.headerLabel

    func testHeaderLabelShowsTriangleOnlyWithTwoOrMoreSources() {
        XCTAssertEqual(ScreenRouting.headerLabel(base: "Mac mini", sourceCount: 0), "Mac mini")
        XCTAssertEqual(ScreenRouting.headerLabel(base: "Mac mini", sourceCount: 1), "Mac mini")
        XCTAssertEqual(ScreenRouting.headerLabel(base: "Mac mini", sourceCount: 2), "Mac mini ▾")
        XCTAssertEqual(ScreenRouting.headerLabel(base: "Mac Air", sourceCount: 3), "Mac Air ▾")
        XCTAssertEqual(ScreenRouting.headerLabel(base: "Mac mini（閲覧のみ）", sourceCount: 2), "Mac mini（閲覧のみ） ▾")
    }

    // MARK: ScreenSizing.shouldSend（5つの条件がすべてそろったときだけ true）

    private func sizing(
        hasScreen: Bool = true,
        displayable: Bool = true,
        visible: Bool = true,
        current: (cols: Int, rows: Int)? = (60, 18),
        lastSent: (cols: Int, rows: Int)? = (60, 40)
    ) -> Bool {
        ScreenSizing.shouldSend(hasScreen: hasScreen, displayable: displayable, visible: visible,
                                current: current, lastSent: lastSent)
    }

    func testShouldSendWhenAllConditionsHold() {
        XCTAssertTrue(sizing())
    }

    func testShouldSendFalseWhenNoScreen() {
        XCTAssertFalse(sizing(hasScreen: false))
    }

    func testShouldSendFalseWhenNotDisplayable() {
        XCTAssertFalse(sizing(displayable: false))
    }

    func testShouldSendFalseWhenNotVisible() {
        XCTAssertFalse(sizing(visible: false))
    }

    func testShouldSendFalseWhenCurrentSizeUnknown() {
        XCTAssertFalse(sizing(current: nil))
    }

    func testShouldSendTrueWhenNothingWasSentYet() {
        // 最後に送った大きさを忘れている（nil）ときは「違う」扱い。
        XCTAssertTrue(sizing(lastSent: nil))
    }

    func testShouldSendFalseWhenSameSize() {
        XCTAssertFalse(sizing(current: (60, 40), lastSent: (60, 40)))
    }

    func testShouldSendTrueWhenOnlyColumnsDiffer() {
        XCTAssertTrue(sizing(current: (61, 40), lastSent: (60, 40)))
    }

    func testShouldSendTrueWhenOnlyRowsDiffer() {
        XCTAssertTrue(sizing(current: (60, 41), lastSent: (60, 40)))
    }
}
