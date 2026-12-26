import Foundation
import CryptoKit

/// 握手と枠の失敗の理由（呼ぶ側は、理由で接続を閉じるか決める）
public enum NoiseError: Error, Equatable { case badHandshake, decryptFailed, tooLarge, plainTooLarge, badChunk, tooManyPartials, badJSON, notReady, exhausted }

/// Noise_IK_25519_ChaChaPoly_BLAKE2b のアプリ側（initiator）と、握手の後の暗号・枠（PROTOCOL.md 3章、DESIGN 8.3）
public struct NoiseSession: Sendable {
    /// 1通の平文の上限（先頭の 0x00 または分割の頭を含む）
    public static let maxPlain = 60_000
    /// 1つの JSON の本体の上限（分割して組み立てたあとの合計）
    public static let maxMessage = 128 * 1024 * 1024
    /// WebSocket の1通の上限（枠の層の上限とは別の決まり）
    public static let maxFrame = 65_535

    private static let protocolName = Array("Noise_IK_25519_ChaChaPoly_BLAKE2b".utf8)
    private static let prologueTag = Array("ikesu-mobile/1".utf8)
    /// 分割の片1つの本体（満杯の片の大きさ）
    private static let chunkBody = maxPlain - 6
    /// 同時に組み立てる分割の ID の数
    private static let maxPartials = 4
    /// 送った通の数がこの値に届く前に、閉じてつなぎ直す（PROTOCOL 3章）
    private static let rekeyLimit: UInt64 = 1 << 31

    private enum Stage: Sendable { case fresh, firstSent, ready }

    private var stage: Stage
    private let staticPrivate: Data       // アプリの静的な秘密鍵（32）
    private let ephemeralPrivate: Data    // 1通目で使う一時の秘密鍵（32）
    private let bridgePublic: Data        // bridge の静的な公開鍵（32）
    private let localPub: Data            // アプリの静的な公開鍵（32）
    private var ck: [UInt8]               // chaining key
    private var h: [UInt8]                // 握手のハッシュ
    private var handshakeKey: SymmetricKey?   // 握手の中の暗号の鍵
    private var handshakeNonce: UInt64 = 0
    private var sendKey: SymmetricKey?    // 握手の後、送る向きの鍵（k1 の先頭 32）
    private var receiveKey: SymmetricKey? // 握手の後、受ける向きの鍵（k2 の先頭 32）
    private var nextChunkID: UInt32 = 1   // 分割の ID。1から増える
    private var partials: [UInt32: [UInt8]] = [:]   // 組み立て中の分割（ID ごとの本体）
    private var pendingBytes = 0          // 組み立て中の本体の合計（頭は数えない）

    /// アプリの静的な公開鍵（32バイト）
    public var localPublicKey: Data { localPub }
    /// 握手のハッシュ（64バイト）。握手が済んだときだけ値がある
    public private(set) var handshakeHash: Data?
    /// 送った通の数（暗号に成功したときだけ増える）
    public private(set) var sentCount: UInt64
    /// 受けた通の数（復号に成功したときだけ増える）
    public private(set) var receivedCount: UInt64

    /// 初期化。room は 32 バイト、鍵は 32 バイト。ephemeralPrivateKey は試験用（省けば乱数で作る）
    public init(room: Data, bridgePublicKey: Data, staticPrivateKey: Data, ephemeralPrivateKey: Data? = nil) throws {
        guard room.count == 32 else { throw NoiseError.badHandshake }
        let localPublic = try Self.agreementKey(staticPrivateKey).publicKey.rawRepresentation
        let ephemeral = ephemeralPrivateKey ?? Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        _ = try Self.agreementKey(ephemeral)
        _ = try Self.publicKey(bridgePublicKey)

        let initial = NoiseSession.protocolName + [UInt8](repeating: 0, count: 64 - NoiseSession.protocolName.count)
        let afterPrologue = Blake2b.hash(initial, NoiseSession.prologueTag + [UInt8](room))
        let afterBridge = Blake2b.hash(afterPrologue, [UInt8](bridgePublicKey))

        self.staticPrivate = staticPrivateKey
        self.ephemeralPrivate = ephemeral
        self.bridgePublic = bridgePublicKey
        self.localPub = localPublic
        self.ck = initial
        self.h = afterBridge
        self.stage = .fresh
        self.sentCount = 0
        self.receivedCount = 0
        self.handshakeHash = nil
    }

