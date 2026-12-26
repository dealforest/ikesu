import Foundation
public struct RelayURLPolicy: Sendable {
    public var allowInsecureLoopback: Bool   // 既定 false。true を渡すのは App/TestHooks だけ（T31 の検査が、配布するソースに `allowInsecureLoopback: true` が無いことを見る）
    public init(allowInsecureLoopback: Bool = false) { self.allowInsecureLoopback = allowInsecureLoopback }
    public func accepts(_ url: String) -> Bool {   // wss でホストあり、userinfo・query・fragment なし、パスが空か "/"（devices.go:203-206）。 allowInsecureLoopback のときだけ ws://127.0.0.1・localhost・[::1] も可
        guard hasRelayShape(url), let c = URLComponents(string: url) else { return false }
        let path = c.percentEncodedPath
        return (path.isEmpty || path == "/") && c.percentEncodedFragment == nil
    }

    /// 行2（設計 6.7）の形の検査: wss（試験用に許した loopback の ws を含む）で、ホストがあり、
    /// 利用者の情報・問い合わせが無い。パスと fragment は見ない（それは `accepts` の行3）。
    func hasRelayShape(_ url: String) -> Bool {
        guard let c = URLComponents(string: url), let host = c.host, !host.isEmpty,
              c.user == nil, c.password == nil, c.percentEncodedQuery == nil else { return false }
        if c.scheme == "wss" { return true }
        return c.scheme == "ws" && allowInsecureLoopback && ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host)
    }
}

/// QR・接続情報・中継の URL を断った理由の文（設計 6.7 の表。画面は、この文をそのまま出す）。
enum RelayRejectText {
    static let relayShape = "中継の URL は wss:// で始まる必要があります"
    static let relayPolicy = "この中継の URL は使えません"
}

/// 16・32 バイトの base64url（詰めなし・正規の形）を確かめる。長さが違う・正規でないなら false。
func isCanonicalBytes(_ text: String, count: Int) -> Bool {
    B64.isCanonicalURL(text) && B64.urlDecode(text, count: count) != nil
}
