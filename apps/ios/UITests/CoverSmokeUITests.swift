import XCTest

/// 軽い UI テスト（差し込み口つきで起こす: IKESU_HOOK_DIR に一時フォルダ、IKESU_HOOK_RESET=1）。
/// 起動 → ホームへ → 戻る、の後で、覆いが無く、中身の入れ物（root.content）が画面にあって隠れていない。
/// 裏にいる間に覆いが「出た」ことは、XCUITest では見ない（AppTests の PrivacyCoverWindowTests が見る）。
@MainActor
final class CoverSmokeUITests: XCTestCase {
    private var hookDir: URL!

    override func setUp() async throws {
        continueAfterFailure = false
        hookDir = FileManager.default.temporaryDirectory.appendingPathComponent("ikesu-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: hookDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: hookDir)
    }

    func testLaunchHomeAndBackShowsRootContentUncovered() throws {
        let app = XCUIApplication()
        app.launchEnvironment["IKESU_HOOK_DIR"] = hookDir.path
        app.launchEnvironment["IKESU_HOOK_RESET"] = "1"
        app.launch()

        let root = app.descendants(matching: .any)["root.content"]
        XCTAssertTrue(root.waitForExistence(timeout: 10))
        XCTAssertTrue(becomesHittable(root, within: 5), "覆いに隠れていない")

        XCUIDevice.shared.press(.home)
        app.activate()

        let rootAgain = app.descendants(matching: .any)["root.content"]
        XCTAssertTrue(rootAgain.waitForExistence(timeout: 10))
        XCTAssertTrue(becomesHittable(rootAgain, within: 5), "戻った後も、覆いに隠れていない")
        // 中の目印（mark.*）は、この試験では問い合わせない。問い合わせると、試験の実行役（xctest）が落ちることがあった（iPad mini で再現・7回中3回）。目印は AppTests が見る
    }
}
