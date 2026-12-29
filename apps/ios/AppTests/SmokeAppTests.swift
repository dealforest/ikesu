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

    /// 配色は OS に従う（明るい設定の時は明るく、暗い時は暗く）。PC の画面の列と端末の暗さは、ほかの所で決める（ScreenColumnSchemeTests）
    @MainActor func testAppFollowsTheSystemAppearance() throws {
        XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "UIUserInterfaceStyle"), "UIUserInterfaceStyle を置かない（OS に従う）")
    }
}
