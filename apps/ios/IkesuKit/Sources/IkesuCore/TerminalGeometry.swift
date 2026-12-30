public enum TerminalGeometry {
    public struct Size: Equatable, Sendable { public var width: Double; public var height: Double; public init(width: Double, height: Double) { self.width = width; self.height = height } }
    /// 縦が 10 行に足りないだけでは tooSmall にしない（K/ScreenActivity.kt:1297-1298, 1315-1316 は rows を 10〜200 に丸めて送る。横向きの iPhone でキーボードを出しても打てる）。
    /// rows は 10 に丸め、terminalSize の高さは 10 行ぶん（使える広さより高い）。置く所は、いつも左上（下がはみ出して隠れる。Android と同じ）。
    /// tooSmall は2つだけ: 20 列に足りない・1 行も入らない（使える高さ < セルの高さ）
    public struct Layout: Equatable, Sendable { public let terminalSize: Size; public let cols: Int; public let rows: Int; public let tooSmall: Bool }

    private static let minCols = 20, maxCols = 300, minRows = 10, maxRows = 200
    /// 文字の大きさの下限・上限（設定の「−」「＋」の止まる所も、この値を使う）
    public static let minFont = 7.0, maxFont = 28.0

    /// 使える広さ（bounds）と、1 セルの大きさから、端末の列・行と部品の大きさを決める。
    /// cell が 0 以下のときは、大きさを決められないので tooSmall にする。
    public static func layout(bounds: Size, cell: Size) -> Layout {
        guard cell.width > 0, cell.height > 0, bounds.width.isFinite, bounds.height.isFinite else {
            return Layout(terminalSize: Size(width: 0, height: 0), cols: minCols, rows: minRows, tooSmall: true)
        }
        let fitCols = Int(max(0, bounds.width / cell.width).rounded(.down))
        let fitRows = Int(max(0, bounds.height / cell.height).rounded(.down))
        let tooSmall = fitCols < minCols || fitRows < 1
        let cols = min(max(fitCols, minCols), maxCols)
        let rows = min(max(fitRows, minRows), maxRows)
        let size = Size(width: Double(cols) * cell.width, height: Double(rows) * cell.height)
        return Layout(terminalSize: size, cols: cols, rows: rows, tooSmall: tooSmall)
    }

    /// x・y は、包み（使える広さ）の左上からの点。戻り値は 1 から数える（左端が列 1、いちばん上が行 1。K/ScreenActivity.kt:1439-1446 の式と同じ）。部品の外（余白）は nil
    public static func cellAt(x: Double, y: Double, cell: Size, cols: Int, rows: Int) -> (col: Int, row: Int)? {
        guard cell.width > 0, cell.height > 0, x.isFinite, y.isFinite, x >= 0, y >= 0 else { return nil }
        let c = Int((x / cell.width).rounded(.down))
        let r = Int((y / cell.height).rounded(.down))
        guard c >= 0, c < cols, r >= 0, r < rows else { return nil }
        return (col: c + 1, row: r + 1)
    }

    /// 画面の列・行の数が変わった後の、同じ場所のマス（割合で写す）。引きずりの途中で画面の大きさが変わっても、続きのホイールを、初めに指を置いたペインへ送るため。
    /// PC は分けたペインを割合で配り直すので、割合で写せば、同じペインの中に残る（上下の端の決まった行の分だけ、1〜2行ずれる事がある）
    public static func moveCell(_ cell: (col: Int, row: Int), from old: (cols: Int, rows: Int), to new: (cols: Int, rows: Int)) -> (col: Int, row: Int) {
        func move(_ at: Int, _ old: Int, _ new: Int) -> Int {
            guard old > 0, new > 0, at <= old else { return min(at, max(new, 1)) }   // 前の大きさの外（先に広がった所）を押していたら、その場所のまま
            return min(max(Int((Double(at) - 0.5) / Double(old) * Double(new)) + 1, 1), new)
        }
        return (move(cell.col, old.cols, new.cols), move(cell.row, old.rows, new.rows))
    }

    /// セルの大きさ（ピクセル）が変わったか
    public static func cellSizeChanged(old: Size, new: Size) -> Bool {
        old != new
    }

    /// 文字の大きさを 7〜28 に丸める（K/ScreenActivity.kt の MIN_SP・MAX_SP と同じ）
    public static func clampFont(_ size: Double) -> Double {
        min(max(size, minFont), maxFont)
    }
}
