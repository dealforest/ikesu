import XCTest
import IkesuProtocol
import IkesuCore
import IkesuLink
@testable import IkesuFeatures

/// PC の並べ替え（AppModel.moveMachines）。登録の中身は変えず、順番だけを替える。保存・一覧・接続・今見ている PC の扱いを見る
final class MachineOrderTests: XCTestCase {

    @MainActor private func threeMachines() async throws -> (AppModel, World) {
        let (app, w) = startedApp()
        for id in ["A", "B", "C"] { _ = try await addHandshaken(app, w, machineOf(id)) }
        return (app, w)
    }

    /// 並びが替わる。保存された一覧も同じ順番になる（読み直しても同じ）。登録の中身（PC の名前・指紋）は1つも変わらない
    @MainActor func testMoveReordersAndSavesTheSameContents() async throws {
        let (app, w) = try await threeMachines()
        let before = app.machines
        try app.moveMachines(fromOffsets: IndexSet(integer: 0), toOffset: 3)   // A を一番下へ
        XCTAssertEqual(app.machines.map(\.id), ["B", "C", "A"], "並びが替わる")
        XCTAssertEqual(w.machines.stored.map(\.id), ["B", "C", "A"], "保存された並びも同じ")
        XCTAssertEqual(app.machines.sorted { $0.id < $1.id }, before.sorted { $0.id < $1.id }, "登録の中身は、1つも変わらない（足す・消すは forget だけ）")
        XCTAssertEqual(try w.machines.load().map(\.id), ["B", "C", "A"], "読み直しても同じ順番")
    }

    /// 保存に失敗したら、投げて、元の順番のまま。接続も変えない
    @MainActor func testMoveSaveFailureKeepsTheOrderAndConnections() async throws {
        let (app, w) = try await threeMachines()
        let auth = app.connections.sources["B"]?.auth
        w.machines.setFails(save: true)
        XCTAssertThrowsError(try app.moveMachines(fromOffsets: IndexSet(integer: 0), toOffset: 3))
        XCTAssertEqual(app.machines.map(\.id), ["A", "B", "C"], "元の順番のまま")
        XCTAssertEqual(w.machines.stored.map(\.id), ["A", "B", "C"], "保存されていない")
        XCTAssertEqual(app.connections.sources["B"]?.auth, auth, "接続は変えない")
    }

    /// 並べ替えても、今見ている PC・つながり（世代）・判断待ちは変わらない
    @MainActor func testMoveKeepsCurrentPCAndConnectionGenerations() async throws {
        let (app, w) = try await threeMachines()
        app.selectPC("B")
        let gens = Dictionary(uniqueKeysWithValues: ["A", "B", "C"].map { ($0, app.connections.sources[$0]?.generation) })
        let auths = Dictionary(uniqueKeysWithValues: ["A", "B", "C"].map { ($0, app.connections.sources[$0]?.auth) })
        try app.moveMachines(fromOffsets: IndexSet(integer: 2), toOffset: 0)   // C を一番上へ
        XCTAssertEqual(app.machines.map(\.id), ["C", "A", "B"])
        XCTAssertEqual(app.screen.source, "B", "今見ている PC は、そのまま")
        for id in ["A", "B", "C"] {
            XCTAssertEqual(app.connections.sources[id]?.generation, gens[id], "\(id) のつながりの世代は変わらない")
            XCTAssertEqual(app.connections.sources[id]?.auth, auths[id], "\(id) の状態は変わらない")
        }
        XCTAssertEqual(w.links.made.count, 3, "並べ替えで、新しくつなぎ直さない")
    }

    /// 順番が変わらない時は保存しない（同じ位置へ動かす、1つ下へ動かした先が同じ、などの時）
    @MainActor func testMoveToTheSamePlaceDoesNotSave() async throws {
        let (app, w) = try await threeMachines()
        w.rec.add("MARK")
        try app.moveMachines(fromOffsets: IndexSet(integer: 1), toOffset: 1)
        try app.moveMachines(fromOffsets: IndexSet(integer: 1), toOffset: 2)
        let after = Array(w.rec.log.drop { $0 != "MARK" }.dropFirst())
        XCTAssertFalse(after.contains("save"), "順番が変わらない時は保存しない")
        XCTAssertEqual(app.machines.map(\.id), ["A", "B", "C"])
    }

