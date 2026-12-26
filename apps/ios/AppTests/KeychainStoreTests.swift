import XCTest
import Security
@testable import Ikesu
import IkesuFeatures

/// 本物の Keychain で試す（試験用の項目は、サービス名を試験ごとに変えて、終わりに自分の項目だけを消す）
final class KeychainStoreTests: XCTestCase {
    private var service = ""
    private var store: KeychainStore!

    override func setUp() {
        super.setUp()
        service = "ikesu.test.\(UUID().uuidString)"
        store = KeychainStore(service: service)
    }

    override func tearDown() {
        try? store.delete("試験の鍵")
        try? store.delete("書き直し")
        super.tearDown()
    }

    func testWriteReadAndDelete() throws {
        let value = Data([1, 2, 3, 4])
        try store.write("試験の鍵", value)
        XCTAssertEqual(try store.read("試験の鍵"), value)
        try store.delete("試験の鍵")
        XCTAssertNil(try store.read("試験の鍵"))
    }

    func testWriteOverwritesTheSameItem() throws {
        try store.write("書き直し", Data([1]))
        try store.write("書き直し", Data([2, 2]))
        XCTAssertEqual(try store.read("書き直し"), Data([2, 2]))
    }

    func testMissingItemReadsAsNil() throws {
        XCTAssertNil(try store.read("無い項目"))
    }

    /// 項目が無い時の削除は成功（投げない）。2回目も同じ
    func testDeleteOfMissingItemDoesNotThrow() throws {
        XCTAssertNoThrow(try store.delete("無い項目"))
        XCTAssertNoThrow(try store.delete("無い項目"))
    }

    /// 属性: この端末だけ・初回の解錠の後から・同期しない
    func testAttributesAreThisDeviceOnlyAndNotSynchronizable() throws {
        try store.write("試験の鍵", Data([9]))
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "試験の鍵",
            kSecReturnAttributes as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &out), errSecSuccess)
        let attrs = try XCTUnwrap(out as? [String: Any])
        XCTAssertEqual(attrs[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual(attrs[kSecAttrSynchronizable as String] as? Bool, false)
    }

    /// 読み取りの失敗（項目が無い以外）は投げる。nil（無い）にしない
    func testReadFailureThrowsAndIsNotReportedAsMissing() {
        let failing = KeychainStore(service: service, ops: KeychainOps(
            copy: { _, _ in errSecInteractionNotAllowed },
            update: { _, _ in errSecSuccess },
            add: { _, _ in errSecSuccess },
            delete: { _ in errSecSuccess }))
        XCTAssertThrowsError(try failing.read("試験の鍵")) { error in
            XCTAssertEqual(error as? KeychainError, KeychainError(status: errSecInteractionNotAllowed))
        }
    }

    /// 書き込みの失敗は投げる（成功に見せない）。項目の無い時に追加も失敗すれば、投げる
    func testWriteFailureThrows() {
        let failing = KeychainStore(service: service, ops: KeychainOps(
            copy: { _, _ in errSecItemNotFound },
            update: { _, _ in errSecItemNotFound },
            add: { _, _ in errSecDecode },
            delete: { _ in errSecSuccess }))
        XCTAssertThrowsError(try failing.write("試験の鍵", Data([1])))
    }

    /// 削除の失敗（項目が無い以外）は投げる
    func testDeleteFailureThrows() {
        let failing = KeychainStore(service: service, ops: KeychainOps(
            copy: { _, _ in errSecSuccess },
            update: { _, _ in errSecSuccess },
            add: { _, _ in errSecSuccess },
            delete: { _ in errSecInteractionNotAllowed }))
        XCTAssertThrowsError(try failing.delete("試験の鍵"))
    }
}
