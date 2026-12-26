import XCTest
import IkesuProtocol
@testable import IkesuLink

final class RelayEndpointTests: XCTestCase {
    private func machine(relay: String, room: String = "room1", device: String = "dev1") -> Machine {
        Machine(id: "m", name: "PC", relay: relay, room: room, bridge: "bridge1", device: device, tag: "tag", permissions: [])
    }

    func testAppURLRemovesEveryTrailingSlash() {
        for relay in ["wss://r.example", "wss://r.example/", "wss://r.example//"] {
            XCTAssertEqual(RelayEndpoint.appURL(machine: machine(relay: relay))?.absoluteString, "wss://r.example/v1/app/room1/dev1", relay)
        }
    }

    func testPairURLHasDecimalExpiry() {
        let code = PairingCode(relay: "wss://r.example/", room: "room1", bridge: "bridge1", pairing: "pair1", secret: "s", tag: "t", name: "n", exp: 1_700_000_000)
        XCTAssertEqual(RelayEndpoint.pairURL(code: code)?.absoluteString, "wss://r.example/v1/pair/room1/pair1/1700000000")
    }

    func testEmptyOrSpacedRelayIsNil() {
        for relay in ["", "   ", "wss://r.exa mple", "/", "//", "wss://", "r.example"] {
            XCTAssertNil(RelayEndpoint.appURL(machine: machine(relay: relay)), "relay \(relay.debugDescription)")
        }
        let code = PairingCode(relay: " ", room: "room1", bridge: "bridge1", pairing: "pair1", secret: "s", tag: "t", name: "n", exp: 1)
        XCTAssertNil(RelayEndpoint.pairURL(code: code))
    }

    func testPathPartsThatWouldChangeTheShapeAreNil() {
        XCTAssertNil(RelayEndpoint.appURL(machine: machine(relay: "wss://r.example", room: "")))
        XCTAssertNil(RelayEndpoint.appURL(machine: machine(relay: "wss://r.example", device: "a/b")))
        XCTAssertNil(RelayEndpoint.appURL(machine: machine(relay: "wss://r.example", device: "a?b")))
        XCTAssertNil(RelayEndpoint.appURL(machine: machine(relay: "wss://r.example", device: "a b")))
    }
}

/// つなぐ時の転送の小さな部品（一度だけの再開・開いた後の失敗の扱い）
final class TransportPartsTests: XCTestCase {
    private struct Boom: Error, Equatable {}

    /// sendPing の完了が2回呼ばれても落ちず、最初の結果だけが返る（成功が先）
    func testSecondCompletionIsIgnoredWhenFirstSucceeded() async throws {
        let value: Int = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Int, any Error>) in
            let once = FirstResultOnly(c)
            XCTAssertTrue(once.resume(with: .success(1)))
            XCTAssertFalse(once.resume(with: .success(2)))
            XCTAssertFalse(once.resume(with: .failure(Boom())))
        }
        XCTAssertEqual(value, 1)
    }

    /// 失敗が先に来ても、後の成功・失敗は捨てられ、最初の失敗が投げられる
    func testSecondCompletionIsIgnoredWhenFirstFailed() async {
        do {
            _ = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Int, any Error>) in
                let once = FirstResultOnly(c)
                XCTAssertTrue(once.resume(with: .failure(Boom())))
                XCTAssertFalse(once.resume(with: .success(2)))
            }
            XCTFail("失敗が投げられるはず")
        } catch {
            XCTAssertEqual(error as? Boom, Boom())
        }
    }

    /// 開けた後（101）の失敗は、断られたのではないので元の失敗のまま
    func testConnectFailureAfterUpgradeKeepsTheOriginalError() {
        let f = connectFailure(Boom(), httpStatus: 101)
        XCTAssertEqual(f as? Boom, Boom())
        XCTAssertNil(f as? HTTPRejected)
    }

    /// 本当に断られた（401 など）なら、状態つきの失敗
    func testConnectFailureWithRejectionCarriesTheStatus() {
        XCTAssertEqual(connectFailure(Boom(), httpStatus: 401) as? HTTPRejected, HTTPRejected(status: 401))
        XCTAssertEqual(connectFailure(Boom(), httpStatus: nil) as? Boom, Boom())
    }
}