    /// 範囲の外の指定（無い行・無い挿入の位置）は、何もしない（投げない・保存しない）
    @MainActor func testMoveOutOfRangeDoesNothing() async throws {
        let (app, w) = try await threeMachines()
        w.rec.add("MARK")
        try app.moveMachines(fromOffsets: IndexSet(integer: 7), toOffset: 0)
        try app.moveMachines(fromOffsets: IndexSet(integer: 0), toOffset: 9)
        try app.moveMachines(fromOffsets: IndexSet(), toOffset: 0)
        let after = Array(w.rec.log.drop { $0 != "MARK" }.dropFirst())
        XCTAssertFalse(after.contains("save"))
        XCTAssertEqual(app.machines.map(\.id), ["A", "B", "C"])
    }

    /// 保存に失敗したら、外す時と同じ文を出し、順番は元のまま。次に成功した時は文を消す
    @MainActor func testSettingsMoveFailureShowsTheSaveTextOnce() async throws {
        let (app, w) = try await threeMachines()
        let settings = SettingsModel(app: app)
        w.machines.setFails(save: true)
        settings.moveMachines(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        XCTAssertEqual(settings.error, "PC の一覧を保存できませんでした。もう一度試してください", "外す時と同じ文")
        XCTAssertEqual(app.machines.map(\.id), ["A", "B", "C"], "元の順番のまま")
        w.machines.setFails(save: false)
        settings.moveMachines(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        XCTAssertNil(settings.error, "次に成功したら文を消す")
        XCTAssertEqual(app.machines.map(\.id), ["B", "C", "A"])
    }

    /// 並べ替えの後に起動し直すと、一覧の一番上の PC が最初に選ばれる（つながりが無い時は、一覧の最初）
    @MainActor func testAfterMoveRelaunchSelectsTheTopPC() async throws {
        let (app, w) = try await threeMachines()
        try app.moveMachines(fromOffsets: IndexSet(integer: 2), toOffset: 0)   // C を一番上へ
        XCTAssertEqual(app.machines.map(\.id), ["C", "A", "B"], "前提: C が一番上")
        try? w.key.reset()
        let again = AppModel(w.deps())
        again.start()
        XCTAssertEqual(again.machines.map(\.id), ["C", "A", "B"], "起動し直しても、並びは同じ")
        XCTAssertEqual(again.screen.source, "C", "起動し直すと、一番上の PC が選ばれる")
    }

    /// 1台だけの時は、動かしても順番は変わらず、保存もしない
    @MainActor func testOneMachineCannotMove() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        w.rec.add("MARK")
        try app.moveMachines(fromOffsets: IndexSet(integer: 0), toOffset: 1)
        let after = Array(w.rec.log.drop { $0 != "MARK" }.dropFirst())
        XCTAssertFalse(after.contains("save"), "1台は、保存しない")
        XCTAssertEqual(app.machines.map(\.id), ["A"])
    }

    /// 一覧をまだ読めていない間は、何もしない（保存された一覧を、読めていない状態の画面で書き換えない）
    @MainActor func testMoveWhileUnreadDoesNothing() throws {
        let w = World()
        let app = AppModel(w.deps())
        try? w.key.reset()
        w.machines.setFails(load: true)
        app.start()
        XCTAssertTrue(app.machines.isEmpty, "前提: 読めていない")
        w.rec.add("MARK")
        try app.moveMachines(fromOffsets: IndexSet(integer: 0), toOffset: 1)
        let after = Array(w.rec.log.drop { $0 != "MARK" }.dropFirst())
        XCTAssertFalse(after.contains("save"), "読めていない間は保存しない")
    }
}
