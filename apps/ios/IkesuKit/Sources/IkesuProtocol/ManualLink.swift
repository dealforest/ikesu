import Foundation
public enum ManualLink {
    /// kind == "ikesu-link"。id は渡された UUID。断ったら ParseRejection（文は K/Machines.kt:57-63 と同じ）。前後の空白・改行は除いてから読む
    public static func parse(_ text: String, policy: RelayURLPolicy, newId: String) throws -> Machine {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // 行1: JSON でない・要る項目が無い（型が違うものを含む）・v が 1 でない・kind が ikesu-link でない
        let json = (try? JSONValue(parsing: Data(trimmed.utf8))) ?? .null
        guard json.int("v") == 1, json["kind"]?.stringValue == "ikesu-link",
              let relay = json["relay"]?.stringValue, let room = json["room"]?.stringValue,
              let bridge = json["bridge"]?.stringValue, let device = json["device"]?.stringValue,
              let tag = json["tag"]?.stringValue, let name = json["name"]?.stringValue else {
            throw ParseRejection("ikesu の接続情報ではありません")
        }
        // 行2・3: 中継の URL（形、そして決まり）
        guard policy.hasRelayShape(relay) else { throw ParseRejection(RelayRejectText.relayShape) }
        guard policy.accepts(relay) else { throw ParseRejection(RelayRejectText.relayPolicy) }
        // 行4: 長さと正規の形
        guard isCanonicalBytes(room, count: 32), isCanonicalBytes(bridge, count: 32),
              isCanonicalBytes(device, count: 16) else {
            throw ParseRejection("接続情報の中身の長さが合いません")
        }
        // 行5: tag
        guard Hex.isLower64(tag) else { throw ParseRejection("接続情報のタグが不正です") }
        return Machine(id: newId, name: name, relay: relay, room: room, bridge: bridge, device: device, tag: tag,
                       permissions: ["notify", "answer", "screen", "input"])
    }

    /// 登録する公開鍵を、PC の持ち主へ送る1行にする（JSON。キーは並べ替える）。
    /// name は呼ぶ側が渡す（T19 の `Dependencies.deviceName`）。ここでは受けた文字をそのまま入れる。
    public static func deviceLine(name: String, noisePublicKey: Data, operateSPKI: Data) -> String {   // {"v":1,"kind":"ikesu-device","name":…,"noise":b64url,"operate":b64url}。name は「<機種の種類> (<機種の識別子>)」（例 iPhone (iPhone18,1)。Dependencies.deviceName）
        let value = JSONValue.object([
            "v": .int(1),
            "kind": .string("ikesu-device"),
            "name": .string(name),
            "noise": .string(B64.urlEncode(noisePublicKey)),
            "operate": .string(B64.urlEncode(operateSPKI)),
        ])
        return String(decoding: value.serialized(), as: UTF8.self)
    }
}
