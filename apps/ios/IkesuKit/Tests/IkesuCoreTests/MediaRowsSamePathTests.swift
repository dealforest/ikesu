import Foundation
@testable import IkesuCore
import IkesuProtocol
import XCTest

// 判断待ちのメディアの行（MediaRows.rows）で、文字の並びの違う名前を同じと見ないこと。
// 入力は MediaLinkSamePathTests と同じ（合成済みの é と、e＋結合アクセント）。
final class MediaRowsSamePathTests: XCTestCase {
    private let precomposed = "/tmp/caf\u{E9}.png"
    private let decomposed = "/tmp/cafe\u{301}.png"

    private func rows(item: [String: JSONValue]) -> [MediaRow] {
        MediaRows.rows(item: .object(item), remoteId: "r1", cached: { _ in nil }, now: Date(timeIntervalSince1970: 0))
    }

    func testBothSpellingsInBodyGiveTwoRowsWithDifferentIDs() {
        let body = precomposed + "\n" + decomposed
        let got = rows(item: ["body": .string(body), "title": .string(""), "kind": .string("")])
        XCTAssertEqual(got.count, 2, "正準等価でも、並びが違うなら別の行")
        XCTAssertNotEqual(got[0].id, got[1].id, "行の id も別")
        XCTAssertEqual(got.map { $0.name.utf16.count }, [precomposed.split(separator: "/").last!.utf16.count, decomposed.split(separator: "/").last!.utf16.count])
    }

    func testMediaItemNameDoesNotHideTheOtherSpelling() {
        // 判断待ちの項目の名前（é）と、本文の別の並び（e＋結合）は、別の行として両方出る
        let item: [String: JSONValue] = [
            "media_items": .array([.object(["key": .string("k1"), "name": .string("café.png"), "kind": .string("image")])]),
            "body": .string(decomposed),
        ]
        let got = rows(item: item)
        XCTAssertEqual(got.count, 2)
        XCTAssertEqual(got[0].id, "k1")
    }

    func testSameSpellingStillCollapsesToOneRow() {
        let got = rows(item: ["body": .string(precomposed + "\n" + precomposed), "title": .string(""), "kind": .string("")])
        XCTAssertEqual(got.count, 1, "同じ並びの同じパスは1つ")
    }

    func testASCIIPathAndKeyKeepTheirIDsAndPercentIsEscaped() {
        XCTAssertEqual(MediaRows.rowID("/tmp/a.png"), "/tmp/a.png")
        XCTAssertEqual(MediaRows.rowID("key-1_x"), "key-1_x")
        XCTAssertEqual(MediaRows.rowID("a%41"), "a%2541", "% を逃がすので、%41 と A は別の id")
        XCTAssertEqual(MediaRows.rowID(precomposed), "/tmp/caf%C3%A9.png")
        XCTAssertEqual(MediaRows.rowID(decomposed), "/tmp/cafe%CC%81.png")
        XCTAssertNotEqual(MediaRows.rowID(precomposed), MediaRows.rowID(decomposed))
    }
}
