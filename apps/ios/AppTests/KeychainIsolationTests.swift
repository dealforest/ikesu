import XCTest
@testable import Ikesu
import IkesuFeatures

/// 保存する場所を分ける（設計 9.4）。UITest 構成（Bundle ID が .uitest）は書いて、すぐ読めること。
/// ふつうの構成（Debug）は、同じサービス名・同じ鍵の名前を読んで「項目が無い」（nil）であること。
/// 1回目（UITest）と2回目（Debug）は、条件つきコンパイルで、それぞれ片方の試験しか無い（一覧も別）。
/// アプリが分かれていることの証明なので、項目を消さない（書いた印は、UITest 構成のアプリの中にだけ残る）。
final class KeychainIsolationTests: XCTestCase {
    private let service = "ikesu.isolation-check"
    private let key = "marker"

#if IKESU_TEST_HOOKS
    func testWriteMarker() throws {
        let bundle = Bundle.main.bundleIdentifier ?? ""
        XCTAssertTrue(bundle.hasSuffix(".uitest"), "UITest 構成の Bundle ID が .uitest で終わらない: \(bundle)")
        let store = KeychainStore(service: service)
        let value = Data("isolation-check".utf8)
        try store.write(key, value)
        XCTAssertEqual(try store.read(key), value, "書いた印が、すぐ読めない")
    }
#else
    func testMarkerNotReadable() throws {
        let bundle = Bundle.main.bundleIdentifier ?? ""
        XCTAssertFalse(bundle.hasSuffix(".uitest"), "ふつうの構成の Bundle ID が .uitest で終わっている: \(bundle)")
        let store = KeychainStore(service: service)
        // read は、項目が無い（errSecItemNotFound）だけを nil で返す。ほかのエラーは投げて、この試験は落ちる
        XCTAssertNil(try store.read(key), "UITest 構成の印が読めた（アプリが分かれていない）")
    }
#endif
}
