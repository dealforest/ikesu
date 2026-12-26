import XCTest

/// 一時の撮影（T25）。見終わったら消す。
@MainActor
final class T25ShotsTempTests: E2ECase {
    private let out = "/private/tmp/claude-501/s/981680490792/scratchpad/T25-shots/"

    private func shot(_ name: String) {
        let data = XCUIScreen.main.screenshot().pngRepresentation
        try? data.write(to: URL(fileURLWithPath: out + name + ".png"))
    }

    func testShotsAuthenticated() throws {
        let fx = Fixtures(bridge: bridge, directory: e2eDirectory)
        try fx.resetHost()
        try fx.setBiometry(.approve)
        let app = fx.launchFresh()
        try fx.registerA(app: app)
        try fx.ask("s3-1")
        _ = try fx.waitForPending(title: Fixtures.asks["s3-1"]!.title, pc: "A", within: 10)
        let root = app.descendants(matching: .any)["root.content"]
        XCTAssertTrue(root.waitForExistence(timeout: 10))
        let action = app.descendants(matching: .any)["screen.statusAction"]
        XCTAssertTrue(action.waitForExistence(timeout: 10))
        action.tap()
        let status = app.descendants(matching: .any)["screen.status"]
        XCTAssertTrue(status.waitForNonExistence(timeout: 20), "認証の後、画面が開く")
        _ = app.descendants(matching: .any)["screen.input"].waitForExistence(timeout: 10)
        shot("A1-portrait-open-screen-closed-panel")
        app.descendants(matching: .any)["screen.bell"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["decisions.count"].waitForExistence(timeout: 10))
        shot("A2-portrait-screen-panel")
        XCUIDevice.shared.orientation = .landscapeLeft
        _ = app.descendants(matching: .any)["decisions.count"].waitForExistence(timeout: 10)
        shot("A3-landscape-screen-panel")
        app.descendants(matching: .any)["decisions.back"].firstMatch.tap()
        _ = app.descendants(matching: .any)["screen.input"].waitForExistence(timeout: 5)
        shot("A4-landscape-screen-closed-panel")
    }
}
