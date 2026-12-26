import XCTest
import Network
import os
@testable import IkesuProtocol
@testable import IkesuLink

/// 127.0.0.1 だけで待つ、試験用の相手。WebSocket として開くか、決まった HTTP の返事を1つ返す
private final class LoopbackServer: Sendable {
    enum Mode: Sendable {
        case webSocket(send: [(data: Data, text: Bool)])   // こちらの1通目を受けたら、この通を順に送る（中継と同じ順）。ping には自動で返事をする
        case http(String)                                  // 要求の頭を読み終えたら、この文字をそのまま返して閉じる
    }
    private struct Seen: Sendable { var requests = 0; var authorization: [String?] = []; var connections: [NWConnection] = [] }

    private let listener: NWListener
    private let mode: Mode
    private let queue = DispatchQueue(label: "loopback-server")
    private let seen = OSAllocatedUnfairLock(initialState: Seen())

    init(_ mode: Mode) throws {
        self.mode = mode
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        if case .webSocket = mode {
            let options = NWProtocolWebSocket.Options()
            options.autoReplyPing = true
            options.setClientRequestHandler(queue) { [seen] _, headers in
                let value = headers.first { $0.name.lowercased() == "authorization" }?.value
                seen.withLock { $0.requests += 1; $0.authorization.append(value) }
                return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
            }
            parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        }
        listener = try NWListener(using: parameters)
    }

    /// 待ち受けを始めて、番号が決まるまで待つ
    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            seen.withLock { $0.connections.append(connection) }
            connection.start(queue: queue)
            switch mode {
            case .webSocket(let messages):
                answerFirstMessage(connection, messages)
            case .http(let reply):
                answer(connection, reply, Data())
            }
        }
        let listener = self.listener
        let queue = self.queue
        return try await withDeadline {
            await withCheckedContinuation { (c: CheckedContinuation<UInt16, Never>) in
                listener.stateUpdateHandler = { state in
                    guard case .ready = state, let port = listener.port?.rawValue else { return }
                    listener.stateUpdateHandler = nil
                    c.resume(returning: port)
                }
                listener.start(queue: queue)
            }
        }
    }

    var requests: Int { seen.withLock { $0.requests } }
    var authorization: [String?] { seen.withLock { $0.authorization } }

    func stop() {
        listener.cancel()
        for connection in seen.withLock({ $0.connections }) { connection.cancel() }
    }

    private func answerFirstMessage(_ connection: NWConnection, _ messages: [(data: Data, text: Bool)]) {
        connection.receiveMessage { [self] _, context, _, error in
            guard error == nil else { return }
            let opcode = (context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata)?.opcode
            guard opcode == .binary else { return answerFirstMessage(connection, messages) }   // ping
            for message in messages {
                let metadata = NWProtocolWebSocket.Metadata(opcode: message.text ? .text : .binary)
                let context = NWConnection.ContentContext(identifier: "message", metadata: [metadata])
                connection.send(content: message.data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
            }
        }
    }

    private func answer(_ connection: NWConnection, _ reply: String, _ head: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, done, error in
            let head = head + (data ?? Data())
            guard head.range(of: Data("\r\n\r\n".utf8)) != nil else {
                if !done && error == nil { answer(connection, reply, head) }
                return
            }
            seen.withLock { $0.requests += 1 }
            connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

/// 本物の転送（URLSessionWebSocketTask）を、手元の相手につないで見る
final class URLWebSocketTransportTests: XCTestCase {
    private func open(_ mode: LoopbackServer.Mode, tag: String?) async throws -> (LoopbackServer, URLWebSocketTransport) {
        let server = try LoopbackServer(mode)
        let port = try await server.start()
        let transport = URLWebSocketTransport(url: try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)/v1/app/r/d")), tag: tag)
        addTeardownBlock { transport.close(code: 1000); server.stop() }
        return (server, transport)
    }

    /// 上限つきで呼び、失敗も値として受ける
    private func outcome<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> Result<T, any Error> {
        try await withDeadline { do { return .success(try await body()) } catch { return .failure(error) } }
    }

    func testTagGoesOutAsTheRelayAuthorization() async throws {
        let (server, transport) = try await open(.webSocket(send: []), tag: "abc_-9")
        _ = try await outcome { try await transport.connect() }.get()
        XCTAssertEqual(server.authorization, ["IKESU-RELAY abc_-9"])
        XCTAssertEqual(transport.closeInfo, WebSocketCloseInfo(), "開けた後の 101 は、断られた状態として読まない")
    }

    func testNoTagSendsNoAuthorization() async throws {
        let (server, transport) = try await open(.webSocket(send: []), tag: nil)
        _ = try await outcome { try await transport.connect() }.get()
        XCTAssertEqual(server.authorization, [nil])
    }

    func testTextMessageIsAnError() async throws {
        let (_, transport) = try await open(.webSocket(send: [(Data("{}".utf8), true)]), tag: nil)
        _ = try await outcome { try await transport.connect() }.get()
        _ = try await outcome { try await transport.send(Data([1])) }.get()
        let got = try await outcome { try await transport.receive() }
        XCTAssertThrowsError(try got.get()) { XCTAssertEqual($0 as? TextFrameReceived, TextFrameReceived()) }
    }

    /// 1通は 65,535 バイトまで。1バイトでも超えたら受けない
    func testMessageOver65535BytesIsRefused() async throws {
        let largest = Data(repeating: 7, count: NoiseSession.maxFrame)
        XCTAssertEqual(largest.count, 65_535)
        let (_, transport) = try await open(.webSocket(send: [(largest, false), (largest + [7], false)]), tag: nil)
        _ = try await outcome { try await transport.connect() }.get()
        _ = try await outcome { try await transport.send(Data([1])) }.get()
        let first = try await outcome { try await transport.receive() }
        XCTAssertEqual(try first.get(), largest)
        let second = try await outcome { try await transport.receive() }
        XCTAssertThrowsError(try second.get())
    }

    /// 転送（302）には従わず、断られたとして扱う（タグを別の相手へ送らない）
    func testRedirectIsNotFollowed() async throws {
        let target = try LoopbackServer(.http("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"))
        let port = try await target.start()
        addTeardownBlock { target.stop() }
        let reply = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(port)/elsewhere\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        let (server, transport) = try await open(.http(reply), tag: "abc")
        let got = try await outcome { try await transport.connect() }
        XCTAssertThrowsError(try got.get()) { XCTAssertEqual($0 as? HTTPRejected, HTTPRejected(status: 302)) }
        XCTAssertEqual(server.requests, 1)
        XCTAssertEqual(target.requests, 0, "転送先へは1回もつながない")
    }
}
