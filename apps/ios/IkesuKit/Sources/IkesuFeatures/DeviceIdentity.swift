import Foundation
import CryptoKit
import IkesuProtocol

/// この端末の Noise の鍵の、取得の失敗（設計 7.4「鍵を読めない時」）。中身（鍵・文字列）は入れない
public enum DeviceIdentityError: Error, Equatable, Sendable {
    case unreadable   // 読み取りが投げた。項目があるかも分からないので、新しい鍵は作らない（上書きしない）
    case unwritable   // 新しい鍵を書けなかった。次の呼び出しで、もう一度作る
    case broken       // 項目はあるが、32 バイトでない。上書きせず、そのまま投げる
}

public struct DeviceIdentity {
    /// Keychain の項目の名前（Noise の静的な秘密鍵。設計 7.4 の表）
    static let noiseKeyName = "noise.private"
    private let secrets: any SecretStoring

    public init(secrets: any SecretStoring) { self.secrets = secrets }

    /// 無ければ作って書く。あれば、そのまま返す。読めなければ・壊れていれば・書けなければ投げる（新しい鍵で上書きしない）
    public func noisePrivateKey() throws -> Data {
        let stored: Data?
        do { stored = try secrets.read(Self.noiseKeyName) } catch { throw DeviceIdentityError.unreadable }
        if let key = stored {
            guard key.count == 32 else { throw DeviceIdentityError.broken }
            return key
        }
        let fresh = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        do { try secrets.write(Self.noiseKeyName, fresh) } catch { throw DeviceIdentityError.unwritable }
        return fresh
    }

    /// 秘密鍵から公開鍵を作る（作るのは、上の関数だけ。ここでは作らない）
    public func noisePublicKey() throws -> Data {
        let priv = try noisePrivateKey()
        do {
            return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: priv).publicKey.rawRepresentation
        } catch {
            throw DeviceIdentityError.broken
        }
    }

    /// PC の持ち主へ送る1行（ManualLink.deviceLine。name は Dependencies.deviceName）
    public func deviceLine(name: String, operateSPKI: Data) throws -> String {
        ManualLink.deviceLine(name: name, noisePublicKey: try noisePublicKey(), operateSPKI: operateSPKI)
    }

    /// この端末の Noise の公開鍵の指紋（RelayMath.fingerprint。設定に出す。PC が出す指紋と同じ計算）
    public func fingerprint() throws -> String {
        RelayMath.fingerprint(try noisePublicKey())
    }
}
