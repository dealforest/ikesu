import WebKit
import IkesuFeatures

/// `ikesu-local://` の読み込みに答える。配る URL（LocalContentPolicy.entryURL）だけ、取り出したファイルを 200 で返す。ほかは 403（本文なし）。
/// 応答には LocalContentPolicy.responseHeaders（Content-Type と CSP）を付ける。
/// 答えは読み込みの開始の中で全部返すので、止める時に残る仕事は無い（stop は何もしない）。
final class LocalSchemeHandler: NSObject, WKURLSchemeHandler {
    let file: URL
    init(file: URL) {
        self.file = file
        super.init()
    }
    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        let status = LocalContentPolicy.status(for: url)
        let headers = LocalContentPolicy.responseHeaders
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            task.didFailWithError(URLError(.badServerResponse))
            return
        }
        guard status == 200 else {
            task.didReceive(response)
            task.didFinish()
            return
        }
        guard let data = try? Data(contentsOf: file) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        // start の中で答えを全部返し終えている。止めるものは残っていない
    }
}
