import Foundation
import CryptoKit
import LocalAuthentication
import Security
import IkesuLink
import IkesuFeatures

/// Keychain の1つの項目の中身（操作用の鍵）。鍵の本体と公開鍵を、1つの値にして1回で書く（片方だけある状態は起きない）。
/// HookOperateKey（試験用）も同じ形で置く。
struct OperateRecord: Codable {
    static let itemName = "operate.key"
    let dataRepresentation: Data   // Secure Enclave の鍵の包み（この端末の Secure Enclave でしか使えない）
    let spki: Data                 // 公開鍵（SPKI の DER）

    /// 項目の中身を読み解く。形が違う・鍵の本体が空・公開鍵が P-256 の SPKI でない時は nil（壊れた値を、PC に登録しない）。
    /// 本体と公開鍵が組になっているかは見ない: 1つの値として1回で書くので、片方だけ替わることは無い。本体から鍵を戻して比べると、顔・指紋の登録が変わって使えなくなった鍵まで「壊れている」になり、署名の時の作り直し（keyInvalidated）へ進めなくなる
    static func decode(_ data: Data) -> OperateRecord? {
        guard let record = try? JSONDecoder().decode(OperateRecord.self, from: data),
              !record.dataRepresentation.isEmpty,
              let key = try? P256.Signing.PublicKey(derRepresentation: record.spki),
              key.derRepresentation == record.spki else { return nil }
        return record
    }
}

/// 署名の役。鍵の本体（keyData）だけを持つ。nil = 鍵を読めなかった・無かった（認証を出さずに投げる）
struct SecureEnclaveSigner: OperateSigning {
    let keyData: Data?   // **Keychain の1つの項目を読み解いた値の中の、鍵の本体（dataRepresentation）だけ**（公開鍵と一緒にした値の全体ではない）。nil = 鍵を読めなかった・無かった。**sign は、認証を出さずに OperateSignError.unavailable を投げる**（設計 7.4 の表の下）

    /// 6.7節の「認証」の行の文（鍵を読めなかった時）
    static let unreadableText = "鍵を読めませんでした。もう一度「顔・指紋で開く」を押してください"

    func sign(_ message: Data, reason: String) async throws -> Data {
        guard let keyData else { throw OperateSignError.unavailable(Self.unreadableText) }
        // 署名のたびに新しい LAContext。作った直後に invalidate を予約する（鍵を戻せなくても・署名が失敗しても通る）
        let context = LAContext()
        defer { context.invalidate() }
        context.localizedReason = reason
        do {
            let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: keyData, authenticationContext: context)
            // signature(for:) が内部で SHA-256 を取るので、ここでは自分でハッシュしない
            return try key.signature(for: message).derRepresentation
        } catch {
            throw Self.classify(error)
        }
    }

    /// 見分け方（実機で確かめる項目。シミュレータでは生体認証つきの鍵が作れないので、ここまで来ない）:
    /// LAError の userCancel・appCancel・systemCancel → cancelled（利用者がやめた。何もしない）。
    /// Security の「項目が無い・鍵の参照が無効」（errSecItemNotFound・errSecInvalidKeyRef）→ keyInvalidated（鍵が無効。作り直す）。
    /// それ以外 → unavailable（6.7節の文）。
    static func classify(_ error: Error) -> OperateSignError {
        if let la = error as? LAError {
            switch la.code {
            case .userCancel, .appCancel, .systemCancel:
                return .cancelled
            default:
                return .unavailable(unreadableText)
            }
        }
        let ns = error as NSError
        if ns.domain == NSOSStatusErrorDomain, ns.code == Int(errSecItemNotFound) || ns.code == Int(errSecInvalidKeyRef) {
            return .keyInvalidated
        }
        return .unavailable(unreadableText)
    }
}

