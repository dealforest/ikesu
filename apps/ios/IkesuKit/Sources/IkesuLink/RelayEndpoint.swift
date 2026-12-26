import Foundation
import IkesuProtocol
/// 中継の URL の組み立て（純粋な関数。K/RelayLink.kt:188-189 と同じ）。URL にできなければ nil
public enum RelayEndpoint {
    /// relay の末尾の "/" を全部除いたものに /v1/app/<room>/<device> を付ける
    public static func appURL(machine: Machine) -> URL? {
        build(relay: machine.relay, path: ["v1", "app", machine.room, machine.device])
    }
    /// relay の末尾の "/" を全部除いたものに /v1/pair/<room>/<pairing>/<exp> を付ける（exp は10進）
    public static func pairURL(code: PairingCode) -> URL? {
        build(relay: code.relay, path: ["v1", "pair", code.room, code.pairing, String(code.exp)])
    }

    /// 基底が空・空白入り、部品が空や区切りの文字を含むときは nil（中継は、この2つの形のパスしか受けない）
    private static func build(relay: String, path: [String]) -> URL? {
        var base = Substring(relay)
        while base.hasSuffix("/") { base = base.dropLast() }
        guard !base.isEmpty, !base.contains(where: { $0.isWhitespace }) else { return nil }
        for part in path.dropFirst(2) {
            guard !part.isEmpty, !part.contains(where: { "/?#".contains($0) || $0.isWhitespace }) else { return nil }
        }
        guard let url = URL(string: String(base) + "/" + path.joined(separator: "/")),
              url.host?.isEmpty == false else { return nil }
        return url
    }
}
