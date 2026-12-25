import XCTest

// アプリを起こして、最小の画面（識別子 root.content）が出ることだけを見る。
// 本物の相手は要らない。文字は見ない。
@MainActor
final class SmokeUITests: XCTestCase {
    func testLaunchShowsRootContent() {
        let app = XCUIApplication()
        app.launch()
        let root = app.descendants(matching: .any)["root.content"]
        XCTAssertTrue(root.waitForExistence(timeout: 10))
    }
}
