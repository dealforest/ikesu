import Foundation
import XCTest
import IkesuProtocol
import IkesuCore
@testable import IkesuLink

/// DecisionStore の試験。PC の notice・snapshot は JSON の文字で与える（Kotlin の DecisionService.kt:35-132, 423-489 と同じ入力）。
@MainActor
final class DecisionStoreTests: XCTestCase {
    private func json(_ text: String) throws -> JSONValue {
        try JSONValue(parsing: Data(text.utf8))
    }

    private func snapshot(_ items: String) throws -> JSONValue {
        try json("{\"type\":\"snapshot\",\"decisions\":[\(items)]}")
    }

    private func notice(_ items: String) throws -> JSONValue {
        try json("{\"type\":\"notice\",\"decisions\":[\(items)]}")
    }

    private func body(_ id: String, kind: String = "command_approval", notify: Bool = true) -> String {
        "{\"id\":\"\(id)\",\"raw_title\":\"題 \(id)\",\"raw_body\":\"本文 \(id)\",\"kind\":\"\(kind)\",\"notify\":\(notify),\"location\":\"ws｜pane-1\",\"options\":[{\"id\":\"y\",\"text\":\"はい\"}]}"
    }

    private func headingTitle(_ id: String) -> String { "題 \(id)" }

    // MARK: 一覧の統合・id

    func testSnapshotsFromTwoPCsMergeInArrivalOrderPerSource() throws {
        let store = DecisionStore()
        store.applySnapshot(source: "PC-A", machineName: "太郎のMac", message: try snapshot(body("a1") + "," + body("a2")))
        store.applySnapshot(source: "PC-B", machineName: "次郎のMac", message: try snapshot(body("b1")))
        XCTAssertEqual(store.items.map(\.id), ["PC-A~a1", "PC-A~a2", "PC-B~b1"])
        XCTAssertEqual(store.items.map(\.remoteId), ["a1", "a2", "b1"])
        XCTAssertEqual(store.items.map(\.source), ["PC-A", "PC-A", "PC-B"])
        XCTAssertEqual(store.items.first?.raw.string("source"), "PC-A")
        XCTAssertEqual(store.items.last?.raw.string("location"), "次郎のMac｜ws｜pane-1")
        XCTAssertEqual(store.items.first?.headingOnly, false)
        XCTAssertEqual(store.items.first?.readOnly, false)
    }

    func testIdKeepsRemoteIdWithDashesAndSplitsAtTheFirstTilde() throws {
        let store = DecisionStore()
        let id = "3f2a-9c~x"   // 元の id に ~ があっても、組の作りは「<source>~<元の id>」
        store.applySnapshot(source: "uuid-1", machineName: "m", message: try snapshot("{\"id\":\"\(id)\",\"raw_title\":\"t\"}"))
        XCTAssertEqual(store.items.map(\.id), ["uuid-1~\(id)"])
        XCTAssertEqual(store.items.map(\.remoteId), [id])
    }

    /// id の頭が結合文字でも（"~" と合わせて1つの見た目の文字になる）、PC 側の id は1文字も欠けない
    func testRemoteIdStartingWithACombiningMarkIsKeptWhole() throws {
        let store = DecisionStore()
        store.applySnapshot(source: "A", machineName: "a", message: try snapshot("{\"id\":\"\\u0301x\",\"raw_title\":\"t\"}"))
        XCTAssertEqual(store.items.map { Array($0.remoteId.unicodeScalars) }, [["\u{301}", "x"]])
    }

    func testSnapshotReplacesOnlyItsOwnSource() throws {
        let store = DecisionStore()
        store.applySnapshot(source: "A", machineName: "a", message: try snapshot(body("1")))
        store.applySnapshot(source: "B", machineName: "b", message: try snapshot(body("2")))
        store.applySnapshot(source: "A", machineName: "a", message: try snapshot(body("3")))
        XCTAssertEqual(store.items.map(\.id), ["A~3", "B~2"])
    }

