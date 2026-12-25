import XCTest

// 本物の相手（中継・bridge）を使う試験の置き場。E1 だけが流し、環境変数 IKESU_E2E_DIR を渡す。
// 無い時は、飛ばさずに失敗にする（設計 9.3）。A1 は IkesuE2ETests を流さない。
final class E2EPlaceholderTests: XCTestCase {
    func testE2EDirectoryIsProvided() {
        guard ProcessInfo.processInfo.environment["IKESU_E2E_DIR"] != nil else {
            XCTFail("IKESU_E2E_DIR が無い（E1 の段取りで渡す。このターゲットは E1 だけが流す）")
            return
        }
    }
}
