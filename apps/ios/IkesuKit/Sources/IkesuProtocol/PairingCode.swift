import Foundation
/// QR・接続情報を断った理由。message を、そのまま画面に出す（設計 6.7「QR・接続情報を断った理由」の表）
public struct ParseRejection: Error, Equatable, Sendable { public let message: String; public init(_ message: String) { self.message = message } }
public struct PairingCode: Equatable, Sendable {
    public let relay, room, bridge, pairing, secret, tag, name: String
    public let exp: Int64
    public init(relay: String, room: String, bridge: String, pairing: String, secret: String, tag: String, name: String, exp: Int64) {   // 試験と `ManualLink` が値を作る
        self.relay = relay
        self.room = room
        self.bridge = bridge
        self.pairing = pairing
        self.secret = secret
        self.tag = tag
        self.name = name
        self.exp = exp
    }

    /// 断ったら、理由の文を持つ ParseRejection を投げる（文は K/Machines.kt:40-47 と同じ。iOS で足した条件の文は設計 6.7 の表）
    /// 上の行から順に調べ、最初に当たった行の文を投げる。
    public static func parse(_ text: String, now: Date, policy: RelayURLPolicy) throws -> PairingCode {
        // 行1: JSON でない・要る項目が無い（型が違うものを含む）・v が 1 でない
        let json = (try? JSONValue(parsing: Data(text.utf8))) ?? .null
        guard json.int("v") == 1,
              let relay = json["relay"]?.stringValue, let room = json["room"]?.stringValue,
              let bridge = json["bridge"]?.stringValue, let pairing = json["pairing"]?.stringValue,
              let secret = json["secret"]?.stringValue, let tag = json["tag"]?.stringValue,
              let name = json["name"]?.stringValue, let exp = json["exp"]?.intValue else {
            throw ParseRejection("この QR は ikesu のペアリング用ではありません")
        }
        // 行2・3: 中継の URL（形、そして決まり）
        guard policy.hasRelayShape(relay) else { throw ParseRejection(RelayRejectText.relayShape) }
        guard policy.accepts(relay) else { throw ParseRejection(RelayRejectText.relayPolicy) }
        // 行4: 長さと正規の形
        guard isCanonicalBytes(room, count: 32), isCanonicalBytes(bridge, count: 32),
              isCanonicalBytes(pairing, count: 16), isCanonicalBytes(secret, count: 32) else {
            throw ParseRejection("QR の中身の長さが合いません")
        }
        // 行5: tag
        guard Hex.isLower64(tag) else { throw ParseRejection("QR のタグが不正です") }
        // 行6: 期限（exp が今の秒以下なら断る）
        let nowSeconds = Int64(now.timeIntervalSince1970.rounded(.down))
        guard exp > nowSeconds else {
            throw ParseRejection("この QR は期限が切れています。PC でもう一度出してください")
        }
        return PairingCode(relay: relay, room: room, bridge: bridge, pairing: pairing, secret: secret,
                           tag: tag, name: name, exp: exp)
    }
}
