import Foundation
import Security
import IkesuFeatures

/// Keychain の読み書きが失敗したときの理由（OSStatus をそのまま持つ。値の中身は持たない）
struct KeychainError: Error, Equatable {
    let status: OSStatus
}

/// Keychain の呼び出しの口。本物は Security の関数（既定）。試験だけが、失敗を起こす物に替える
struct KeychainOps: Sendable {
    typealias Copy = @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    typealias Update = @Sendable (CFDictionary, CFDictionary) -> OSStatus
    typealias Add = @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    typealias Delete = @Sendable (CFDictionary) -> OSStatus
    let copy: Copy
    let update: Update
    let add: Add
    let delete: Delete
    static let live = KeychainOps(
        copy: { SecItemCopyMatching($0, $1) },
        update: { SecItemUpdate($0, $1) },
        add: { SecItemAdd($0, $1) },
        delete: { SecItemDelete($0) })
}

struct KeychainStore: SecretStoring {
    let service: String
    let ops: KeychainOps
    init(service: String, ops: KeychainOps = .live) {
        self.service = service
        self.ops = ops
    }

    private func baseQuery(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key,
         kSecAttrSynchronizable as String: kCFBooleanFalse as Any]
    }

    // 無いときは nil、ほかの失敗は投げる（errSecItemNotFound と読み取りの失敗を混ぜない）
    func read(_ key: String) throws -> Data? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = ops.copy(query as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else {
            throw KeychainError(status: status)
        }
        return data
    }

    // 作るときも、あるときも、この端末だけ・初回の解錠の後から使える・同期しない
    func write(_ key: String, _ value: Data) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: value,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = ops.update(baseQuery(key) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = baseQuery(key)
            for (k, v) in attributes { add[k] = v }
            status = ops.add(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    // 項目が無い時（errSecItemNotFound）は成功（SecretStoring のコメント）
    func delete(_ key: String) throws {
        let status = ops.delete(baseQuery(key) as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound { return }
        throw KeychainError(status: status)
    }
}