    /// 試験用（internal）。握手が済んだ状態で始まる。testSend・testReceive は、送る向き・受ける向きの 32 バイトの鍵。
    /// 握手の材料は無い（first・finish は使えない）。sentStart は、送った通の数の初めの値（上限の試験に使う）
    init(testSend: Data, testReceive: Data, handshakeHash: Data, sentStart: UInt64 = 0) {
        self.staticPrivate = Data()
        self.ephemeralPrivate = Data()
        self.bridgePublic = Data()
        self.localPub = Data()
        self.ck = []
        self.h = []
        self.stage = .ready
        self.sendKey = SymmetricKey(data: testSend)
        self.receiveKey = SymmetricKey(data: testReceive)
        self.sentCount = sentStart
        self.receivedCount = 0
        self.handshakeHash = handshakeHash
    }

    /// 1通目（96 バイト）: 一時の公開鍵 ‖ 静的な公開鍵の暗号 ‖ 空の本体の暗号
    public mutating func first() throws -> Data {
        guard stage == .fresh else { throw NoiseError.badHandshake }
        let ePub = [UInt8](try Self.agreementKey(ephemeralPrivate).publicKey.rawRepresentation)
        mixHash(ePub)
        mixKey(try Self.dh(ephemeralPrivate, [UInt8](bridgePublic)))
        let encS = try encryptAndHash([UInt8](localPub))
        mixKey(try Self.dh(staticPrivate, [UInt8](bridgePublic)))
        let payload = try encryptAndHash([])
        stage = .firstSent
        return Data(ePub + encS + payload)
    }

    /// 2通目（48 バイト）を受けて、握手を終える。48 バイトでなければ、またはタグが合わなければ badHandshake
    public mutating func finish(_ reply: Data) throws {
        guard stage == .firstSent, reply.count == 48 else { throw NoiseError.badHandshake }
        let bytes = [UInt8](reply)
        let re = Array(bytes[0..<32])
        mixHash(re)
        mixKey(try Self.dh(ephemeralPrivate, re))
        mixKey(try Self.dh(staticPrivate, re))
        let payload: [UInt8]
        do {
            payload = try decryptAndHash(Array(bytes[32..<48]))
        } catch {
            throw NoiseError.badHandshake
        }
        guard payload.isEmpty else { throw NoiseError.badHandshake }
        let (k1, k2) = Self.hkdf(ck, [])
        sendKey = SymmetricKey(data: k1.prefix(32))
        receiveKey = SymmetricKey(data: k2.prefix(32))
        handshakeHash = Data(h)
        handshakeKey = nil
        stage = .ready
    }

    // 暗号の層（1通を暗号にする・戻す。平文の中身を見ない）。Go の相手の /echo はこの層だけを使う
    /// 1通を暗号にする（カウンタを進める）
    mutating func encrypt(_ plain: Data) throws -> Data {
        guard let key = sendKey else { throw NoiseError.notReady }
        guard sentCount + 1 < Self.rekeyLimit else { throw NoiseError.exhausted }
        let box = try ChaChaPoly.seal(plain, using: key, nonce: Self.nonce(sentCount))
        sentCount += 1
        return Data(box.ciphertext + box.tag)
    }

