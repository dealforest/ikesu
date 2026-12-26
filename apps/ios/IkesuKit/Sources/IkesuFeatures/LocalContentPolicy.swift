import Foundation
/// HTML のビューアの守り（設計 7.2）。配る URL・応答の印・移動と応答の許し・止める規則の文は、ここだけに置く
public enum LocalContentPolicy {
    public static let entryURL = URL(string: "ikesu-local://local/index.html")!
    /// 配る URL は、この1つだけ（スキーム・ホストは大文字小文字を区別しない。問い合わせは無い）
    static func isEntry(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "ikesu-local" && url.host?.lowercased() == "local" && url.path == "/index.html" && url.query == nil
    }
    public static func status(for url: URL) -> Int { isEntry(url) ? 200 : 403 }   // 200 か 403
    /// 応答の印。Content-Type は、無いと mimeType が空になって allowsResponse が断る・charset が無いと日本語が文字化けする（K/HtmlViewer.kt:69-76）
    public static var responseHeaders: [String: String] {
        [
            "Content-Type": "text/html; charset=utf-8",
            "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; media-src data:; font-src data:; form-action 'none'; base-uri 'none'",
        ]
    }
    /// 移動を許すか。最初の読み込み（メインフレームの配る URL）だけ。リンク・フォーム・location・meta refresh は断る
    public static func allowsNavigation(to url: URL, isInitialLoad: Bool, isMainFrame: Bool) -> Bool {
        isInitialLoad && isMainFrame && isEntry(url)
    }
    /// 応答を許すか。最初の URL・メインフレーム・text/html だけ（一律に断ると、最初の HTML も表示されない）
    public static func allowsResponse(url: URL, isMainFrame: Bool, mimeType: String?) -> Bool {
        isMainFrame && isEntry(url) && mimeType?.lowercased() == "text/html"
    }
    /// 止める規則の JSON: 全部の読み込みを止める規則と、`ikesu-local:` で始まる URL について前の規則を無かったことにする規則の2つ（規則の文を置くのはここだけ）
    public static var blockRulesJSON: String {
        #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}},{"trigger":{"url-filter":"^ikesu-local:"},"action":{"type":"ignore-previous-rules"}}]"#
    }
}
