import Foundation
import XCTest
import IkesuProtocol

// PC の記録（Machine・MachineList）の試験。期待値は K/Machines.kt:80 と設計 6.7・PROTOCOL.md 3.2 の決まり。
final class MachineTests: XCTestCase {
    private func machine(_ n: Int, room: Int? = nil, bridge: Int? = nil) -> Machine {
        Machine(id: "id-\(n)", name: "PC \(n)", relay: "wss://relay.example.com",
                room: "room-\(room ?? n)", bridge: "bridge-\(bridge ?? n)", device: "device-\(n)", tag: "tag-\(n)",
                permissions: ["notify", "answer"])
    }

    func testPCKeyJoinsRoomAndBridgeOnly() {
        let m = machine(1)
        XCTAssertEqual(m.pcKey, "room-1|bridge-1")
        XCTAssertNotEqual(m.pcKey, m.id)
    }

    func testAddingAppendsToTheEnd() {
        let list = (0..<3).map { machine($0) }
        let result = MachineList.adding(machine(9), to: list)
        XCTAssertEqual(result.map(\.id), ["id-0", "id-1", "id-2", "id-9"])
    }

    func testAddingSameIdReplacesAndMovesToEnd() {
        let list = (0..<10).map { machine($0) }
        let result = MachineList.adding(machine(3), to: list)
        XCTAssertEqual(result.map(\.id), ["id-0", "id-1", "id-2", "id-4", "id-5", "id-6", "id-7", "id-8", "id-9", "id-3"])
    }

    func testAddingSamePCWithNewIdReplacesAndMovesToEnd() {
        // 同じ room と bridge の PC は、id が新しくても置き換える。置き換えた PC は末尾へ行く。
        let list = (0..<10).map { machine($0) }
        let old = machine(3)
        let again = Machine(id: "new-id", name: old.name, relay: old.relay, room: old.room, bridge: old.bridge,
                            device: "device-new", tag: "tag-new", permissions: old.permissions)
        let result = MachineList.adding(again, to: list)
        XCTAssertEqual(result.count, 10)
        XCTAssertEqual(result.map(\.id), ["id-0", "id-1", "id-2", "id-4", "id-5", "id-6", "id-7", "id-8", "id-9", "new-id"])
        XCTAssertEqual(result.last?.device, "device-new")
    }

    func testAddingSameIdOnAnotherPCReplacesIt() {
        let result = MachineList.adding(machine(1, room: 8, bridge: 9), to: [machine(1), machine(2)])
        XCTAssertEqual(result.map(\.pcKey), ["room-2|bridge-2", "room-8|bridge-9"])
    }

    func testSameRoomOtherBridgeIsAKeptSeparatePC() {
        // pcKey は room と bridge の両方で決まる。room が同じでも bridge が違えば、別の PC として残す。
        let list = [machine(1, room: 7, bridge: 1)]
        let result = MachineList.adding(machine(2, room: 7, bridge: 2), to: list)
        XCTAssertEqual(result.map(\.id), ["id-1", "id-2"])
    }

    func testEncodeThenDecodeRoundTrips() {
        let list = (0..<10).map { machine($0) }
        XCTAssertEqual(MachineList.decode(MachineList.encode(list)), list)
    }

    func testDecodeOfGarbageIsEmpty() {
        XCTAssertEqual(MachineList.decode(Data("not json".utf8)), [])
        XCTAssertEqual(MachineList.decode(Data("{\"id\":\"x\"}".utf8)), [])
        XCTAssertEqual(MachineList.decode(Data()), [])
    }

    func testDecodeKeepsOnlyTheGoodElementsInOrder() throws {
        // 10件のうち、id が無いものと、permissions が無い古い形の2件は捨て、残り8件は順番どおり残す。
        var items: [[String: Any]] = (0..<10).map { i in
            ["id": "id-\(i)", "name": "PC \(i)", "relay": "wss://relay.example.com", "room": "r\(i)",
             "bridge": "b\(i)", "device": "d\(i)", "tag": "t\(i)", "permissions": ["notify"]]
        }
        items[2].removeValue(forKey: "id")
        items[7].removeValue(forKey: "permissions")
        let data = try JSONSerialization.data(withJSONObject: items)
        let decoded = MachineList.decode(data)
        XCTAssertEqual(decoded.map(\.id), ["id-0", "id-1", "id-3", "id-4", "id-5", "id-6", "id-8", "id-9"])
    }

    // MARK: - 名前の上限（128 個の Unicode スカラー）

    func testInitKeepsNameOfExactlyLimitAndClipsOneMore() {
        let exact = String(repeating: "n", count: 128)
        XCTAssertEqual(Machine(id: "i", name: exact, relay: "r", room: "r", bridge: "b", device: "d", tag: "t", permissions: []).name, exact)
        let over = exact + "x"
        XCTAssertEqual(Machine(id: "i", name: over, relay: "r", room: "r", bridge: "b", device: "d", tag: "t", permissions: []).name, exact)
    }

    func testInitClipsByScalarsNotCharacters() {
        // 結合文字は1文字（Character）だが、スカラーは2つ。128 スカラーで切れる
        let name = String(repeating: "e\u{0301}", count: 200)
        let m = Machine(id: "i", name: name, relay: "r", room: "r", bridge: "b", device: "d", tag: "t", permissions: [])
        XCTAssertEqual(m.name.unicodeScalars.count, 128)
        XCTAssertEqual(m.name, String(repeating: "e\u{0301}", count: 64))
    }

    func testDecodeClipsSavedLongNameLikeInit() {
        let long = String(repeating: "p", count: 300)
        let json = #"[{"id":"id-1","name":"\#(long)","relay":"r","room":"r","bridge":"b","device":"d","tag":"t","permissions":["notify"]}]"#
        let decoded = MachineList.decode(Data(json.utf8))
        XCTAssertEqual(decoded.map { $0.name.unicodeScalars.count }, [128])
    }
}