    func testTenOrMoreItemsWithTheSameTimeAreOrderedByIdNotByArrival() throws {
        // 仕様変更（作成時刻の古い順に並べる）: 同じ時刻どうしは id の順。届いた順（item1…item12）には頼らない
        let store = DecisionStore(nowMs: { 10_000_000 })
        let ids = (1...12).map { "item\($0)" }
        let items = ids.map { "{\"id\":\"\($0)\",\"raw_title\":\"t\",\"created_unix_ms\":1000,\"notify\":true}" }.joined(separator: ",")
        store.applySnapshot(source: "S", machineName: "m", message: try snapshot(items))
        XCTAssertEqual(store.items.map(\.remoteId), ids.sorted())
        store.applyNotice(source: "S", machineName: "m", message: try notice(items))
        XCTAssertEqual(store.items.map(\.remoteId), ids.sorted())
    }

    // MARK: notice（見出しだけ）

    func testNoticeGivesHeadingOnlyWithAgentPromptKind() throws {
        let store = DecisionStore()
        store.applyNotice(source: "S", machineName: "太郎", message: try notice(
            "{\"id\":\"n1\",\"title\":\"ビルドしてよいか\",\"origin\":{\"workspace_label\":\"ws\",\"pane_id\":\"p3\"},\"notify\":false}"))
        let item = try XCTUnwrap(store.items.first)
        XCTAssertEqual(item.id, "S~n1")
        XCTAssertTrue(item.headingOnly)
        XCTAssertFalse(item.readOnly)
        XCTAssertEqual(item.raw.string("kind"), "agent_prompt")
        XCTAssertEqual(item.raw.string("raw_title"), "ビルドしてよいか")
        XCTAssertEqual(item.raw.string("location"), "太郎｜ws｜p3")
        XCTAssertEqual(item.raw.bool("notify"), false)
        XCTAssertEqual(item.raw["options"], .array([]))
        XCTAssertNil(item.raw["raw_body"])
    }

    func testNoticeOriginAsStringAndMissingOrigin() throws {
        let store = DecisionStore()
        store.applyNotice(source: "S", machineName: "M", message: try notice(
            "{\"id\":\"s\",\"title\":\"a\",\"origin\":\"ws-only\"},{\"id\":\"m\",\"title\":\"b\"},{\"id\":\"n\",\"title\":\"c\",\"origin\":null},{\"id\":\"e\",\"title\":\"d\",\"origin\":\"\"}"))
        // 並びは id の順（仕様変更）。場所は id ごとに見る
        let location = Dictionary(uniqueKeysWithValues: store.items.map { ($0.remoteId, $0.raw.string("location")) })
        XCTAssertEqual(location, ["s": "M｜ws-only", "m": "M", "n": "M", "e": "M"])
    }

    func testNoticeNotifyDefaultsToTrueWhenMissingOrNotBoolean() throws {
        let store = DecisionStore()
        store.applyNotice(source: "S", machineName: "M", message: try notice(
            "{\"id\":\"a\",\"title\":\"x\"},{\"id\":\"b\",\"title\":\"x\",\"notify\":null},{\"id\":\"c\",\"title\":\"x\",\"notify\":2},{\"id\":\"d\",\"title\":\"x\",\"notify\":\"false\"}"))
        // 文字列の "false" は Kotlin の optBoolean と同じく false として読む。null・数・欠けは既定の true
        XCTAssertEqual(store.items.map { $0.raw.bool("notify") }, [true, true, true, false])
    }

    func testNotifyStringIsReadCaseInsensitively() throws {
        let store = DecisionStore()
        store.applyNotice(source: "S", machineName: "M", message: try notice(
            "{\"id\":\"a\",\"title\":\"x\",\"notify\":\"TRUE\"},{\"id\":\"b\",\"title\":\"x\",\"notify\":\"False\"},{\"id\":\"c\",\"title\":\"x\",\"notify\":\"maybe\"}"))
        XCTAssertEqual(store.items.map { $0.raw.bool("notify") }, [true, false, true], "文字列の真偽でない値は既定の true")
    }

