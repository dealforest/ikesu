import XCTest

/// 狭い幅（iPhone）の判断待ちの詳細を、本物の操作で行き来する: 戻るボタン・左端から払う・幅の1/4で離す・戻ってすぐ別の行。
/// iPhone だけで流す（広い幅には、この重ねた画面が無い。iPad では、戻るは decisions.back になる）。
@MainActor
final class NarrowDetailE2ETests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    /// 狭い幅の詳細を、本物の操作で行き来する。戻る（2回）・左端から払う（2回）・幅の1/4で離す（詳細のまま、選択が残り回答が押せる）・
    /// 戻ってすぐ別の行（2回）。押す所は panelBackToList（詳細の戻る）だけ。見る所は、詳細の本文・一覧の件数・判断待ちの識別子が無い事
    func testNarrowDetailBackSwipeAndNextRow() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerA(app: app)
        let first = Fixtures.asks["s3-1"]!, second = Fixtures.asks["s3-2"]!
        try f.ask("s3-1")
        try f.ask("s3-2")
        XCTAssertTrue(try f.waitForPending(title: first.title, pc: "A", within: 30), "判断待ち 1件目が list A に出ない")
        XCTAssertTrue(try f.waitForPending(title: second.title, pc: "A", within: 30), "判断待ち 2件目が list A に出ない")
        let bell = element(app, "screen.bell")
        XCTAssertTrue(element(app, "mark.screen.accepts").waitForExistence(timeout: 30), "画面が次の入力を受けられない")
        bell.tap()
        XCTAssertTrue(element(app, "decisions.count").waitForExistence(timeout: 20), "判断待ちの一覧が開かない")

        func openRow(_ title: String, _ marker: String) {
            let row = decisionRow(app, title: title)
            XCTAssertTrue(scrollIntoView(row, in: app), "行（\(title)）が押せない")
            row.tap()
            XCTAssertTrue(waitHittable(bodyMarker(marker, in: app), timeout: 30), "詳細の本文（\(marker)）が出ない")
        }

        // 1. 戻る: 同じ行を開いては戻る（2回）。戻るたびに一覧（件数）が出る
        for i in 1...2 {
            openRow(first.title, first.marker)
            XCTAssertTrue(panelBackToList(app), "\(i)回目: 戻るで一覧へ戻らない")
        }
        // 2. 左端から最後まで払う: 同じ行を開いては払う（2回）。払うたびに一覧が出る
        for i in 1...2 {
            openRow(first.title, first.marker)
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
                .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)))
            XCTAssertTrue(waitUntil(within: 10) { element(app, "decisions.count").exists && !panelDetailIsShown(app) },
                          "\(i)回目: 払うと一覧へ戻らない")
        }
        // 3. 選んで、左端から幅の1/4まで払い、左へ戻して離す（半分より手前なので戻る）: 詳細のまま、選択が残り、回答が押せる
        openRow(first.title, first.marker)
        let option = element(app, "decisions.option.ok")
        XCTAssertTrue(waitHittable(option), "選択肢（decisions.option.ok）が押せない")
        option.tap()
        XCTAssertTrue(waitUntil(within: 5) { option.isSelected }, "選んだ直後、選択肢（decisions.option.ok）が選ばれていない")
        XCTAssertTrue(waitUntil(within: 5) { element(app, "decisions.answer").isEnabled }, "選んだ直後、回答する（decisions.answer）が押せない")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)),
                   withVelocity: .slow, thenHoldForDuration: 0.5)
        XCTAssertTrue(waitHittable(bodyMarker(first.marker, in: app), timeout: 5), "途中で離した後、詳細のまま（本文が出ない）")
        XCTAssertTrue(waitUntil(within: 5) { element(app, "decisions.option.ok").isSelected }, "途中で離した後、選択肢（decisions.option.ok）の選択が消えた")
        XCTAssertTrue(waitUntil(within: 5) { element(app, "decisions.answer").isEnabled }, "途中で離した後、回答する（decisions.answer）が押せない")
        XCTAssertTrue(waitHittable(element(app, "decisions.answer"), timeout: 5), "途中で離した後、回答する（decisions.answer）に届かない")
        // 4. 戻ってすぐ別の行（2回）: 戻ると一覧、別の行の詳細が出て、消えない
        for i in 1...2 {
            if panelDetailIsShown(app) {
                XCTAssertTrue(panelBackToList(app), "\(i)回目: 戻るで一覧へ戻らない")
            }
            openRow(second.title, second.marker)
            XCTAssertTrue(waitHittable(bodyMarker(second.marker, in: app), timeout: 3), "\(i)回目: 別の行の詳細が消えた")
        }
        XCTAssertTrue(panelBackToList(app), "最後の戻るで一覧へ戻らない")
        XCTAssertTrue(panelCloseByButton(app), "一覧の閉じるでパネルが閉じない")
    }
}
