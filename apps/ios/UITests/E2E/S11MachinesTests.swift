import XCTest

/// S11 PC の切り替え（設計 9.3 の S11・手順の表の S11）。
/// 初めの状態: A・B に登録済み。A に判断待ち1件、B に2件。認証は approve。
/// 送る先が替わったことは、PC 側のファイル（T/a/s11.txt・T/b/s11.txt）で見る。
@MainActor
final class S11MachinesTests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    /// 入力欄の案内が「送れるとき」の文（ScreenStatus.inputPlaceholder。設計 6.7）
    private let sendablePlaceholder = "ここに打って Enter で送る（空で Enter は改行を送る）"

    func testS11SwitchMachine() throws {
        let f = fixtures
        try f.resetHost()
        try f.setBiometry(.approve)
        let app = f.launchFresh()
        try f.registerAandB(app: app)
        try f.ask("s11-a")
        try f.ask("s11-b1")
        try f.ask("s11-b2")

        // 1: A の画面で echo a。見ている PC は A
        let input = app.descendants(matching: .any)["screen.input"]
        XCTAssertTrue(waitUntil(within: 15) { input.exists && input.isHittable && placeholder(input) == self.sendablePlaceholder },
                      "A の入力欄の案内が、送れるときの文にならない: \(placeholder(input))")
        sendLine(app, "echo a >> ~/s11.txt")

        // 2: 帯の PC 名 →「B」。一覧が閉じて、端末が前に戻る
        let machine = app.descendants(matching: .any)["screen.machine"]
        XCTAssertTrue(machine.waitForExistence(timeout: 10) && machine.isHittable, "PC 名（screen.machine）が押せない")
        machine.tap()
        let rowB = app.descendants(matching: .any)["screen.machine.B"]
        XCTAssertTrue(rowB.waitForExistence(timeout: 10) && rowB.isHittable, "切り替えの一覧に B が出ない")
        rowB.tap()
        XCTAssertTrue(waitUntil(within: 10) { !rowB.exists }, "B を選んだ後も切り替えの一覧が閉じない")
        XCTAssertTrue(waitUntil(within: 10) { machine.exists && machine.isHittable && machine.label.contains("B") },
                      "帯の PC 名が B に替わらない: \(machine.label)")

        // 3: B に鍵がかかっていれば「顔・指紋で開く」を押し、B の画面が開くのを待つ
        let statusAction = app.descendants(matching: .any)["screen.statusAction"]
        if statusAction.waitForExistence(timeout: 5), statusAction.isHittable {
            statusAction.tap()
        }
        XCTAssertTrue(waitUntil(within: 30) { input.exists && input.isHittable && self.placeholder(input) == self.sendablePlaceholder },
                      "B の画面が開かない（入力欄の案内が送れるときの文にならない）: \(placeholder(input))")

        // 4: B の画面で echo b。送る先は B、件数は A と B の合計 3
        sendLine(app, "echo b >> ~/s11.txt")
        let count = app.descendants(matching: .any)["screen.bell.count"]
        XCTAssertTrue(waitUntil(within: 10) { count.exists && count.label == "3" },
                      "ベルの件数が 3 にならない: \(count.exists ? count.label : "（無い）")")

        let aFile = try f.bridge.run(["read", "A", "s11.txt"])
        XCTAssertEqual(aFile.rc, 0, "A の s11.txt が読めない: \(aFile.err)")
        XCTAssertEqual(aFile.out.trimmingCharacters(in: .whitespacesAndNewlines), "a",
                       "A へ送った内容が違う（A の s11.txt は a だけのはず）")
        let bFile = try f.bridge.run(["read", "B", "s11.txt"])
        XCTAssertEqual(bFile.rc, 0, "B の s11.txt が読めない: \(bFile.err)")
        XCTAssertEqual(bFile.out.trimmingCharacters(in: .whitespacesAndNewlines), "b",
                       "B へ送った内容が違う（B の s11.txt は b だけのはず）")
    }

    // MARK: 試験の中だけの道具

    /// 文字を打って、Enter を2回（1回目は文字を送り、2回目は空の改行で実行する）
    private func sendLine(_ app: XCUIApplication, _ text: String) {
        let input = app.descendants(matching: .any)["screen.input"]
        input.tap()
        input.typeText(text)
        let enter = app.descendants(matching: .any)["screen.enter"]
        XCTAssertTrue(enter.isHittable, "送るボタン（screen.enter）が押せない")
        enter.tap()
        XCTAssertTrue(enter.isHittable, "送るボタン（screen.enter）が押せない（2回目）")
        enter.tap()
    }

    private func placeholder(_ element: XCUIElement) -> String {
        (element.placeholderValue) ?? ""
    }

    /// 条件が成り立つまで、状態を見て待つ（期限つき。決まった時間は待たない）
    private func waitUntil(within seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            _ = XCTWaiter().wait(for: [XCTestExpectation(description: "poll")], timeout: 0.2)
        }
        return condition()
    }
}