    // MARK: 壊れた項目（1件が壊れても、ほかは消さない）

    func testBrokenItemsAreSkippedAndTheRestKept() throws {
        let store = DecisionStore()
        let items = [
            "\"just a string\"",                       // 型違い（オブジェクトでない）
            "42",                                      // 型違い
            "null",                                    // null
            "{\"raw_title\":\"id が無い\"}",           // 欠け
            "{\"id\":null,\"raw_title\":\"null の id\"}",
            "{\"id\":\"\",\"raw_title\":\"空の id\"}",
            "{\"id\":7,\"raw_title\":\"数の id\"}",    // 型違い（文字列でない）→ 空として捨てる
            "{\"id\":[\"x\"],\"raw_title\":\"配列の id\"}",
            body("good1"),
            body("dup"),
            body("dup", kind: "agent_prompt"),         // 同じ id が2つ目: 先のものを残し、後のものは捨てる
            body("good2"),
        ].joined(separator: ",")
        store.applySnapshot(source: "S", machineName: "M", message: try snapshot(items))
        // 並びは id の順（仕様変更。届いた順ではない）
        XCTAssertEqual(store.items.map(\.remoteId), ["dup", "good1", "good2"])
        XCTAssertEqual(store.items.map(\.id), ["S~dup", "S~good1", "S~good2"])
        XCTAssertEqual(store.items.first { $0.remoteId == "dup" }?.raw.string("kind"), "command_approval", "同じ id の2つ目は捨て、1つ目を残す")
    }

    func testBrokenNoticeItemsAreSkippedAndTheRestKept() throws {
        let store = DecisionStore()
        store.applyNotice(source: "S", machineName: "M", message: try notice(
            "[1,2],{\"id\":\"\"},{\"id\":true},{\"id\":\"ok\",\"title\":\"t\"},{\"id\":\"ok\",\"title\":\"dup\"},{\"id\":\"ok2\",\"title\":null}"))
        XCTAssertEqual(store.items.map(\.remoteId), ["ok", "ok2"])
        XCTAssertEqual(store.items.map { $0.raw.string("raw_title") }, ["t", ""])
    }

    func testMissingDecisionsArrayClearsTheSource() throws {
        // Kotlin（optJSONArray ?: JSONArray()）と同じく、配列が無い通は空の一覧として扱う
        let store = DecisionStore()
        store.applySnapshot(source: "S", machineName: "M", message: try snapshot(body("1")))
        store.applySnapshot(source: "S", machineName: "M", message: try json("{\"type\":\"snapshot\"}"))
        XCTAssertEqual(store.items, [])
    }

    // MARK: notice と snapshot の合わせ方

    func testSnapshotAfterNoticeFillsTheBody() throws {
        let store = DecisionStore()
        store.applyNotice(source: "S", machineName: "M", message: try notice("{\"id\":\"1\",\"title\":\"t\"}"))
        XCTAssertTrue(store.items[0].headingOnly)
        store.applySnapshot(source: "S", machineName: "M", message: try snapshot(body("1")))
        XCTAssertFalse(store.items[0].headingOnly)
        XCTAssertEqual(store.items[0].raw.string("raw_body"), "本文 1")
    }