    /// 1通を戻す（カウンタを進める）。タグが合わなければ decryptFailed（カウンタは進めない）
    mutating func decrypt(_ frame: Data) throws -> Data {
        guard let key = receiveKey else { throw NoiseError.notReady }
        guard frame.count >= 16 else { throw NoiseError.decryptFailed }
        do {
            let box = try ChaChaPoly.SealedBox(
                nonce: Self.nonce(receivedCount),
                ciphertext: Data(frame.dropLast(16)),
                tag: Data(frame.suffix(16)))
            let plain = try ChaChaPoly.open(box, using: key)
            receivedCount += 1
            return plain
        } catch {
            throw NoiseError.decryptFailed
        }
    }

    /// JSON の本体を送る通の列にする（枠の層が先頭の 0x00 や分割の頭を付ける）。1通または分割した複数通
    public mutating func seal(json body: Data) throws -> [Data] {
        guard sendKey != nil else { throw NoiseError.notReady }
        guard body.count <= NoiseSession.maxMessage else { throw NoiseError.tooLarge }
        if body.count <= NoiseSession.maxPlain - 1 {
            return [try encrypt(Data([0x00]) + body)]
        }
        let bytes = [UInt8](body)
        let parts = (bytes.count + NoiseSession.chunkBody - 1) / NoiseSession.chunkBody
        guard sentCount + UInt64(parts) < NoiseSession.rekeyLimit else { throw NoiseError.exhausted }
        let id = nextChunkID
        nextChunkID &+= 1
        var frames: [Data] = []
        var start = 0
        while start < bytes.count {
            let end = min(bytes.count, start + NoiseSession.chunkBody)
            var plain: [UInt8] = [0x01, UInt8(id >> 24), UInt8((id >> 16) & 0xff), UInt8((id >> 8) & 0xff), UInt8(id & 0xff)]
            plain.append(end == bytes.count ? 1 : 0)
            plain += bytes[start..<end]
            frames.append(try encrypt(Data(plain)))
            start = end
        }
        return frames
    }

    /// 受けた1通を読む。組み上がったら JSON の本体を返す。分割の途中なら nil
    public mutating func open(_ frame: Data) throws -> Data? {
        try open(frame, maxAssembled: NoiseSession.maxMessage)
    }

    /// 試験用（internal）。組み立て中の本体の合計の上限を指定できる（既定は maxMessage）。結果は open(_:) と同じ
    mutating func open(_ frame: Data, maxAssembled: Int) throws -> Data? {
        guard let body = try openBody(frame, maxAssembled: maxAssembled) else { return nil }
        _ = try Self.jsonValue(body)
        return body
    }

    /// 受けた1通を読み、組み上がった JSON のオブジェクトを返す。JSON の解析は1回だけ（RelayLink の受信の道）。分割の途中なら nil
    package mutating func openValue(_ frame: Data) throws -> JSONValue? {
        guard let body = try openBody(frame, maxAssembled: NoiseSession.maxMessage) else { return nil }
        return try Self.jsonValue(body)
    }

    /// 暗号を戻し、枠の頭を読んで、組み上がった本体（まだ JSON として確かめていない）を返す。分割の途中なら nil
    private mutating func openBody(_ frame: Data, maxAssembled: Int) throws -> Data? {
        let plain = [UInt8](try decrypt(frame))
        guard plain.count <= NoiseSession.maxPlain else { throw NoiseError.plainTooLarge }
        guard let head = plain.first else { throw NoiseError.badChunk }
        switch head {
        case 0x00:
            return Data(plain.dropFirst())
        case 0x01:
            guard plain.count >= 6 else { throw NoiseError.badChunk }
            let id = UInt32(plain[1]) << 24 | UInt32(plain[2]) << 16 | UInt32(plain[3]) << 8 | UInt32(plain[4])
            let last = plain[5]
            guard last <= 1 else { throw NoiseError.badChunk }
            let payload = Array(plain[6...])
            guard last == 1 || payload.count == NoiseSession.chunkBody else { throw NoiseError.badChunk }
            if partials[id] == nil {
                guard partials.count < NoiseSession.maxPartials else { throw NoiseError.tooManyPartials }
            }
            let total = pendingBytes + payload.count
            guard total <= maxAssembled else { throw NoiseError.tooLarge }
            partials[id, default: []] += payload
            pendingBytes = total
            if last == 0 { return nil }
            let body = partials.removeValue(forKey: id) ?? []
            pendingBytes -= body.count
            return Data(body)
        default:
            throw NoiseError.badChunk
        }
    }

