import XCTest

/// iPad の画面の並び（設計 6.1・6.2）。**iPad 専用**（UITests/required-a1-ipad.txt にだけ行がある。iPhone では流さない）。
/// 横向きでベルを押すと、端末（screen.terminal）と判断待ちのパネル（decisions.count）が同時に見え、端末は、パネルの分だけ狭くなる。
/// 向きを 横 → 縦 → 横 と4回くり返しても、パネルは開いたまま見えている。
/// 差し込み口つき・未登録で起こす（判断待ちは出さない）。向きは tearDown で縦に戻す。
@MainActor
final class IPadLayoutTests: XCTestCase {
    private var hookDir: URL!

    override func setUp() async throws {
        continueAfterFailure = false
        hookDir = FileManager.default.temporaryDirectory.appendingPathComponent("ikesu-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: hookDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        XCUIDevice.shared.orientation = .portrait
        try? FileManager.default.removeItem(at: hookDir)
    }

    /// 起動する（差し込み口のフォルダを渡し、保存の領域を空にして、未登録で始まる）
    private func launchApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["IKESU_HOOK_DIR"] = hookDir.path
        app.launchEnvironment["IKESU_HOOK_RESET"] = "1"
        app.launch()
        return app
    }

    /// 向きが目的のものになるまで待つ（状態を見て待つ。決まった時間だけの待ちではない）。成り立てば true
    private func waitForLandscape(_ landscape: Bool, _ root: XCUIElement) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if (root.frame.width > root.frame.height) == landscape { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return (root.frame.width > root.frame.height) == landscape
    }

    /// もう出ていれば、すぐ true（waitForExistence は、出ていても1秒ほど待ってから見る）
    private func appears(_ element: XCUIElement, _ seconds: TimeInterval) -> Bool {
        element.exists || element.waitForExistence(timeout: seconds)
    }

    func testBellInLandscapeShowsPanelBesideTerminalAndStaysAcrossRotations() throws {
        let app = launchApp()
        let root = app.descendants(matching: .any)["root.content"]
        XCTAssertTrue(appears(root, 10))

        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitForLandscape(true, root), "横向きになる")
        XCTAssertTrue(becomesHittable(root, within: 5), "横向きで、画面が隠れていない")

        let terminal = app.descendants(matching: .any)["screen.terminal"]
        XCTAssertTrue(appears(terminal, 10))
        let widthBefore = terminal.frame.width

        let bell = app.descendants(matching: .any)["screen.bell"]
        XCTAssertTrue(appears(bell, 10))
        bell.tap()

        let count = app.descendants(matching: .any)["decisions.count"]
        XCTAssertTrue(appears(count, 5), "ベルで、判断待ちのパネルが出る")
        XCTAssertTrue(terminal.exists, "端末とパネルが、同時に見えている")
        XCTAssertLessThan(terminal.frame.width, widthBefore, "端末は、パネルの分だけ狭くなる（横に並んでいる）")

        // 横 → 縦 → 横 を4回くり返す。パネルは、そのたびに見えていて、閉じない
        for _ in 0..<4 {
            XCUIDevice.shared.orientation = .portrait
            XCTAssertTrue(waitForLandscape(false, root), "縦向きになる")
            XCTAssertTrue(appears(count, 5), "縦に回してもパネルが開いたまま（縦）")

            XCUIDevice.shared.orientation = .landscapeLeft
            XCTAssertTrue(waitForLandscape(true, root), "横向きに戻る")
            XCTAssertTrue(appears(count, 5), "横に戻してもパネルが開いたまま（横）")
            XCTAssertTrue(becomesHittable(count, within: 5), "パネルが押せる")
        }
    }
}
