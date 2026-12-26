import XCTest
import CryptoKit
@testable import IkesuProtocol
@testable import IkesuLink

/// Go の相手（bridge の Noise の応答側）との突き合わせ。`check.sh k2`・`k3` が `IKESU_GO_PEER` を渡す。
/// `IKESU_SKIP_GO_INTEROP=1` のときだけ飛ばす。試験は Go の相手を1つずつ起こす（class の中で共有しない）。
final class GoPeerInteropTests: XCTestCase {
    private var peer: GoPeer?

    override func setUpWithError() throws {
        if ProcessInfo.processInfo.environment["IKESU_SKIP_GO_INTEROP"] == "1" {
            throw XCTSkip("IKESU_SKIP_GO_INTEROP=1 のため飛ばす")
        }
        guard let path = GoPeer.executablePath else {
            throw GoPeer.StartError.missingExecutable("IKESU_GO_PEER が無い（check.sh が渡す）")
        }
        peer = try GoPeer(executable: path)
    }

    override func tearDownWithError() throws {
        peer?.stop()
        peer = nil
    }

    private func keyBytes() -> Data { Curve25519.KeyAgreement.PrivateKey().rawRepresentation }

    /// 握手の返事と、/echo の最初の通（握手のハッシュ 64 ‖ 端末の公開鍵 32）・逆順の返し・改ざんの閉じ（1008）
    func testEchoHandshakeAndTransportMatchTheGoPeer() async throws {
        let peer = try XCTUnwrap(self.peer)
        var session = try NoiseSession(room: Data(count: 32), bridgePublicKey: peer.bridgePublicKey, staticPrivateKey: keyBytes())
        let socket = RawNoiseSocket(url: URL(string: "ws://\(peer.address)/echo")!)
        defer { socket.cancel() }

        try await socket.send(try session.first())
        try session.finish(try await socket.receive())
        let hash = try XCTUnwrap(session.handshakeHash)
        XCTAssertEqual(hash.count, 64)
        let firstPlain = try session.decrypt(try await socket.receive())
        XCTAssertEqual(firstPlain, hash + session.localPublicKey)

        for text in ["hello", "ペインの画面"] {
            let plain = Data(text.utf8)
            try await socket.send(try session.encrypt(plain))
            let back = try session.decrypt(try await socket.receive())
            XCTAssertEqual(back, Data(plain.reversed()), text)
        }

        var tampered = try session.encrypt(Data("tampered".utf8))
        tampered[3] ^= 0x01
        try await socket.send(tampered)
        do {
            _ = try await socket.receive()
            XCTFail("改ざんした通で閉じられていない")
        } catch {}
        XCTAssertEqual(socket.closeCode, 1008)
    }

    /// 再起動（/restart）: 相手が 1012 で閉じる。本物の転送で読み直すと 1012 と bridgeAway
    func testRestartClosesAsBridgeAwayThroughTheRealTransport() async throws {
        let peer = try XCTUnwrap(self.peer)
        let link = RelayLink(url: URL(string: "ws://\(peer.address)/restart")!, tag: nil, room: Data(count: 32), bridgePublicKey: peer.bridgePublicKey, staticPrivateKey: keyBytes(), timeouts: .standard)
        link.start()
        let c = try await closedOrNil(link)
        XCTAssertEqual(c?.kind, .bridgeAway)
        XCTAssertEqual(c?.code, 1012)
    }

    /// 握手の返事が来ない（/silent）: 握手の期限で閉じる（期限は1秒にする。実時間）
    func testSilentPeerTimesOutTheHandshake() async throws {
        let peer = try XCTUnwrap(self.peer)
        let t = LinkTimeouts(relay: .seconds(5), reply: .seconds(1), renewLimit: .seconds(3600), sendLimit: 1 << 31)
        let link = RelayLink(url: URL(string: "ws://\(peer.address)/silent")!, tag: nil, room: Data(count: 32), bridgePublicKey: peer.bridgePublicKey, staticPrivateKey: keyBytes(), timeouts: t)
        link.start()
        let c = try await closedOrNil(link)
        XCTAssertEqual(c?.kind, .timeout)
        XCTAssertEqual(c?.message, "PC の応答がありません（handshake）")
    }

    /// 返事をしない相手（/idle）に screen_open を送ると、screen_opened の期限で閉じる（1秒）
    func testScreenOpenDeadlineWithPeerThatNeverAnswers() async throws {
        let peer = try XCTUnwrap(self.peer)
        let t = LinkTimeouts(relay: .seconds(5), reply: .seconds(1), renewLimit: .seconds(3600), sendLimit: 1 << 31)
        let link = RelayLink(url: URL(string: "ws://\(peer.address)/idle")!, tag: nil, room: Data(count: 32), bridgePublicKey: peer.bridgePublicKey, staticPrivateKey: keyBytes(), timeouts: t)
        link.start()
        let events = EventReader(link)
        guard case .ready? = try await events.next() else { return XCTFail("握手が終わらない") }
        XCTAssertTrue(link.send(.object(["type": .string("screen_open")])))
        let c = try await closedOrNil(link)
        XCTAssertEqual(c?.message, "PC の応答がありません（screen_opened）")
    }

    /// キーの無い error は screen_opened を消さない、sequence のある error も消さない（/answer-error は、どの通にも error で返す）
    func testAnswerErrorCannotCancelTheScreenDeadline() async throws {
        let peer = try XCTUnwrap(self.peer)
        let t = LinkTimeouts(relay: .seconds(5), reply: .seconds(1), renewLimit: .seconds(3600), sendLimit: 1 << 31)
        let link = RelayLink(url: URL(string: "ws://\(peer.address)/answer-error")!, tag: nil, room: Data(count: 32), bridgePublicKey: peer.bridgePublicKey, staticPrivateKey: keyBytes(), timeouts: t)
        link.start()
        let events = EventReader(link)
        guard case .ready? = try await events.next() else { return XCTFail("握手が終わらない") }
        XCTAssertTrue(link.send(.object(["type": .string("screen_open")])))
        guard case .message(let got)? = try await events.next() else { return XCTFail("error が来ない") }
        XCTAssertEqual(got.string("type"), "error")
        let c = try await closedOrNil(link)
        XCTAssertEqual(c?.message, "PC の応答がありません（screen_opened）")
    }

    /// 操作の後に beat が来ない（/operate は operate_ok だけを返す）: beat の期限で閉じる（1秒）
    func testOperateWithoutBeatCloses() async throws {
        let peer = try XCTUnwrap(self.peer)
        let t = LinkTimeouts(relay: .seconds(5), reply: .seconds(1), renewLimit: .seconds(3600), sendLimit: 1 << 31)
        let link = RelayLink(url: URL(string: "ws://\(peer.address)/operate")!, tag: nil, room: Data(count: 32), bridgePublicKey: peer.bridgePublicKey, staticPrivateKey: keyBytes(), timeouts: t)
        link.start()
        let events = EventReader(link)
        guard case .ready? = try await events.next() else { return XCTFail("握手が終わらない") }
        XCTAssertTrue(link.send(.object(["type": .string("operate")])))
        guard case .message(let got)? = try await events.next() else { return XCTFail("operate_ok が来ない") }
        XCTAssertEqual(got.string("type"), "operate_ok")
        let c = try await closedOrNil(link)
        XCTAssertEqual(c?.message, "PC の応答がありません（beat）")
    }
}
