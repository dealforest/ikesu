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
}
