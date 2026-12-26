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

    func testTenOrMoreItemsWithTheSameTimeKeepTheirOrder() throws {
        let store = DecisionStore()
        let ids = (1...12).map { "item\($0)" }
        let items = ids.map { "{\"id\":\"\($0)\",\"raw_title\":\"t\",\"created_unix_ms\":1000,\"notify\":true}" }.joined(separator: ",")
        store.applySnapshot(source: "S", machineName: "m", message: try snapshot(items))
        XCTAssertEqual(store.items.map(\.remoteId), ids)
        store.applyNotice(source: "S", machineName: "m", message: try notice(items))
        XCTAssertEqual(store.items.map(\.remoteId), ids)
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
        XCTAssertEqual(store.items.map { $0.raw.string("location") }, ["M｜ws-only", "M", "M", "M"])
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
        XCTAssertEqual(store.items.map(\.remoteId), ["good1", "dup", "good2"])
        XCTAssertEqual(store.items.map(\.id), ["S~good1", "S~dup", "S~good2"])
        XCTAssertEqual(store.items[1].raw.string("kind"), "command_approval", "同じ id の2つ目は捨て、1つ目を残す")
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
}

