import SwiftUI
import UIKit
import XCTest
@testable import Ikesu

// アプリを host にした単体試験の入口。Info.plist の Keychain のサービス名が、
// この構成の Bundle ID と同じ（Base.xcconfig の決まり）ことを見る。
final class SmokeAppTests: XCTestCase {
    func testKeychainServiceFollowsBundleIdentifier() throws {
        let service = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "IkesuKeychainService") as? String)
        let bundleID = try XCTUnwrap(Bundle.main.bundleIdentifier)
        XCTAssertFalse(service.isEmpty)
        XCTAssertEqual(service, bundleID)
    }

    /// 窓は OS の見え方に従い（上書きを置かない）、窓の根だけが暗い（DarkChrome）
    @MainActor func testWindowFollowsTheSystemAndTheRootIsDark() async throws {
        let window = try mountForTest(Color.clear.frame(width: 300, height: 300).background(DarkChrome()))
        defer { window.isHidden = true }
        XCTAssertEqual(window.overrideUserInterfaceStyle, .unspecified, "窓の上書きを置かない（OS に従う）")
        let dark = await settle { window.rootViewController?.overrideUserInterfaceStyle == .dark }
        XCTAssertTrue(dark, "窓の根は暗い（取り付けは、配置の後に済む）")
    }

    /// 配色は OS に従う（明るい設定の時は明るく、暗い時は暗く）。PC の画面の列と端末の暗さは、ほかの所で決める（ScreenColumnSchemeTests）
    @MainActor func testAppFollowsTheSystemAppearance() throws {
        XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "UIUserInterfaceStyle"), "UIUserInterfaceStyle を置かない（OS に従う）")
    }
}
