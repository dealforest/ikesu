import Foundation
/// HTML のビューアの守り（設計 7.2）。配る URL・応答の印・移動と応答の許し・止める規則の文は、ここだけに置く
public enum LocalContentPolicy {
    public static let entryURL = URL(string: "ikesu-local://local/index.html")!
    /// 配る URL は、この1つだけ（文字の並びが同じ物だけ。利用者名・ポート・問い合わせ・断片が付いた物は、別の URL）
    static func isEntry(_ url: URL) -> Bool { url.absoluteString.utf16.elementsEqual(entryURL.absoluteString.utf16) }
    /// 同じページの中の移動（目次の `#…`）。配る URL に断片だけを足した物。読み込みは起きない
    static func isInPage(_ url: URL) -> Bool {
        let text = url.absoluteString.utf16
        guard let mark = text.firstIndex(of: 0x23) else { return false }   // #
        return text[..<mark].elementsEqual(entryURL.absoluteString.utf16)
    }
    public static func status(for url: URL) -> Int { isEntry(url) ? 200 : 403 }   // 200 か 403
    /// 応答の印。Content-Type は、無いと mimeType が空になって allowsResponse が断る・charset が無いと日本語が文字化けする（K/HtmlViewer.kt:69-76）
    public static var responseHeaders: [String: String] {
        [
            "Content-Type": "text/html; charset=utf-8",
            "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; media-src data:; font-src data:; form-action 'none'; base-uri 'none'",
        ]
    }
    /// ページより先に、全部のフレームで走らせる文。WebRTC の口を、取り戻せない形で消す。
    /// WebRTC は読み込みでも移動でもないので、CSP（`webrtc 'block'` も）でも止める規則でも止まらない（実測。設計 7.2）
    public static let startScript = """
    for (const k of ['RTCPeerConnection', 'webkitRTCPeerConnection']) {
      Object.defineProperty(window, k, {value: undefined, writable: false, configurable: false});
    }
    """
    /// 移動を許すか。最初の読み込み（メインフレームの配る URL）と、その後の、同じページの中の移動（`#…`）だけ。ほかのリンク・フォーム・location・meta refresh は断る
    public static func allowsNavigation(to url: URL, isInitialLoad: Bool, isMainFrame: Bool) -> Bool {
        isMainFrame && (isInitialLoad ? isEntry(url) : isInPage(url))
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