    func testNoticeWhileReadOnlyKeepsTheBodyAndSetsTheFlagOnlyForRetainedItems() throws {
        let store = DecisionStore()
        store.applySnapshot(source: "S", machineName: "M", message: try snapshot(body("keep") + "," + body("gone")))
        store.markReadOnly(source: "S")
        store.applyNotice(source: "S", machineName: "M", message: try notice(
            "{\"id\":\"keep\",\"title\":\"新しい題\",\"notify\":false},{\"id\":\"new\",\"title\":\"新しい\"}"))
        XCTAssertEqual(store.items.map(\.remoteId), ["keep", "new"])
        let kept = store.items[0]
        XCTAssertTrue(kept.readOnly, "閲覧のみで残した本文は、notice で消えない")
        XCTAssertFalse(kept.headingOnly)
        XCTAssertEqual(kept.raw.string("raw_body"), "本文 keep")
        XCTAssertEqual(kept.raw.bool("notify"), false, "notify は届いた値に合わせる")
        let fresh = store.items[1]
        XCTAssertTrue(fresh.headingOnly)
        XCTAssertFalse(fresh.readOnly)
    }

    func testNoticeAfterReadOnlyDoesNotKeepDecisionsThatLeftTheNotice() throws {
        let store = DecisionStore()
        store.applySnapshot(source: "S", machineName: "M", message: try snapshot(body("a") + "," + body("b")))
        store.markReadOnly(source: "S")
        store.applyNotice(source: "S", machineName: "M", message: try notice("{\"id\":\"a\",\"title\":\"t\"}"))
        XCTAssertEqual(store.items.map(\.remoteId), ["a"])
    }

    func testMarkReadOnlyFlagsOnlyUnlockedItems() throws {
        let store = DecisionStore()
        store.applySnapshot(source: "S", machineName: "M", message: try snapshot(body("x")))
        store.applyNotice(source: "T", machineName: "N", message: try notice("{\"id\":\"h\",\"title\":\"見出し\"}"))
        store.markReadOnly(source: "S")
        store.markReadOnly(source: "T")
        XCTAssertEqual(store.items.map(\.readOnly), [true, false], "見出しだけの項目（locked）は閲覧のみにならない")
        XCTAssertEqual(store.items.map(\.headingOnly), [false, true])
    }

    // MARK: lock（中身を捨て、見出しだけにする）

    func testLockKeepsOnlyTheHeadingAndSetsAgentPromptKind() throws {
        let store = DecisionStore()
        store.applySnapshot(source: "S", machineName: "M", message: try snapshot(body("c1", kind: "command_approval")))
        store.lock(source: "S")
        let item = try XCTUnwrap(store.items.first)
        XCTAssertTrue(item.headingOnly)
        XCTAssertFalse(item.readOnly)
        XCTAssertEqual(item.raw.string("kind"), "agent_prompt", "kind が command_approval でも、見出しだけは agent_prompt")
        XCTAssertEqual(item.raw.string("raw_title"), "題 c1")
        XCTAssertEqual(item.raw["options"], .array([]))
        XCTAssertNil(item.raw["raw_body"], "本文を捨てる")
        XCTAssertEqual(item.raw.string("location"), "M｜ws｜pane-1")
        XCTAssertEqual(item.raw.string("id"), "S~c1")
        XCTAssertEqual(item.raw.bool("locked"), true)
        guard case .object(let fields) = item.raw else { return XCTFail("object ではない") }
        XCTAssertEqual(Set(fields.keys), ["id", "source", "raw_title", "kind", "locked", "notify", "location", "options"])
    }

    func testLockedHeadingTitleFallsBackToTheQuestionLabelWhenEmpty() throws {
        let store = DecisionStore()
        store.applySnapshot(source: "S", machineName: "M", message: try snapshot("{\"id\":\"e\",\"raw_title\":\"\",\"kind\":\"command_approval\",\"raw_body\":\"x\"}"))
        store.lock(source: "S")
        let item = try XCTUnwrap(store.items.first)
        XCTAssertEqual(item.raw.string("kind"), "agent_prompt")
        XCTAssertEqual(DecisionPresentation.decisionHeading(title: item.raw.string("raw_title"), body: "", kind: item.raw.string("kind")), "エージェントの質問")
    }

