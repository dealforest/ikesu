import XCTest
import IkesuProtocol
import IkesuCore
@testable import IkesuFeatures

/// 同じ名前の PC を2台登録した時、一覧と外す確認で見分けられること（指紋）。名前が違う時は、指紋は出ない
final class SameNameMachineTests: XCTestCase {

    private func machine(_ id: String, name: String, fill: UInt8) -> Machine {
        Machine(id: id, name: name, relay: "wss://relay.example", room: "room-\(id)",
                bridge: B64.urlEncode(Data(repeating: fill, count: 32)), device: "dev", tag: "tag", permissions: [])
    }

    /// 同じ名前が2台 → 行に両方の指紋（違う値）が出る。名前が違う C には出ない
    @MainActor func testSameNameRowsShowTheirOwnFingerprints() throws {
        let (app, _) = startedApp()
        try app.addMachine(machine("A", name: "PC", fill: 1))
        try app.addMachine(machine("B", name: "PC", fill: 2))
        try app.addMachine(machine("C", name: "PC C", fill: 3))
        let rows = ScreenModel(app: app).machineChoices
        let a = try XCTUnwrap(rows.first { $0.id == "A" }?.fingerprint)
        let b = try XCTUnwrap(rows.first { $0.id == "B" }?.fingerprint)
        XCTAssertEqual(a, pcFingerprint(bridge: machine("A", name: "PC", fill: 1).bridge), "A の行は A の指紋")
        XCTAssertEqual(b, pcFingerprint(bridge: machine("B", name: "PC", fill: 2).bridge), "B の行は B の指紋")
        XCTAssertNotEqual(a, b, "同じ名前でも、指紋で見分けられる")
        XCTAssertNil(rows.first { $0.id == "C" }?.fingerprint, "名前が違えば、指紋は出ない（見た目は今のまま）")
        XCTAssertEqual(rows.first { $0.id == "A" }?.label, "PC（未接続）", "label は今のまま（指紋は別の項目）")
    }

    /// 同じ名前が2台 → 外す確認の文に、外そうとしている PC の指紋が出る（ほかの方の指紋は出ない）。外すのは選んだ方
    @MainActor func testRemovalPromptShowsTheChosenPCsFingerprintAndRemovesIt() throws {
        let (app, _) = startedApp()
        try app.addMachine(machine("A", name: "PC", fill: 1))
        try app.addMachine(machine("B", name: "PC", fill: 2))
        let settings = SettingsModel(app: app)
        let fingerprintB = try XCTUnwrap(pcFingerprint(bridge: machine("B", name: "PC", fill: 2).bridge))
        let fingerprintA = try XCTUnwrap(pcFingerprint(bridge: machine("A", name: "PC", fill: 1).bridge))

        settings.askRemove(id: "B")
        let message = try XCTUnwrap(settings.removal?.message)
        XCTAssertTrue(message.contains("鍵の指紋: \(fingerprintB)"), "確認の文に B の指紋: \(message)")
        XCTAssertFalse(message.contains(fingerprintA), "A の指紋は出ない")

        settings.confirmRemove()
        XCTAssertEqual(app.machines.map(\.id), ["A"], "選んだ B が外れて、A が残る")
    }

    /// 名前が違う → 外す確認に指紋は出ない（今のまま）
    @MainActor func testRemovalPromptHasNoFingerprintWhenNamesDiffer() throws {
        let (app, _) = startedApp()
        try app.addMachine(machine("A", name: "PC", fill: 1))
        try app.addMachine(machine("C", name: "PC C", fill: 3))
        let settings = SettingsModel(app: app)
        settings.askRemove(id: "C")
        let message = try XCTUnwrap(settings.removal?.message)
        XCTAssertFalse(message.contains("鍵の指紋"), "名前が違えば指紋は出ない: \(message)")
    }
}
