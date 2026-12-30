import XCTest
@testable import IkesuCore

final class TerminalGeometryTests: XCTestCase {
    private typealias G = TerminalGeometry
    private let cell = G.Size(width: 8, height: 16)

    func testLandscapeWithKeyboardKeepsTenRowsAndTopLeft() {
        // 横向きの iPhone でキーボードが出た広さ: 1 行しか残らないが、打てるので小さすぎない
        let l = G.layout(bounds: G.Size(width: 852, height: 26), cell: cell)
        XCTAssertFalse(l.tooSmall)
        XCTAssertEqual(l.rows, 10)
        XCTAssertEqual(l.terminalSize.height, 160)
        XCTAssertEqual(l.cols, 106)
        XCTAssertEqual(l.terminalSize.width, 848)
    }

    func testTinyWindowReportsMinimumGridAndStillTooSmall() {
        // 小さすぎる広さでも、報告する列・行は下限（20・10）に丸めた値
        let tiny = G.layout(bounds: G.Size(width: 10, height: 5), cell: cell)
        XCTAssertTrue(tiny.tooSmall)
        XCTAssertEqual(tiny.cols, 20)
        XCTAssertEqual(tiny.rows, 10)
    }

    func testTooNarrowIsTooSmall() {
        // 18 列しか入らない（20 列に足りない）
        XCTAssertTrue(G.layout(bounds: G.Size(width: 150, height: 400), cell: cell).tooSmall)
        // 20 列ちょうどは表示できる
        XCTAssertFalse(G.layout(bounds: G.Size(width: 160, height: 400), cell: cell).tooSmall)
        // 20 列の1 pt 手前は足りない
        XCTAssertTrue(G.layout(bounds: G.Size(width: 159.9, height: 400), cell: cell).tooSmall)
    }

    func testNotOneRowIsTooSmall() {
        XCTAssertTrue(G.layout(bounds: G.Size(width: 800, height: 10), cell: cell).tooSmall)
        // 1 行ちょうどは入る
        let oneRow = G.layout(bounds: G.Size(width: 800, height: 16), cell: cell)
        XCTAssertFalse(oneRow.tooSmall)
        XCTAssertEqual(oneRow.rows, 10)
    }

    func testRowsAreClampedToTwoHundredAndColsToThreeHundred() {
        let big = G.layout(bounds: G.Size(width: 4000, height: 3000), cell: cell)
        XCTAssertEqual(big.cols, 300)
        XCTAssertEqual(big.rows, 187)
        let huge = G.layout(bounds: G.Size(width: 4000, height: 6000), cell: cell)
        XCTAssertEqual(huge.rows, 200)
        XCTAssertEqual(huge.terminalSize.width, 300 * 8)
        XCTAssertEqual(huge.terminalSize.height, 200 * 16)
    }

    func testRowsUpperLimitExactAndOneOver() {
        // 200 行ちょうど（3200 pt）と 201 行（上限の1超え）
        XCTAssertEqual(G.layout(bounds: G.Size(width: 800, height: 3200), cell: cell).rows, 200)
        XCTAssertEqual(G.layout(bounds: G.Size(width: 800, height: 3216), cell: cell).rows, 200)
        XCTAssertEqual(G.layout(bounds: G.Size(width: 800, height: 3216), cell: cell).terminalSize.height, 3200)
    }

    func testColsUpperLimitExactAndOneOver() {
        // 300 列ちょうどと 301 列（上限の1超え）
        XCTAssertEqual(G.layout(bounds: G.Size(width: 2400, height: 400), cell: cell).cols, 300)
        XCTAssertEqual(G.layout(bounds: G.Size(width: 2408, height: 400), cell: cell).cols, 300)
    }

    func testCellAtIsOneBased() {
        let p1 = G.cellAt(x: 4, y: 5, cell: cell, cols: 106, rows: 10)
        XCTAssertEqual(p1?.col, 1)
        XCTAssertEqual(p1?.row, 1)
        let p2 = G.cellAt(x: 12, y: 20, cell: cell, cols: 106, rows: 10)
        XCTAssertEqual(p2?.col, 2)
        XCTAssertEqual(p2?.row, 2)
    }