/// 操作用の鍵（Secure Enclave の P-256。生体認証つき）。Keychain の1つの項目に、OperateRecord を入れる（設計 7.4）
///
/// 読み取り（exists・publicSPKI・existingSPKI・signer）は、どれも項目を1回読む。
/// 読み取りが投げたら、作らず・書かずに投げる（読めないことを「鍵が無い」と扱わない）。
struct SecureEnclaveOperateKey: OperateKeyProviding {
    let secrets: any SecretStoring
    /// 鍵を作る所（本物は Secure Enclave。試験用の差し込み口だけが、別の作り方を渡す）
    let makeRecord: @Sendable () throws -> OperateRecord

    init(secrets: any SecretStoring, makeRecord: @escaping @Sendable () throws -> OperateRecord = { try SecureEnclaveOperateKey.secureEnclaveRecord() }) {
        self.secrets = secrets
        self.makeRecord = makeRecord
    }

    /// 無いと確かめた時だけ false。読み取りが投げたら true（「鍵が無い」として、認証の印を下ろさない）
    var exists: Bool {
        do {
            return try secrets.read(OperateRecord.itemName) != nil
        } catch {
            return true
        }
    }

    /// 鍵が無ければ作ってから返す。あれば読んで返す。読めなければ・壊れていれば投げる（作らず・書かない）
    func publicSPKI() throws -> Data {
        let stored: Data?
        do {
            stored = try secrets.read(OperateRecord.itemName)
        } catch {
            throw OperateKeyFailure.failed
        }
        guard let data = stored else {
            let record = try makeRecord()
            do {
                try secrets.write(OperateRecord.itemName, try JSONEncoder().encode(record))
            } catch {
                throw OperateKeyFailure.failed
            }
            return record.spki
        }
        guard let record = OperateRecord.decode(data) else {
            throw OperateKeyFailure.failed
        }
        return record.spki
    }

    /// 署名の役。読めなかった・無かったときは keyData が nil（sign が投げる。ここでは投げない）
    func signer() -> any OperateSigning {
        SecureEnclaveSigner(keyData: Self.readRecord(secrets)?.dataRepresentation)
    }

    /// 作らず・投げずに、今ある鍵の公開鍵を返す。無い・読めない・壊れている時は nil（登録の保存の直前の確認だけが使う）
    func existingSPKI() -> Data? {
        Self.readRecord(secrets)?.spki
    }

    /// 鍵を作り直す（古い鍵は、書き換えで消える）。作れなければ・書けなければ投げる（古い項目はそのまま）
    func reset() throws {
        let record = try makeRecord()
        do {
            try secrets.write(OperateRecord.itemName, try JSONEncoder().encode(record))
        } catch {
            throw OperateKeyFailure.failed
        }
    }

    /// 項目を1回読む。読めない・無い・読み解けない時は nil
    private static func readRecord(_ secrets: any SecretStoring) -> OperateRecord? {
        guard let data = try? secrets.read(OperateRecord.itemName) else { return nil }
        return OperateRecord.decode(data)
    }

    /// Secure Enclave の鍵を作る。SecAccessControlCreateWithFlags が nil を返したら作らずに失敗（6.7節）
    static func secureEnclaveRecord() throws -> OperateRecord {
        guard let access = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            [.privateKeyUsage, .biometryCurrentSet],
            nil) else {
            throw OperateKeyFailure.failed
        }
        let key: SecureEnclave.P256.Signing.PrivateKey
        do {
            key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
        } catch {
            throw creationFailure()
        }
        return OperateRecord(dataRepresentation: key.dataRepresentation, spki: key.publicKey.derRepresentation)
    }

    /// 作れなかった理由（(A8・C5)）: 生体認証が登録されていないなら notEnrolled、ほかは failed
    private static func creationFailure() -> OperateKeyFailure {
        let context = LAContext()
        defer { context.invalidate() }
        var error: NSError?
        if !context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error),
           let la = error as? LAError, la.code == .biometryNotEnrolled {
            return .notEnrolled
        }
        return .failed
    }
}
