import Foundation
import CryptoKit

// operateMessage の決まりに違反したときの理由
enum RelayMathError: Error, Equatable {
    case hashCount(Int)
    case hashSize(Int)
}

public enum RelayMath {
    public static func hmacSHA256(key: Data, _ parts: Data...) -> Data {
        var mac = HMAC<SHA256>(key: SymmetricKey(data: key))
        for part in parts { mac.update(data: part) }
        return Data(mac.finalize())
    }

    public static func sas(secret: Data, hash: Data) -> String {   // 6桁、頭を 0 で埋める
        let mac = hmacSHA256(key: secret, Data("sas".utf8), hash)
        // 先頭4バイトを符号なしのビッグエンディアンで読む
        let n = mac.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return String(format: "%06u", n % 1_000_000)
    }

    public static func pairProof(secret: Data, hash: Data) -> Data {   // HMAC(secret, "pair" ‖ hash)
        hmacSHA256(key: secret, Data("pair".utf8), hash)
    }

    public static func fingerprint(_ publicKey: Data) -> String {   // SHA-256 の先頭8バイト。"ab:cd:…" 小文字
        SHA256.hash(data: publicKey).prefix(8).map { String(format: "%02x", UInt32($0)) }.joined(separator: ":")
    }

    public static func operateMessage(hashes: [Data]) throws -> Data {   // "ikesu-operate/1" ‖ 個数1バイト ‖ hashes。0個・9個以上・64バイトでない hash は throw
        guard (1...8).contains(hashes.count) else { throw RelayMathError.hashCount(hashes.count) }
        if let bad = hashes.first(where: { $0.count != 64 }) { throw RelayMathError.hashSize(bad.count) }
        var out = Data("ikesu-operate/1".utf8)
        out.append(UInt8(hashes.count))
        for hash in hashes { out.append(hash) }
        return out
    }
}
