import Foundation
import IkesuProtocol

/// 試験用の素の WebSocket（JSON の枠を使わない。Go の相手の /echo と話すため）。URLSessionWebSocketTask を直接使う
final class RawNoiseSocket {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(url: URL) {
        session = URLSession(configuration: .ephemeral)
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = NoiseSession.maxFrame
        task.resume()
    }

    func send(_ data: Data) async throws {
        try await task.send(.data(data))
    }

    /// 1通を受ける（閉じられたら失敗する）。文字の1通は失敗として扱う
    func receive() async throws -> Data {
        switch try await task.receive() {
        case .data(let d): return d
        case .string: throw URLError(.cannotParseResponse)
        @unknown default: throw URLError(.cannotParseResponse)
        }
    }

    /// 相手が閉じた番号（closeCode。1008 などは相手の送った番号）
    var closeCode: Int { task.closeCode.rawValue }

    func cancel() {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}
