import Foundation
import os
import IkesuProtocol

/// 閉じた後に読む、相手の番号・つなぐときの HTTP の状態・理由（internal）
struct WebSocketCloseInfo: Sendable, Equatable { var code: Int?; var httpStatus: Int?; var reason: String? }

extension WebSocketCloseInfo {
    /// **URLSessionWebSocketTask の closeCode・closeReason から、番号と理由を取り出す、ただ1つの所**（classify には、この結果を渡す）。closeCode が 0（.invalid）なら番号は nil。
    /// **closeCode が 1005 で closeReason が2バイト以上なら、頭の2バイト（上の桁が先）が番号、残りが理由**（知らない番号 = 1012・1013 などは、こう届く。親と攻める役が測った）。番号の無い本当の 1005 は、理由が空。1バイトだけなら 1005 のまま。理由は UTF-8 で読み、空・読めなければ nil
    static func read(closeCode: Int, closeReason: Data?) -> (code: Int?, reason: String?) {
        let code: Int? = closeCode == 0 ? nil : closeCode
        guard let data = closeReason, !data.isEmpty else { return (code, nil) }
        if closeCode == 1005 {
            // 1バイトだけの理由は番号の半分なので、理由としては読まない
            guard data.count >= 2 else { return (code, nil) }
            let bytes = [UInt8](data)
            let number = Int(bytes[0]) << 8 | Int(bytes[1])
            return (number, decodeReason(Data(bytes[2...])))
        }
        return (code, decodeReason(data))
    }

    private static func decodeReason(_ data: Data) -> String? {
        guard !data.isEmpty, let text = String(data: data, encoding: .utf8), !text.isEmpty else { return nil }
        return text
    }
}

/// 最初の1回だけ結果を返す continuation の包み（internal）。URLSession の完了（sendPing の返事）は、
/// ping の後・返事の前に接続が切れると2回呼ばれることがあり、2回目の再開は強制終了になる。2回目以降は捨てる
struct FirstResultOnly<T: Sendable>: Sendable {
    private let slot: OSAllocatedUnfairLock<CheckedContinuation<T, any Error>?>

    init(_ continuation: CheckedContinuation<T, any Error>) {
        slot = OSAllocatedUnfairLock(initialState: continuation)
    }

    /// 最初の呼び出しだけ再開する。返り値は、この呼び出しで再開したか
    @discardableResult
    func resume(with result: Result<T, any Error>) -> Bool {
        let taken: CheckedContinuation<T, any Error>? = slot.withLock { s in
            let c = s
            s = nil
            return c
        }
        guard let taken else { return false }
        taken.resume(with: result)
        return true
    }
}

/// つなぐ時の失敗を決める（internal）。開けた後（101）の失敗は、断られたのではないので元の失敗のまま
func connectFailure(_ error: any Error, httpStatus: Int?) -> any Error {
    if let status = httpStatus, status != 101 { return HTTPRejected(status: status) }
    return error
}

/// 中継の WebSocket の、本物と偽物が共に満たす口（internal。本物は URLSessionWebSocketTask を包む。試験は偽物）
protocol WebSocketTransport: AnyObject, Sendable {
    func connect() async throws   // 開くまで待つ。HTTP の状態で断られたら、状態つきの失敗を投げる
    func send(_ data: Data) async throws
    func receive() async throws -> Data   // 文字の1通は失敗として投げる
    func ping() async throws
    func close(code: Int)
    var closeInfo: WebSocketCloseInfo { get }   // 終わった後に読む
}

/// つなぐときに、中継が HTTP の状態で断った（internal）
struct HTTPRejected: Error, Sendable, Equatable { let status: Int }

/// 文字の1通が届いた（internal。`receive` が投げる。RelayLink は 1008 で閉じる）
struct TextFrameReceived: Error, Sendable, Equatable {}

/// 本物の WebSocket（internal）。転送には従わない。URLSession は ephemeral から作り、閉じるとき invalidateAndCancel する
final class URLWebSocketTransport: WebSocketTransport {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(url: URL, tag: String?) {
        var request = URLRequest(url: url)
        if let tag { request.setValue("IKESU-RELAY \(tag)", forHTTPHeaderField: "Authorization") }
        session = URLSession(configuration: .ephemeral, delegate: RedirectBlocker(), delegateQueue: nil)
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = NoiseSession.maxFrame
    }

    func connect() async throws {
        task.resume()
        do {
            try await ping()
        } catch {
            throw connectFailure(error, httpStatus: (task.response as? HTTPURLResponse)?.statusCode)
        }
    }

    func send(_ data: Data) async throws {
        try await task.send(.data(data))
    }

    func receive() async throws -> Data {
        switch try await task.receive() {
        case .data(let data): return data
        case .string: throw TextFrameReceived()
        @unknown default: throw TextFrameReceived()
        }
    }

    /// pong が返った時に戻る。開く前に送ると、開いた後に送られる（開く前の失敗は connect が受け取る）
    func ping() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            let once = FirstResultOnly(c)
            task.sendPing { error in
                once.resume(with: error.map { .failure($0) } ?? .success(()))
            }
        }
    }

    func close(code: Int) {
        task.cancel(with: URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }

    var closeInfo: WebSocketCloseInfo {
        let read = WebSocketCloseInfo.read(closeCode: task.closeCode.rawValue, closeReason: task.closeReason)
        // 接続できた後の応答（101）は、断られた状態ではない
        let status = (task.response as? HTTPURLResponse)?.statusCode
        return WebSocketCloseInfo(code: read.code, httpStatus: status == 101 ? nil : status, reason: read.reason)
    }
}

/// 転送を許さない（willPerformHTTPRedirection で nil を返す）。状態を持たない
private final class RedirectBlocker: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