    func testLockOnlyTouchesItsOwnSource() throws {
        let store = DecisionStore()
        store.applySnapshot(source: "S", machineName: "M", message: try snapshot(body("1")))
        store.applySnapshot(source: "T", machineName: "N", message: try snapshot(body("2")))
        store.lock(source: "S")
        XCTAssertEqual(store.items.map(\.headingOnly), [true, false])
        XCTAssertNotNil(store.items[1].raw["raw_body"])
    }

    /// 鍵をかけた見出しの notify は、元の値のまま（無ければ false。Kotlin の optBoolean と同じ）
    func testLockKeepsTheNotifyFlag() throws {
        let store = DecisionStore()
        store.applySnapshot(source: "A", machineName: "a", message: try snapshot(
            #"{"id":"1","notify":true},{"id":"2","notify":false},{"id":"3"},{"id":"4","notify":"TRUE"}"#))
        store.lock(source: "A")
        XCTAssertEqual(store.items.map { $0.raw["notify"] }, [.bool(true), .bool(false), .bool(false), .bool(true)])
    }

    /// まだ一覧の無い PC に鍵・閲覧のみを当てても、後で届いた時の並び順は変わらない
    func testLockAndReadOnlyBeforeTheFirstListDoNotTakeAPlace() throws {
        let store = DecisionStore()
        store.lock(source: "B")
        store.markReadOnly(source: "B")
        store.applySnapshot(source: "A", machineName: "a", message: try snapshot(body("1")))
        store.applySnapshot(source: "B", machineName: "b", message: try snapshot(body("2")))
        XCTAssertEqual(store.items.map(\.id), ["A~1", "B~2"])
    }

    /// 場所は、空の所を区切りごと省く
    func testNoticeOriginSkipsEmptyParts() throws {
        let store = DecisionStore()
        store.applyNotice(source: "A", machineName: "a", message: try notice(
            #"{"id":"1","origin":{"workspace_label":"","pane_id":"p"}},{"id":"2","origin":{"workspace_label":"w","pane_id":""}},{"id":"3","origin":{}}"#))
        XCTAssertEqual(store.items.map { $0.raw.string("location") }, ["a｜p", "a｜w", "a"])
    }

    func testLockOfAnUnknownSourceChangesNothing() throws {
        let store = DecisionStore()
        store.applySnapshot(source: "S", machineName: "M", message: try snapshot(body("1")))
        store.lock(source: "nope")
        store.markReadOnly(source: "nope")
        XCTAssertEqual(store.items.map(\.id), ["S~1"])
        XCTAssertFalse(store.items[0].headingOnly)
    }

    // MARK: remove

    func testRemoveDropsTheSourceAndKeepsTheOthers() throws {
        let store = DecisionStore()
        store.applySnapshot(source: "S", machineName: "M", message: try snapshot(body("1")))
        store.applySnapshot(source: "T", machineName: "N", message: try snapshot(body("2")))
        store.remove(source: "S")
        XCTAssertEqual(store.items.map(\.id), ["T~2"])
        store.lock(source: "S")
        XCTAssertEqual(store.items.map(\.id), ["T~2"], "消えた PC への操作は何も変えない")
    }

    func testRemovedSourceComesBackAtTheEnd() throws {
        let store = DecisionStore()
        store.applySnapshot(source: "S", machineName: "M", message: try snapshot(body("1")))
        store.applySnapshot(source: "T", machineName: "N", message: try snapshot(body("2")))
        store.remove(source: "S")
        store.applySnapshot(source: "S", machineName: "M", message: try snapshot(body("3")))
        XCTAssertEqual(store.items.map(\.id), ["T~2", "S~3"])
    }

    // MARK: 作成時刻（U6 の 3）。PC が送った created_unix_ms だけを、同じ id の間持つ

    /// 判断待ちの id から、その作成時刻を読む（一覧にある項目だけ。外した PC の項目は一覧に無いので、読む前に取っておく）
    private func created(_ store: DecisionStore, _ id: String) -> Int64? {
        store.items.first { $0.id == id }.flatMap { store.createdMs(for: $0) }
    }

    private func noticeWithTime(_ id: String, created: String?) throws -> JSONValue {
        try notice("{\"id\":\"\(id)\",\"title\":\"題 \(id)\",\"notify\":true\(created.map { ",\"created_unix_ms\":\($0)" } ?? "")}")
    }

    func testCreatedTimeIsThePCsNotTheTimeWeReceivedIt() throws {
        let store = DecisionStore(nowMs: { 9_000_000 })   // 受けた時刻（試験の now）と違う値にして、表の値を直に比べる
        store.applyNotice(source: "PC-A", machineName: "m", message: try noticeWithTime("a1", created: "1000"))
        XCTAssertEqual(created(store, "PC-A~a1"), 1_000, "PC の作成時刻を入れる（受けた時刻 9,000,000 ではない）")
    }

    func testCreatedTimeSurvivesSnapshotThenReadOnlyThenNotice() throws {
        let store = DecisionStore(nowMs: { 9_000_000 })
        store.applyNotice(source: "PC-A", machineName: "m", message: try noticeWithTime("a1", created: "1000"))
        store.applySnapshot(source: "PC-A", machineName: "m", message: try snapshot(body("a1")))
        XCTAssertEqual(created(store, "PC-A~a1"), 1_000, "snapshot は時刻を送らない。同じ id の間は、値を変えない")
        store.markReadOnly(source: "PC-A")
        let kept = try XCTUnwrap(store.items.first)
        XCTAssertTrue(kept.readOnly, "閲覧のみに残した直後の状態")
        XCTAssertFalse(kept.headingOnly, "閲覧のみの項目は、鍵の行にしない（直後）")
        XCTAssertEqual(created(store, "PC-A~a1"), 1_000, "閲覧のみに残した直後も時刻は残る")
        store.applyNotice(source: "PC-A", machineName: "m", message: try noticeWithTime("a1", created: "1000"))
        let d = try XCTUnwrap(store.items.first)
        XCTAssertTrue(d.readOnly, "閲覧のみに残した項目は、同じ時刻の notice が重なっても残る")
        XCTAssertFalse(d.headingOnly, "閲覧のみの項目は鍵の行にしない")
        XCTAssertEqual(created(store, "PC-A~a1"), 1_000)
    }

    func testCreatedTimeSurvivesLock() throws {
        let store = DecisionStore(nowMs: { 9_000_000 })
        store.applyNotice(source: "PC-A", machineName: "m", message: try noticeWithTime("a1", created: "1000"))
        store.applySnapshot(source: "PC-A", machineName: "m", message: try snapshot(body("a1")))
        store.lock(source: "PC-A")
        let d = try XCTUnwrap(store.items.first)
        XCTAssertTrue(d.headingOnly)
        XCTAssertEqual(created(store, "PC-A~a1"), 1_000, "鍵をかけても同じ値")
    }

    func testMissingOrInvalidTimeGivesNil() throws {
        // 受けた時刻は 9,000,000。未来は +60,000 まで認める（59秒は通り、61秒は無い物）
        let cases: [(String?, Int64?)] = [(nil, nil), ("0", nil), ("-5", nil), ("\"1000\"", nil), ("9060001", nil), ("9059000", 9_059_000)]
        for (value, expected) in cases {
            let store = DecisionStore(nowMs: { 9_000_000 })
            store.applyNotice(source: "PC-A", machineName: "m", message: try noticeWithTime("a1", created: value))
            XCTAssertEqual(created(store, "PC-A~a1"), expected, "created = \(value ?? "無し")")
        }
    }

    func testIdLeavingTheListDropsTheTimeAndComingBackWithoutTimeGivesNil() throws {
        let store = DecisionStore(nowMs: { 9_000_000 })
        store.applyNotice(source: "PC-A", machineName: "m", message: try noticeWithTime("a1", created: "1000"))
        store.applyNotice(source: "PC-A", machineName: "m", message: try noticeWithTime("a2", created: "2000"))
        store.applySnapshot(source: "PC-A", machineName: "m", message: try snapshot(body("a2")))
        XCTAssertNil(created(store, "PC-A~a1"), "一覧から消えた id は、表からも消す")
        XCTAssertEqual(created(store, "PC-A~a2"), 2_000, "残っている id は同じ値")
        store.applyNotice(source: "PC-A", machineName: "m", message: try noticeWithTime("a1", created: nil))
        XCTAssertNil(created(store, "PC-A~a1"), "時刻の無い同じ id がもう一度来た → nil（古い値は戻らない）")
    }

    func testVanishedIdBackInASnapshotWithoutTimeIsNil() throws {
        let store = DecisionStore(nowMs: { 9_000_000 })
        store.applyNotice(source: "PC-A", machineName: "m", message: try noticeWithTime("a1", created: "1000"))
        store.applySnapshot(source: "PC-A", machineName: "m", message: try snapshot(body("a2")))
        XCTAssertFalse(store.items.contains { $0.id == "PC-A~a1" }, "前提: a1 は一覧から消えた")
        store.applySnapshot(source: "PC-A", machineName: "m", message: try snapshot(body("a1") + "," + body("a2")))
        XCTAssertTrue(store.items.contains { $0.id == "PC-A~a1" }, "前提: a1 は一覧に戻った")
        XCTAssertNil(created(store, "PC-A~a1"), "消えた後に戻った id は、古い時刻を持ち直さない")
    }

    func testRemovingOnePCDropsOnlyItsTimes() throws {
        let store = DecisionStore(nowMs: { 9_000_000 })
        store.applyNotice(source: "PC-A", machineName: "m", message: try noticeWithTime("a1", created: "1000"))
        store.applyNotice(source: "PC-B", machineName: "n", message: try noticeWithTime("b1", created: "2000"))
        store.remove(source: "PC-A")
        XCTAssertNil(created(store, "PC-A~a1"))
        XCTAssertEqual(created(store, "PC-B~b1"), 2_000, "ほかの PC の値は変わらない")
        store.applySnapshot(source: "PC-A", machineName: "m", message: try snapshot(body("a1")))
        XCTAssertTrue(store.items.contains { $0.id == "PC-A~a1" }, "前提: PC-A をもう一度つなぐと、同じ id が一覧に戻る")
        XCTAssertNil(created(store, "PC-A~a1"), "外した PC の時刻は、同じ id で戻っても持ち直さない")
    }

    func testSnapshotAloneGivesNoTime() throws {
        let store = DecisionStore(nowMs: { 9_000_000 })
        store.applySnapshot(source: "PC-A", machineName: "m", message: try snapshot(body("a1")))
        XCTAssertNil(created(store, "PC-A~a1"))
    }

    /// 元の id が結合文字で始まっても、PC を外せば時刻は消える（文字の前方一致で分けない）
    func testRemovingPCDropsTheTimeEvenWhenTheRemoteIdStartsWithACombiningMark() throws {
        let store = DecisionStore(nowMs: { 9_000_000 })
        store.applyNotice(source: "A", machineName: "m", message: try noticeWithTime("\u{301}x", created: "1000"))
        let d = try XCTUnwrap(store.items.first)
        XCTAssertEqual(store.createdMs(for: d), 1_000)
        store.remove(source: "A")
        XCTAssertNil(store.createdMs(for: d), "外した PC の時刻は、結合文字で始まる id でも残らない")
    }
    // MARK: 並び（作成時刻の古い順。届いた順に頼らない）

    private func timedNotice(_ items: [(id: String, created: String?)]) throws -> JSONValue {
        try notice(items.map { "{\"id\":\"\($0.id)\",\"title\":\"題 \($0.id)\",\"notify\":true\($0.created.map { ",\"created_unix_ms\":\($0)" } ?? "")}" }.joined(separator: ","))
    }

    func testSameItemsInAnyArrivalOrderGiveTheSameListOldestFirst() throws {
        let a = DecisionStore(nowMs: { 10_000_000 }), b = DecisionStore(nowMs: { 10_000_000 })
        a.applyNotice(source: "S", machineName: "m", message: try timedNotice([("c", "3000"), ("a", "1000"), ("b", "2000")]))
        b.applyNotice(source: "S", machineName: "m", message: try timedNotice([("b", "2000"), ("c", "3000"), ("a", "1000")]))
        XCTAssertEqual(a.items.map(\.remoteId), ["a", "b", "c"], "作成時刻の古い順")
        XCTAssertEqual(b.items.map(\.remoteId), ["a", "b", "c"], "届いた順が違っても、同じ並び")
    }

    func testSnapshotInReverseOrderAfterNoticeKeepsTheOrder() throws {
        let store = DecisionStore(nowMs: { 10_000_000 })
        store.applyNotice(source: "S", machineName: "m", message: try timedNotice([("a", "1000"), ("b", "2000"), ("c", "3000")]))
        store.applySnapshot(source: "S", machineName: "m", message: try snapshot("{\"id\":\"c\",\"raw_title\":\"t\"},{\"id\":\"b\",\"raw_title\":\"t\"},{\"id\":\"a\",\"raw_title\":\"t\"}"))
        XCTAssertEqual(store.items.map(\.remoteId), ["a", "b", "c"], "全部の送り直しで、並びが変わらない")
    }

    func testNewItemAppendsAtTheEndAndOldRowsKeepTheirPlace() throws {
        let store = DecisionStore(nowMs: { 10_000_000 })
        store.applyNotice(source: "S", machineName: "m", message: try timedNotice([("a", "1000"), ("b", "2000")]))
        store.applyNotice(source: "S", machineName: "m", message: try timedNotice([("a", "1000"), ("b", "2000"), ("c", "5000")]))
        XCTAssertEqual(store.items.map(\.remoteId), ["a", "b", "c"], "新しい1件は最後に付き、前からの行は動かない")
    }

    func testItemsWithoutTimeGoLastAndSameTimeOrdersByIdThenNoTimeByIdAgain() throws {
        let store = DecisionStore(nowMs: { 10_000_000 })
        store.applyNotice(source: "S", machineName: "m", message: try timedNotice([("y", nil), ("t2", "1000"), ("x", nil), ("t1", "1000")]))
        XCTAssertEqual(store.items.map(\.remoteId), ["t1", "t2", "x", "y"], "時刻のある物が先（同じ時刻は id の順）、無い物は後ろ（id の順）")
    }

    /// 時刻順と id 順が逆になる入力: 古い時刻（1000）の id（z）は、id では後ろになる。時刻を比べなければ、この試験が落ちる
    func testOlderTimeComesFirstEvenWhenItsIdIsLater() throws {
        let store = DecisionStore(nowMs: { 10_000_000 })
        store.applyNotice(source: "S", machineName: "m", message: try timedNotice([("a", nil), ("b", "2000"), ("z", "1000")]))
        XCTAssertEqual(store.items.map(\.remoteId), ["z", "b", "a"], "時刻の古い順（z の id は最後だが、時刻が一番古い）。時刻の無い物は最後")
    }

    func testPCGroupsKeepTheirOrderAndAreNotMixed() throws {
        let store = DecisionStore(nowMs: { 10_000_000 })
        store.applyNotice(source: "A", machineName: "m", message: try timedNotice([("a2", "2000"), ("a1", "1000")]))
        store.applyNotice(source: "B", machineName: "n", message: try timedNotice([("b", "500")]))
        XCTAssertEqual(store.items.map(\.id), ["A~a1", "A~a2", "B~b"], "PC のまとまりは初めて入れた順。その中を時刻で並べる")
    }
}