    func testCellAtMarginIsNilAndEdges() {
        // 列 106 の右端の外（余白）と、行 10 の下の外
        XCTAssertNil(G.cellAt(x: 848, y: 0, cell: cell, cols: 106, rows: 10))
        XCTAssertNil(G.cellAt(x: 0, y: 160, cell: cell, cols: 106, rows: 10))
        // 最後の列・行の内側は入る
        XCTAssertEqual(G.cellAt(x: 847.9, y: 159.9, cell: cell, cols: 106, rows: 10)?.col, 106)
        XCTAssertEqual(G.cellAt(x: 847.9, y: 159.9, cell: cell, cols: 106, rows: 10)?.row, 10)
        XCTAssertNil(G.cellAt(x: -1, y: 0, cell: cell, cols: 106, rows: 10))
        XCTAssertNil(G.cellAt(x: 0, y: -0.5, cell: cell, cols: 106, rows: 10))
    }

    func testMoveCellKeepsThePlaceWhenTheScreenGrows() {
        let moved = G.moveCell((col: 20, row: 20), from: (cols: 80, rows: 24), to: (cols: 80, rows: 48))
        XCTAssertEqual(moved.col, 20, "列の数が同じなら、列は変わらない")
        XCTAssertEqual(moved.row, 40)
        let back = G.moveCell(moved, from: (cols: 80, rows: 48), to: (cols: 80, rows: 24))
        XCTAssertEqual(back.row, 20, "戻せば、元の行")
    }

    /// 上下・左右に分けたペインのどちらを押していても、大きさが変わった後も同じペインの中（境目から2マス離れていれば）
    func testMoveCellStaysInTheSamePane() {
        for (old, new) in [(12, 40), (20, 44), (24, 24), (44, 20)] {
            for share in [0.3, 0.5, 0.7] {
                // 端の決まった行（上 2・下 1）を除いた所を、share の割合で分けた境目
                func edge(_ rows: Int) -> Double { 2 + Double(rows - 3) * share }
                for at in 1...old where abs(Double(at) - edge(old)) >= 2 {
                    let now = G.moveCell((col: at, row: at), from: (cols: old, rows: old), to: (cols: new, rows: new))
                    XCTAssertEqual(Double(now.row) > edge(new), Double(at) > edge(old), "\(at)行目 \(old)→\(new) 境目 \(share)")
                    XCTAssertEqual(now.col, now.row, "列も同じ決まり")
                }
            }
        }
    }

    func testMoveCellStaysInsideTheScreen() {
        XCTAssertEqual(G.moveCell((col: 1, row: 1), from: (cols: 80, rows: 48), to: (cols: 20, rows: 10)).row, 1)
        XCTAssertEqual(G.moveCell((col: 80, row: 48), from: (cols: 80, rows: 48), to: (cols: 20, rows: 10)).col, 20)
        XCTAssertEqual(G.moveCell((col: 5, row: 40), from: (cols: 80, rows: 24), to: (cols: 80, rows: 48)).row, 40, "先に広がった所を押していたら、そのまま")
        XCTAssertEqual(G.moveCell((col: 5, row: 40), from: (cols: 80, rows: 24), to: (cols: 80, rows: 30)).row, 30, "外へは出さない")
    }

    func testCellSizeChangedOnlyWhenDifferent() {
        XCTAssertFalse(G.cellSizeChanged(old: cell, new: cell))
        XCTAssertTrue(G.cellSizeChanged(old: cell, new: G.Size(width: 8, height: 17)))
        XCTAssertTrue(G.cellSizeChanged(old: cell, new: G.Size(width: 9, height: 16)))
    }

    func testZeroCellCannotBeDisplayedOrHit() {
        XCTAssertTrue(G.layout(bounds: G.Size(width: 800, height: 400), cell: G.Size(width: 8, height: 0)).tooSmall)
        XCTAssertTrue(G.layout(bounds: G.Size(width: 800, height: 400), cell: G.Size(width: 0, height: 16)).tooSmall)
        XCTAssertNil(G.cellAt(x: 1, y: 1, cell: G.Size(width: 8, height: 0), cols: 20, rows: 10))
    }

    func testClampFontToSevenAndTwentyEight() {
        XCTAssertEqual(G.clampFont(6.9), 7)
        XCTAssertEqual(G.clampFont(7), 7)
        XCTAssertEqual(G.clampFont(13), 13)
        XCTAssertEqual(G.clampFont(28), 28)
        XCTAssertEqual(G.clampFont(28.1), 28)
    }
}
