import XCTest

/// 判断待ちのパネル（S3・S13・S15・S16・PanelDetailsTests が共有する道具）。
extension E2ECase {
    /// パネルを閉じる（詳細 → 一覧 → 閉じる）。閉じたことは、端末の ベル が押せて、戻る が無いことで見る
    func closeDecisionPanel(_ app: XCUIApplication) {
        element(app, "decisions.back").tap()  // 詳細 → 一覧
        XCTAssertTrue(element(app, "decisions.count").waitForExistence(timeout: 10), "一覧の件数（decisions.count）が出ない")
        element(app, "decisions.back").tap()  // 一覧 → 閉じる
        let bell = element(app, "screen.bell")
        XCTAssertTrue(waitUntil(within: 10) { bell.isHittable && !element(app, "decisions.back").exists }, "パネルが閉じない")
    }
}
