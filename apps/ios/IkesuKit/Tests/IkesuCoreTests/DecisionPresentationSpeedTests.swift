import Foundation
import IkesuCore
import IkesuProtocol
import XCTest

// 判断待ちの比較（sameForDisplay・optionRows）の重さの試験。結果の正しさは DecisionPresentationTests が確かめる。
// 結合文字の違うキー（é と e＋結合）は、別のキーとして比べる（Kotlin の文字列の比べ方）。
final class DecisionPresentationSpeedTests: XCTestCase {
    private func bigObject(_ n: Int, reversed: Bool = false) -> JSONValue {
        let keys = reversed ? Array((0..<n).reversed()) : Array(0..<n)
        return .object(Dictionary(uniqueKeysWithValues: keys.map { ("k\($0)", JSONValue.int(Int64($0))) }))
    }

    // 2万キーの同じオブジェクトの比較 → 1秒以内（同じ中身・順を変えた物は同じ、値が1つ違えば違う）
    func testComparingTwentyThousandKeyObjectsIsFast() {
        let a = bigObject(20_000)
        let b = bigObject(20_000, reversed: true)
        var changed = bigObject(20_000)
        if case .object(var fields) = changed {
            fields["k19999"] = .int(-1)
            changed = .object(fields)
        }
        let start = ContinuousClock.now
        XCTAssertTrue(DecisionPresentation.sameForDisplay([a], [b]))
        XCTAssertFalse(DecisionPresentation.sameForDisplay([a], [changed]))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
    }

    // 結合文字の違うキーは、同じキーと見ない（添字で引いても、UTF-16 で確かめる）
    func testKeysThatDifferOnlyByCombiningMarksAreDifferent() {
        let precomposed: JSONValue = .object(["caf\u{E9}": .int(1)])
        let decomposed: JSONValue = .object(["cafe\u{301}": .int(1)])
        XCTAssertFalse(DecisionPresentation.sameForDisplay([precomposed], [decomposed]))
        XCTAssertTrue(DecisionPresentation.sameForDisplay([precomposed], [.object(["caf\u{E9}": .int(1)])]))
    }

    private func options(_ n: Int, group: String = "") -> JSONValue {
        .object([
            "multi_select": .bool(true),
            "options": .array((0..<n).map { i in
                .object(["id": .string("o\(i)"), "label": .string("L\(i)"), "group": .string(group)])
            }),
        ])
    }

    // 2万の選択肢を全部選んだ一覧 → 1秒以内（組ごとも同じ）
    func testOptionRowsWithTwentyThousandSelectedOptionsIsFast() {
        let ids = (0..<20_000).map { "o\($0)" }
        let start = ContinuousClock.now
        let rows = DecisionPresentation.optionRows(item: options(20_000), selected: ids, groupChoice: [:])
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        XCTAssertEqual(rows.count, 20_000)
        XCTAssertTrue(rows.allSatisfy { $0.checked })
    }

    func testOptionRowsOfOneGroupWithTwentyThousandMembersIsFast() {
        let ids = (0..<20_000).map { "o\($0)" }
        let start = ContinuousClock.now
        let rows = DecisionPresentation.optionRows(item: options(20_000, group: "g"), selected: ids, groupChoice: ["g": "o5"])
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        XCTAssertEqual(rows.count, 1, "同じ組は1つの行")
        XCTAssertEqual(rows.first?.id, "o0", "選んだ物（先頭から探して最初の物）")
        XCTAssertTrue(rows.first?.checked ?? false)
    }
}
