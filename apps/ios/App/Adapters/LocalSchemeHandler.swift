import WebKit
import IkesuFeatures

/// `ikesu-local://` の読み込みに答える。配る URL（LocalContentPolicy.entryURL）だけ、取り出したファイルを 200 で返す。ほかは 403（本文なし）。
/// 応答には LocalContentPolicy.responseHeaders（Content-Type と CSP）を付ける。
/// ファイルの読み込みは MainActor の外で行い、読み終えたら MainActor へ戻って、まだ答えを待っている要求だけに応答する。止められた要求には、何も呼ばない。
@MainActor final class LocalSchemeHandler: NSObject, WKURLSchemeHandler {
    let file: URL
    /// 答えを待っている要求。読み込みの取り消し（止められた時）と、答えを返したかの印に使う。MainActor の上でだけ触る
    private var pending: [ObjectIdentifier: Pending] = [:]
    /// 試験の観測用（読み込みを始めた数・読み込みを終えて MainActor へ戻った数・そのうち取り消されていた数）
    private(set) var startedCount = 0
    private(set) var finishedReads = 0
    private(set) var cancelledReads = 0

    private struct Pending {
        let task: any WKURLSchemeTask
        let response: HTTPURLResponse
        let reading: Task<ReadOutcome?, Never>
    }

    /// 読み込みの結果。nil は取り消されたこと（止められた）
    private enum ReadOutcome: Sendable {
        case data(Data)
        case failed
    }

    init(file: URL) {
        self.file = file
        super.init()
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        startedCount += 1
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
            // 読まずに返せる（ファイルを開かない）。待つものは無いので、一覧には入れない
            task.didReceive(response)
            task.didFinish()
            return
        }
        let key = ObjectIdentifier(task as AnyObject)
        let file = self.file
        let reading = Task.detached(priority: .utility) { Self.read(file) }
        pending[key] = Pending(task: task, response: response, reading: reading)
        Task { @MainActor in
            let outcome = await reading.value
            self.finishedReads += 1
            guard let outcome else {
                self.cancelledReads += 1   // 取り消された（stop で一覧から外れている）
                return
            }
            self.answer(key, outcome)
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        // 答えを待つ要求なら、読み込みを取り消して一覧から外す。以後、この要求へは何も呼ばない
        guard let entry = pending.removeValue(forKey: ObjectIdentifier(task as AnyObject)) else { return }
        entry.reading.cancel()
    }

    /// 答えを返す。応答の1つ1つの前に、まだ一覧にあるかを確かめる（応答の途中で止められていたら、残りは呼ばない）
    private func answer(_ key: ObjectIdentifier, _ outcome: ReadOutcome) {
        guard let entry = pending[key] else { return }
        switch outcome {
        case .failed:
            pending[key] = nil
            entry.task.didFailWithError(URLError(.fileDoesNotExist))
        case .data(let data):
            entry.task.didReceive(entry.response)
            guard pending[key] != nil else { return }
            entry.task.didReceive(data)
            guard pending[key] != nil else { return }
            pending[key] = nil
            entry.task.didFinish()
        }
    }

    /// ファイルを読む（MainActor の外で動く）。取り消されたら途中で止めて nil を返す。読めなければ失敗
    private nonisolated static func read(_ file: URL) -> ReadOutcome? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return .failed }
        defer { try? handle.close() }
        var data = Data()
        do {
            while true {
                if Task.isCancelled { return nil }
                // 終わりは nil か空（読み切った）。エラーだけを失敗にする
                guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { return .data(data) }
                data.append(chunk)
            }
        } catch {
            return .failed
        }
    }
}
