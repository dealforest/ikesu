import Foundation
public enum B64 {
    public static func urlEncode(_ data: Data) -> String {   // base64url、詰めなし
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func urlDecode(_ text: String) -> Data? {   // 詰めあり・なしの両方、`+` `/` は断る
        guard !text.contains("+"), !text.contains("/") else { return nil }
        var std = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rest = std.count % 4
        if rest != 0 && !std.hasSuffix("=") {
            std += String(repeating: "=", count: 4 - rest)
        }
        return Data(base64Encoded: std)
    }

    public static func isCanonicalURL(_ text: String) -> Bool {   // 復号して urlEncode し直すと元と同じ（詰めなし・余りのビットが 0）
        guard let data = urlDecode(text) else { return false }
        return urlEncode(data) == text
    }

    public static func urlDecode(_ text: String, count: Int) -> Data? {   // 長さが違えば nil
        guard let data = urlDecode(text), data.count == count else { return nil }
        return data
    }

    public static func stdEncode(_ data: Data) -> String {   // 標準、詰めあり
        data.base64EncodedString()
    }

    public static func stdDecode(_ text: String) -> Data? {
        Data(base64Encoded: text)
    }
}
