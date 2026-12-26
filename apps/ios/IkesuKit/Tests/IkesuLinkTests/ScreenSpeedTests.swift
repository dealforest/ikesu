import XCTest
import IkesuProtocol
import IkesuCore
@testable import IkesuLink

// 画面の2乗の処理の試験（開く前の片・メニューの出し直し）。ScreenSession.handle を直接通す（届いた順に、1通ずつ）。
// 偽の時計は使わない（待ちは作らない）。時間は、1秒以内に済むことだけを見る。
@MainActor
final class ScreenSpeedTests: ScreenNativeTestCase {
    private func feed(_ s: ScreenSession, _ gen: Int, _ json: JSONValue) -> ScreenSession.Notice? {
        s.handle(message: json, source: "A", generation: gen)
    }

    /// 開く応答待ちの間に、番号の違う片を1バイトずつ10万個（番号は5と6の交互）届ける → 1秒以内
    func testOneBytePiecesAlternatingNumbersAreKeptFast() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1)
        let gen = try XCTUnwrap(rig.cm.sources["A"]?.generation)
        let start = ContinuousClock.now
        for i in 0..<100_000 {
            _ = feed(s, gen, screenData(Int64(5 + i % 2), Data([0x41])))
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1), "10万個の片は1秒以内")
        XCTAssertNil(s.screenId, "片を持っただけで、画面は開かない")
        // 開く応答（番号5）で、番号5の片だけが、届いた順に流れる（10万個のうち5万個）
        try await deliver(rig, link, screenOpened(5))
        XCTAssertEqual(s.screenId, 5)
    }

    /// 空の片を大量に送っても、2 MiB の上限は今と同じに効き、持つ物は増えない（空は持たない）
    func testEmptyPiecesAreNotKeptAndDoNotUseTheLimit() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        traceCallbacks(rig, s)
        let gen = try XCTUnwrap(rig.cm.sources["A"]?.generation)
        let start = ContinuousClock.now
        for _ in 0..<100_000 {
            XCTAssertNil(feed(s, gen, screenData(5, Data())))
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        XCTAssertEqual(s.earlyPieceCountForTest(source: "A"), 0, "空の片は持たない")
        // 空の片は上限の量に入らないので、2 MiB ちょうどの片は、まだ上限の中で受ける
        XCTAssertNil(feed(s, gen, screenData(5, Data(repeating: 0x41, count: 2 * 1024 * 1024))), "空の片が量を使っていない")
        try await deliver(rig, link, screenOpened(5))
        XCTAssertEqual(s.screenId, 5)
        XCTAssertEqual(callbacks(rig).filter { $0.hasPrefix("S:bytes(") }.count, 1, "流れるのは2 MiB の片だけ（空の片の分は増えない）")
    }

    /// 同じ番号の続きの片は1つにつなげても、届いた順に流れる（番号ごとの扱いは同じ）
    func testEarlyPiecesOfTheOpenedNumberStillFlowInOrder() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        traceCallbacks(rig, s)
        s.viewSize(cols: 80, rows: 24)
        let gen = try XCTUnwrap(rig.cm.sources["A"]?.generation)
        for (n, text) in [(5, "a"), (5, "b"), (5, "c"), (6, "x"), (5, "d")] {
            _ = feed(s, gen, screenData(Int64(n), Data(text.utf8)))
        }
        try await deliver(rig, link, screenOpened(5))
        let shown = callbacks(rig).compactMap { line -> String? in
            guard line.hasPrefix("S:bytes("), line.hasSuffix(")") else { return nil }
            return String(line.dropFirst("S:bytes(".count).dropLast())
        }
        XCTAssertEqual(shown.joined(), "abcd", "番号5の片は、届いた順に全部流れる（番号6は流れない）")
    }

    /// 題名が 500 KB で 1 万行のメニューを2回（選んでいる行だけが違う）→ どちらも1秒以内。2回目は出し直しにならない
    func testLongTitleMenuTwiceWithinOneSecondAndSelectionOnlyKeepsShownID() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let gen = try XCTUnwrap(rig.cm.sources["A"]?.generation)
        // 合図は 1 MiB（base64）まで。題名 500 KB と 1 万行（行は短い）で、1通に収まる
        let title = String(repeating: "t", count: 500 * 1024)
        let rows: [[String: Any]] = (0..<10_000).map { ["label": "r\($0)"] }
        func menu(sel: Int) -> String { json(["kind": "menu", "title": title, "sel": sel, "filterable": false, "items": rows]) }
        let start = ContinuousClock.now
        _ = feed(s, gen, screenData(5, signal(menu(sel: 0))))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1), "1回目")
        let n1 = try XCTUnwrap(s.nativeShownID)
        let second = ContinuousClock.now
        _ = feed(s, gen, screenData(5, signal(menu(sel: 1))))
        XCTAssertLessThan(ContinuousClock.now - second, .seconds(1), "2回目")
        XCTAssertEqual(s.nativeShownID, n1, "選んでいる行だけが違う合図は、出し直しにならない")
    }

    /// 題名・行の状態・絞り込みの印だけが違う一覧は、出し直しになる（今の == が見ていた物を減らさない）
    func testStatusOnlyAndFilterableOnlyDifferencesRedraw() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        let n1 = try XCTUnwrap(s.nativeShownID)
        var withStatus = Self.rowsABC
        withStatus[1].status = "running"
        try await show(rig, link, menuJSON(withStatus, sel: 0))
        let n2 = try XCTUnwrap(s.nativeShownID)
        XCTAssertNotEqual(n2, n1, "状態だけが違えば出し直す")
        let filterable = json(["kind": "menu", "title": "pick", "sel": 0, "filterable": true,
                               "items": withStatus.map { ["label": $0.label, "detail": $0.detail, "separator": false, "disabled": false, "status": $0.status] }])
        try await show(rig, link, filterable)
        let n3 = try XCTUnwrap(s.nativeShownID)
        XCTAssertNotEqual(n3, n2, "絞り込みの印だけが違えば出し直す")
    }
}
