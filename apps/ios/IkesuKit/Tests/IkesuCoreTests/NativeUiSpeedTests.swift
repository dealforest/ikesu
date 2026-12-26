import Foundation
import IkesuCore
import IkesuProtocol
import XCTest

// メニュー（NativeMenu）の重さの試験。結果の正しさは NativeUiTests が確かめる。ここは、大きな合図が1秒以内に済むこと。
final class NativeUiSpeedTests: XCTestCase {
    /// kind "menu" の合図（題・行）
    private func menuSignal(title: String, rows: [JSONValue]) -> JSONValue {
        .object(["kind": .string("menu"), "title": .string(title), "items": .array(rows), "sel": .int(0), "filterable": .bool(true)])
    }

    private func row(_ label: String, detail: String = "") -> JSONValue {
        .object(["label": .string(label), "detail": .string(detail)])
    }

    // 約1 MB の合図（a が続くラベル）と、検索語 aaa…b（5,000 字）の絞り込み → 1秒以内に空
    func testFilteringAMegabyteLabelAgainstALongNearMatchIsFast() throws {
        let label = String(repeating: "a", count: 1_000_000)
        let menu = try XCTUnwrap(NativeMenu.decode(menuSignal(title: "t", rows: [row(label)])))
        let query = String(repeating: "a", count: 4_999) + "b"
        let start = ContinuousClock.now
        let hits = menu.filtered(query)
        let elapsed = ContinuousClock.now - start
        XCTAssertLessThan(elapsed, .seconds(1))
        XCTAssertEqual(hits, [], "検索語の b が無いので、一致しない")
        // 正しく一致する時も、同じく速い（末尾の b まであるラベル）
        let hit = try XCTUnwrap(NativeMenu.decode(menuSignal(title: "t", rows: [row(String(repeating: "a", count: 1_000_000) + "b")])))
        XCTAssertEqual(hit.filtered(query).map { $0.index }, [0])
    }

    // 長い題名（50万字）＋1万行: row(for:from:) と sameRows の2つの道が、どちらも1秒以内
    func testLongTitleWithTenThousandRowsIsFastOnBothPaths() throws {
        let title = String(repeating: "題", count: 500_000)
        let rows = (0..<10_000).map { row("r\($0)", detail: "d\($0)") }
        let current = try XCTUnwrap(NativeMenu.decode(menuSignal(title: title, rows: rows)))
        // 同じ中身を、別に作った一覧（記憶の場所は別）
        let previous = try XCTUnwrap(NativeMenu.decode(menuSignal(title: title, rows: rows)))
        let item = previous.items[9_999]

        // 行が同じ並び: 番号で決まる
        let start = ContinuousClock.now
        XCTAssertEqual(current.row(for: item, from: previous), 9_999)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))

        // 行の並びが違う（1行の詳細だけ違う）: 中身で決める
        var changed = rows
        changed[0] = row("r0", detail: "changed")
        let other = try XCTUnwrap(NativeMenu.decode(menuSignal(title: title, rows: changed)))
        let start2 = ContinuousClock.now
        XCTAssertEqual(other.row(for: item, from: previous), 9_999, "題名は同じ。詳細で1つに決まる")
        XCTAssertLessThan(ContinuousClock.now - start2, .seconds(1))
    }

    // 行ごとに題名の違う一覧（合図からは作られないが、型としては作れる）でも、行の題名どうしで決める
    func testRowsWithTheirOwnTitlesAreMatchedByRowTitle() {
        func item(_ title: String, _ index: Int) -> NativeMenuItem {
            NativeMenuItem(title: title, label: "a", detail: "", separator: false, disabled: false, index: index)
        }
        let old = NativeMenu(title: "menu", items: [item("x", 0), item("y", 1)], selected: 0, filterable: false)
        let new = NativeMenu(title: "menu", items: [item("z", 0), item("y", 1), item("x", 2)], selected: 0, filterable: false)
        XCTAssertEqual(new.row(for: old.items[0], from: old), 2)
        XCTAssertEqual(new.row(for: old.items[1], from: old), 1)
    }

    // 部分一致: a と b だけの、長さ 7 までの全部の検索語と、長さ 9 までの全部のラベルで、標準の探し方と同じ
    func testFilterMatchesPlainSearchForAllShortABStrings() {
        func all(upTo n: Int) -> [String] {
            (1...n).flatMap { len in (0..<(1 << len)).map { bits in String((0..<len).map { bits >> $0 & 1 == 0 ? "a" : "b" }) } }
        }
        let labels = all(upTo: 9)
        let menu = NativeMenu(title: "t", items: labels.enumerated().map {
            NativeMenuItem(title: "t", label: $1, detail: "", separator: false, disabled: false, index: $0)
        }, selected: 0, filterable: true)
        // 途中まで合って外れた後に、2字ぶん戻って続ける場合（全部の組み合わせで試すには長い）
        let long = NativeMenu(title: "t", items: [NativeMenuItem(title: "t", label: "aabaaabaaaa", detail: "", separator: false, disabled: false, index: 0)], selected: 0, filterable: true)
        XCTAssertEqual(long.filtered("aabaaaa").map(\.index), [0])
        for query in all(upTo: 7) {
            let q = Array(query.utf8)
            let expected = labels.indices.filter { i in
                let t = Array(labels[i].utf8)
                return t.count >= q.count && (0...(t.count - q.count)).contains { t[$0..<($0 + q.count)].elementsEqual(q) }
            }
            XCTAssertEqual(menu.filtered(query).map(\.index), expected, query)
        }
    }
}
