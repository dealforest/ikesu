#if IKESU_TEST_HOOKS && targetEnvironment(simulator)
import Foundation
import CryptoKit
import IkesuLink
import IkesuFeatures

/// 試験用の署名役。生体認証の条件が無い Secure Enclave の鍵で署名する。認証の結果は <IKESU_HOOK_DIR>/biometry のファイルで決める（設計 9.4）。
/// 署名を求められるたびに、<IKESU_HOOK_DIR>/biometry.log に1行足す。
struct HookSigner: OperateSigning {
    let keyData: Data?
    let directory: URL?   // 受け渡しのフォルダ（組み立て（Dependencies.swift）が TestHooks.directory を渡す）

    func sign(_ message: Data, reason: String) async throws -> Data {
        guard let keyData else { throw OperateSignError.unavailable(SecureEnclaveSigner.unreadableText) }
        guard let dir = directory else { throw OperateSignError.unavailable(SecureEnclaveSigner.unreadableText) }
        try HookSigner.appendLog(dir)
        let answer = try await HookSigner.waitForAnswer(dir)
        switch answer {
        case "approve":
            do {
                let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: keyData)
                return try key.signature(for: message).derRepresentation
            } catch {
                throw SecureEnclaveSigner.classify(error)
            }
        case "cancel":
            throw OperateSignError.cancelled
        default: // invalidated
            throw OperateSignError.keyInvalidated
        }
    }

    /// biometry の中身が approve・cancel・invalidated のどれかになるまで、100ms ごとに読み直す（待つ・無いは待つ）。Task が取り消されたら cancelled
    static func waitForAnswer(_ dir: URL) async throws -> String {
        let file = dir.appendingPathComponent("biometry")
        while true {
            let text = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "wait"
            switch text {
            case "approve", "cancel", "invalidated":
                return text
            default:
                do {
                    try await Task.sleep(for: .milliseconds(100))
                } catch {
                    throw OperateSignError.cancelled
                }
            }
        }
    }

    static func appendLog(_ dir: URL) throws {
        let file = dir.appendingPathComponent("biometry.log")
        let old = (try? Data(contentsOf: file)) ?? Data()
        try (old + Data("sign\n".utf8)).write(to: file, options: .atomic)
    }
}

/// 試験用の操作用の鍵。SecureEnclaveOperateKey と同じ置き方（1つの項目に、1つの値）。作る鍵だけが生体認証の条件を持たない
struct HookOperateKey: OperateKeyProviding {
    let secrets: any SecretStoring
    let directory: URL?

    init(secrets: any SecretStoring, directory: URL?) {
        self.secrets = secrets
        self.directory = directory
    }

    private var inner: SecureEnclaveOperateKey {
        SecureEnclaveOperateKey(secrets: secrets, makeRecord: { try HookOperateKey.makeRecord() })
    }

    var exists: Bool { inner.exists }
    func publicSPKI() throws -> Data { try inner.publicSPKI() }
    func existingSPKI() -> Data? { inner.existingSPKI() }
    func reset() throws { try inner.reset() }

    func signer() -> any OperateSigning {
        let stored = try? secrets.read(OperateRecord.itemName)
        let record = stored.flatMap { try? JSONDecoder().decode(OperateRecord.self, from: $0) }
        return HookSigner(keyData: record?.dataRepresentation, directory: directory)
    }

    /// 生体認証の条件が無い鍵（シミュレータで作れる。確かめた）
    static func makeRecord() throws -> OperateRecord {
        let key = try SecureEnclave.P256.Signing.PrivateKey()
        return OperateRecord(dataRepresentation: key.dataRepresentation, spki: key.publicKey.derRepresentation)
    }
}
#endif