    // MARK: - 握手の部品

    private mutating func mixHash(_ d: [UInt8]) {
        h = Blake2b.hash(h, d)
    }

    private mutating func mixKey(_ ikm: [UInt8]) {
        let (next, out2) = Self.hkdf(ck, ikm)
        ck = next
        handshakeKey = SymmetricKey(data: out2.prefix(32))
        handshakeNonce = 0
    }

    private mutating func encryptAndHash(_ plain: [UInt8]) throws -> [UInt8] {
        guard let key = handshakeKey else {
            mixHash(plain)
            return plain
        }
        let box = try ChaChaPoly.seal(plain, using: key, nonce: Self.nonce(handshakeNonce), authenticating: h)
        handshakeNonce += 1
        let ct = [UInt8](box.ciphertext + box.tag)
        mixHash(ct)
        return ct
    }

    private mutating func decryptAndHash(_ c: [UInt8]) throws -> [UInt8] {
        guard let key = handshakeKey else {
            mixHash(c)
            return c
        }
        let box = try ChaChaPoly.SealedBox(
            nonce: Self.nonce(handshakeNonce),
            ciphertext: Data(c.dropLast(16)),
            tag: Data(c.suffix(16)))
        let plain = try ChaChaPoly.open(box, using: key, authenticating: h)
        handshakeNonce += 1
        mixHash(c)
        return [UInt8](plain)
    }

    /// HKDF（HMAC-BLAKE2b）。2つの出力を返す（新しい ck と、鍵の材料）
    private static func hkdf(_ ck: [UInt8], _ ikm: [UInt8]) -> ([UInt8], [UInt8]) {
        let t = Blake2b.hmac(key: ck, ikm)
        let o1 = Blake2b.hmac(key: t, [1])
        let o2 = Blake2b.hmac(key: t, o1, [2])
        return (o1, o2)
    }

    /// 12 バイトの nonce = 0 を4つ ‖ カウンタのリトルエンディアン
    private static func nonce(_ n: UInt64) throws -> ChaChaPoly.Nonce {
        var b = [UInt8](repeating: 0, count: 12)
        for i in 0..<8 { b[4 + i] = UInt8(truncatingIfNeeded: n >> (8 * UInt64(i))) }
        return try ChaChaPoly.Nonce(data: b)
    }

    private static func agreementKey(_ raw: Data) throws -> Curve25519.KeyAgreement.PrivateKey {
        do {
            return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
        } catch {
            throw NoiseError.badHandshake
        }
    }

    private static func publicKey(_ raw: Data) throws -> Curve25519.KeyAgreement.PublicKey {
        do {
            return try Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw)
        } catch {
            throw NoiseError.badHandshake
        }
    }

    private static func dh(_ priv: Data, _ pub: [UInt8]) throws -> [UInt8] {
        do {
            let sk = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: priv)
            let pk = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(pub))
            return try sk.sharedSecretFromKeyAgreement(with: pk).withUnsafeBytes { Array($0) }
        } catch {
            throw NoiseError.badHandshake
        }
    }

    /// 組み上がった本体が、正しい UTF-8 の JSON のオブジェクトであること。解析は1回だけ（値を返す）
    private static func jsonValue(_ body: Data) throws -> JSONValue {
        guard String(data: body, encoding: .utf8) != nil else { throw NoiseError.badJSON }
        guard let value = try? JSONValue(parsing: body), case .object = value else { throw NoiseError.badJSON }
        return value
    }
}
