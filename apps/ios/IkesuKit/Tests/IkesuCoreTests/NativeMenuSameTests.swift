import IkesuCore
import XCTest

// NativeMenu.sameExceptSelection（出し直しかどうかの判定）の試験。選んでいる行以外の、題名・行（題・ラベル・詳細・状態・番号・区切り・無効）・絞り込みの印を比べる。
final class NativeMenuSameTests: XCTestCase {
    private func item(_ label: String, index: Int, status: String = "", separator: Bool = false, disabled: Bool = false, title: String = "題") -> NativeMenuItem {
        NativeMenuItem(title: title, label: label, detail: "", status: status, separator: separator, disabled: disabled, index: index)
    }

    private func menu(title: String = "題", items: [NativeMenuItem]? = nil, selected: Int = 0, filterable: Bool = false) -> NativeMenu {
        NativeMenu(title: title, items: items ?? [item("a", index: 0, title: title), item("b", index: 1, title: title)],
                   selected: selected, filterable: filterable)
    }

    func testOnlySelectionDiffersIsSame() {
        XCTAssertTrue(menu(selected: 0).sameExceptSelection(as: menu(selected: 1)))
    }

    func testTitleLabelStatusIndexFilterableAndFlagsEachMakeItDifferent() {
        let base = menu()
        XCTAssertFalse(base.sameExceptSelection(as: menu(title: "別")), "題名")
        XCTAssertFalse(base.sameExceptSelection(as: menu(items: [item("a", index: 0), item("c", index: 1)])), "ラベル")
        XCTAssertFalse(base.sameExceptSelection(as: menu(items: [item("a", index: 0, status: "run"), item("b", index: 1)])), "状態")
        XCTAssertFalse(base.sameExceptSelection(as: menu(items: [item("a", index: 0), item("b", index: 2)])), "番号")
        XCTAssertFalse(base.sameExceptSelection(as: menu(items: [item("a", index: 0, separator: true), item("b", index: 1)])), "区切り")
        XCTAssertFalse(base.sameExceptSelection(as: menu(items: [item("a", index: 0, disabled: true), item("b", index: 1)])), "無効")
        XCTAssertFalse(base.sameExceptSelection(as: menu(filterable: true)), "絞り込みの印")
        XCTAssertFalse(base.sameExceptSelection(as: menu(items: [item("a", index: 0)])), "行の数")
    }

    func testTitlesCompareAsScalarsNotCanonicalEquivalents() {
        // 正準等価だけの違い（合成済みの é と e＋結合）は、違うと見る（自動の == とは違う）
        let precomposed = "caf\u{E9}"
        let decomposed = "cafe\u{301}"
        XCTAssertTrue(precomposed == decomposed, "前提: Swift の == は同じと見る")
        XCTAssertFalse(menu(title: precomposed).sameExceptSelection(as: menu(title: decomposed)))
    }

    func testEqualityLooksAtSelectionAndAtScalars() {
        XCTAssertTrue(menu(selected: 1) == menu(selected: 1))
        XCTAssertFalse(menu(selected: 0) == menu(selected: 1), "選んでいる行")
        XCTAssertFalse(menu() == menu(filterable: true))
        XCTAssertFalse(menu(title: "caf\u{E9}") == menu(title: "cafe\u{301}"), "正準等価だけの違いも、違うと見る")
    }

    /// 長い題名 × たくさんの行でも、== が行ごとに題名を比べ直さない（@Observable は、値を入れるたびに == を呼ぶ）
    func testEqualityOfTwoLongTitledMenusIsFast() {
        func make() -> NativeMenu {   // 毎回、別の保存の題名を作る（同じ保存だと、比べずに済んでしまう）
            let title = String(repeating: "t", count: 1_000_000)
            return menu(title: title, items: (0..<100_000).map { item("r", index: $0, title: title) })
        }
        let a = make(), b = make()
        let start = ContinuousClock.now
        XCTAssertTrue(a == b)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
    }
}
