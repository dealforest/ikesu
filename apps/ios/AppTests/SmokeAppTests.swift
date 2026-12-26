import UIKit
import XCTest

// アプリを host にした単体試験の入口。Info.plist の Keychain のサービス名が、
// この構成の Bundle ID と同じ（Base.xcconfig の決まり）ことを見る。
final class SmokeAppTests: XCTestCase {
    func testKeychainServiceFollowsBundleIdentifier() throws {
        let service = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "IkesuKeychainService") as? String)
        let bundleID = try XCTUnwrap(Bundle.main.bundleIdentifier)
        XCTAssertFalse(service.isEmpty)
        XCTAssertEqual(service, bundleID)
    }

    /// 端末は黒地なので、ほかの画面も、端末の設定に関係なく暗い配色で出す（設計 6.6）
    @MainActor func testAppIsAlwaysDark() {
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "UIUserInterfaceStyle") as? String, "Dark")
        XCTAssertEqual(UIWindow(frame: CGRect(x: 0, y: 0, width: 10, height: 10)).traitCollection.userInterfaceStyle, .dark)
    }
}
