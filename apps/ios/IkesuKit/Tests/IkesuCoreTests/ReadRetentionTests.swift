import Foundation
import IkesuCore
import IkesuProtocol
import XCTest

// Kotlin の ReadRetentionTest.kt の移し替え（期待値は同じ）と、足した所の試験。
final class ReadRetentionTests: XCTestCase {
    private func json(_ text: String) throws -> JSONValue {
        try JSONValue(parsing: Data(text.utf8))
    }

    func testRetainsTextWhenForegroundAndOperableOtherwiseLocks() {
        XCTAssertEqual(ReadRetentionPolicy.onTransportLost(inForeground: true, wasOperable: true), .softRetain)
        XCTAssertEqual(ReadRetentionPolicy.onTransportLost(inForeground: false, wasOperable: true), .hardLock)
        XCTAssertEqual(ReadRetentionPolicy.onTransportLost(inForeground: true, wasOperable: false), .hardLock)
        XCTAssertEqual(ReadRetentionPolicy.onTransportLost(inForeground: false, wasOperable: false), .hardLock)
    }

    func testMergeNoticePreservesUnlockedBodyWhileRemovingResolvedDecisions() throws {
        let current = [
            try json(#"{"id":"pc~d1","raw_title":"報告1","body":"詳しい本文","locked":false}"#),
            try json(#"{"id":"pc~d2","raw_title":"完了済み","body":"消える","locked":false}"#),
        ]
        let notice = [
            try json(#"{"id":"pc~d1","raw_title":"報告1","locked":true,"notify":false}"#),
            try json(#"{"id":"pc~d3","raw_title":"新規","locked":true,"notify":true}"#),
        ]

        let merged = ReadRetentionPolicy.mergeNoticePreservingReadOnly(current: current, incomingNoticeItems: notice)
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].string("id"), "pc~d1")
        XCTAssertEqual(merged[0].string("body"), "詳しい本文")
        XCTAssertEqual(merged[0].bool("locked"), false)
        XCTAssertEqual(merged[0].bool("offline_readonly"), true)
        XCTAssertEqual(merged[0].bool("notify"), false)

        XCTAssertEqual(merged[1].string("id"), "pc~d3")
        XCTAssertEqual(merged[1].bool("locked"), true)
    }

    func testMergeNoticeWithNothingRetainedReturnsTheNoticeAsItIs() throws {
        // 残すものが無ければ、届いた notice の並びを、そのまま返す（非オブジェクトも含めて）。
        let notice = [try json(#"{"id":"x","locked":true}"#), .int(5)]
        XCTAssertEqual(ReadRetentionPolicy.mergeNoticePreservingReadOnly(current: [], incomingNoticeItems: notice), notice)
        // 鍵のかかった項目だけでも、残すものは無い。
        let lockedOnly = [try json(#"{"id":"x","locked":true}"#)]
        XCTAssertEqual(ReadRetentionPolicy.mergeNoticePreservingReadOnly(current: lockedOnly, incomingNoticeItems: notice), notice)
    }

    func testMergeNoticeDropsNonObjectsAndDefaultsNotifyToTrue() throws {
        // 残した項目の notify は、届いた項目に無ければ残した方の値、それも無ければ true。
        let current = [try json(#"{"id":"k","locked":false}"#), .string("壊れた"), try json(#"{"locked":false}"#)]
        let notice = [.string("壊れた"), try json(#"{"id":"k","locked":true}"#), try json(#"{"id":"n","locked":true,"notify":"yes"}"#)]
        let merged = ReadRetentionPolicy.mergeNoticePreservingReadOnly(current: current, incomingNoticeItems: notice)
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].string("id"), "k")
        XCTAssertEqual(merged[0].bool("offline_readonly"), true)
        XCTAssertEqual(merged[0].bool("notify"), true)
        XCTAssertEqual(merged[1].string("id"), "n")
        XCTAssertEqual(merged[1].bool("locked"), true)
        XCTAssertNil(merged[1]["offline_readonly"])
    }

    func testMergeNoticeKeepsTheRetainedFlagWhenTheNoticeHasNone() throws {
        let current = [try json(#"{"id":"k","locked":false,"notify":false}"#)]
        let merged = ReadRetentionPolicy.mergeNoticePreservingReadOnly(current: current, incomingNoticeItems: [try json(#"{"id":"k","locked":true}"#)])
        XCTAssertEqual(merged.map { $0["notify"] }, [.bool(false)])
    }

    func testMergeNoticeTakesTheNoticeFlagWhenItIsThere() throws {
        // 届いた notify が bool なら、それを使う（残した方の値より優先）。
        let current = [try json(#"{"id":"k","locked":false,"notify":true}"#)]
        let notice = [try json(#"{"id":"k","locked":true,"notify":false}"#)]
        let merged = ReadRetentionPolicy.mergeNoticePreservingReadOnly(current: current, incomingNoticeItems: notice)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].bool("notify"), false)
        XCTAssertEqual(merged[0].bool("locked"), false)
    }

    func testMarkOfflineReadOnlyMarksOnlyUnlockedObjects() throws {
        let items: [JSONValue] = [
            try json(#"{"id":"a","locked":false}"#),
            try json(#"{"id":"b","locked":true}"#),
            try json(#"{"id":"c"}"#),
            .int(9),
        ]
        let out = ReadRetentionPolicy.markOfflineReadOnly(items)
        // オブジェクトでないもの（9）は捨てる。鍵のかかった項目は残すが、印は付けない。
        XCTAssertEqual(out.count, 3)
        XCTAssertEqual(out[0].string("id"), "a")
        XCTAssertEqual(out[0].bool("offline_readonly"), true)
        XCTAssertEqual(out[1].string("id"), "b")
        XCTAssertNil(out[1]["offline_readonly"])
        XCTAssertEqual(out[2].string("id"), "c")
        XCTAssertEqual(out[2].bool("offline_readonly"), true)
        XCTAssertEqual(ReadRetentionPolicy.markOfflineReadOnly([try json(#"{"id":"b","locked":true}"#)]),
                       [try json(#"{"id":"b","locked":true}"#)])
    }

    func testRetainedIdsAreComparedByCodeUnits() throws {
        // id が見た目だけ同じ（é と e＋結合記号）なら、残した項目とは別。届いた notice の項目をそのまま使う。
        let current = [try JSONValue(parsing: Data(#"{"id":"é","locked":false,"body":"残す"}"#.utf8))]
        let notice = [try JSONValue(parsing: Data(#"{"id":"e\u0301","locked":true}"#.utf8))]
        let merged = ReadRetentionPolicy.mergeNoticePreservingReadOnly(current: current, incomingNoticeItems: notice)
        XCTAssertEqual(merged, notice)
    }
}
