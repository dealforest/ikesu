import UIKit
import SwiftTerm
import IkesuCore
import IkesuFeatures

/// SwiftTerm の端末を包む入れ物。大きさの計算・表示できるかの判断は IkesuCore の TerminalGeometry に任せ、ここは知らせる順と配置だけを行う。
final class TerminalHostView: UIView, TerminalRendering {
    let touch = TerminalTouchView()   // 端末の上に重ねる透明なビュー。端末を作り直しても同じもの

    private var term: PassiveTerminalView?
    /// 今の端末（試験が、カーソルの形などの中身を読むための口）
    var terminalView: TerminalView? { term }
    private var fontValue: Double = 13
    private var relay: ReplyRelay?
    private var reportedDisplayable: Bool?   // まだ知らせていない間は nil
    private var lastSent: (cols: Int, rows: Int)?
    private var lastCellPixels: (width: Int, height: Int)?
    private var terminalFrameSize = TerminalGeometry.Size(width: 0, height: 0)
    /// 最後の配置の結果（試験が読む）
    struct LayoutSnapshot: Equatable {
        let cols: Int, rows: Int, tooSmall: Bool
        let width: Double, height: Double
    }
    private(set) var lastLayout: LayoutSnapshot?

    var onReply: ((Data) -> Void)? {
        get { relay?.onReply }
        set { ensureRelay().onReply = newValue }
    }
    /// cols, rows（丸めた後）。表示できる間だけ。**呼ぶのは layoutSubviews の1か所だけ**（SwiftTerm の sizeChanged は使わない）
    var onSize: ((Int, Int) -> Void)?
    /// セルの大きさ（ピクセル）だけが変わった
    var onCellSize: ((Int, Int) -> Void)?
    /// 表示できる・できない。最初の配置で必ず1回知らせ、その後は変わったときだけ。onDisplayable(true) の後は、列・行が同じでも onSize を呼ぶ
    var onDisplayable: ((Bool) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = .black
        installTerminal(makeTerminal())
        addSubview(touch)
    }

    convenience init() { self.init(frame: .zero) }

    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    func feed(_ data: Data) {
        term?.feed(byteArray: ArraySlice([UInt8](data)))
    }

    /// 端末を作り直す。同期に行い、戻った時点で次の feed を受けられる
    func reset() {
        let fresh = makeTerminal()
        fresh.frame = CGRect(origin: .zero, size: CGSize(width: terminalFrameSize.width, height: terminalFrameSize.height))
        let old = term
        installTerminal(fresh)
        old?.removeFromSuperview()
        fresh.layoutIfNeeded()
    }

    func snapshot() -> TerminalScreenData {
        let rows = cellRows()
        let cols = term?.getTerminal().cols ?? 0
        return TerminalScreenData(lines: rows, lineWraps: [Bool](repeating: false, count: rows.count), cols: cols, rows: rows.count)
    }

    /// 今見えている行のマス（幅 2 の字の右は ""）。試験が中身を読むための読み取り
    func cellRows() -> [[String]] {
        guard let t = term?.getTerminal() else { return [] }
        var lines: [[String]] = []
        lines.reserveCapacity(t.rows)
        for row in 0..<t.rows {
            var line: [String] = []
            line.reserveCapacity(t.cols)
            var col = 0
            while col < t.cols {
                guard let data = t.getCharData(col: col, row: row) else {
                    line.append(" ")
                    col += 1
                    continue
                }
                let character = t.getCharacter(for: data)   // 複数の単位の字（絵文字・結合文字・旗）も、SwiftTerm の番号から戻す
                line.append(character == "\u{0}" ? " " : String(character))   // 書いていないマスは空白
                if data.width == 2, col + 1 < t.cols {
                    line.append("")
                    col += 2
                } else {
                    col += 1
                }
            }
            while line.count < t.cols { line.append(" ") }
            lines.append(Array(line.prefix(t.cols)))
        }
        return lines
    }

    var fontSize: Double {
        get { fontValue }
        set {
            fontValue = TerminalGeometry.clampFont(newValue)
            guard let t = term else { return }
            t.font = UIFont.monospacedSystemFont(ofSize: CGFloat(fontValue), weight: .regular)
            setNeedsLayout()
        }
    }

    /// 1 セルの大きさ（点）。SwiftTerm が列数を割るのと同じ値（キャレットの大きさ）を使う。ピクセルの丸めを通さないため
    var cellSize: (width: Double, height: Double) {
        guard let t = term else { return (0, 0) }
        let size = t.caretFrame.size
        return (Double(size.width), Double(size.height))
    }

    var cursorKeysApplicationMode: Bool {
        term?.getTerminal().applicationCursor ?? false
    }

    /// 外される時に呼ぶ。このビュー自身の touch と、4つの閉包だけを外す
    func detachWiring() {
        touch.detach()
        onReply = nil
        onSize = nil
        onCellSize = nil
        onDisplayable = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        touch.frame = bounds
        guard let t = term else { return }
        let cell = cellSize
        let layout = TerminalGeometry.layout(
            bounds: TerminalGeometry.Size(width: Double(bounds.width), height: Double(bounds.height)),
            cell: TerminalGeometry.Size(width: cell.width, height: cell.height))
        let px = cellPixels()
        terminalFrameSize = layout.terminalSize
        lastLayout = LayoutSnapshot(cols: layout.cols, rows: layout.rows, tooSmall: layout.tooSmall,
                                    width: layout.terminalSize.width, height: layout.terminalSize.height)
        t.frame = CGRect(x: 0, y: 0, width: layout.terminalSize.width, height: layout.terminalSize.height)

        let displayable = !layout.tooSmall
        var becameDisplayable = false
        if reportedDisplayable != displayable {
            becameDisplayable = displayable
            reportedDisplayable = displayable
            onDisplayable?(displayable)
        }
        t.isHidden = !displayable
        let previousCell = lastCellPixels
        lastCellPixels = px
        guard displayable else { return }

        if becameDisplayable || lastSent == nil || lastSent!.cols != layout.cols || lastSent!.rows != layout.rows {
            lastSent = (layout.cols, layout.rows)
            onSize?(layout.cols, layout.rows)
        } else if let previousCell, previousCell != px {
            onCellSize?(px.width, px.height)
        }
    }

    private func cellPixels() -> (width: Int, height: Int) {
        guard let t = term, let px = t.cellSizeInPixels(source: t.getTerminal()) else { return (0, 0) }
        return px
    }

    private func ensureRelay() -> ReplyRelay {
        if let relay { return relay }
        let r = ReplyRelay()
        relay = r
        term?.terminalDelegate = r
        return r
    }

    /// 端末を作る。作る所は、ここ1か所（初めと reset() の両方が通る）
    private func makeTerminal() -> PassiveTerminalView {
        let font = UIFont.monospacedSystemFont(ofSize: CGFloat(fontValue), weight: .regular)
        let t = PassiveTerminalView(frame: .zero, font: font)
        t.isUserInteractionEnabled = false
        t.nativeBackgroundColor = .black
        // iOS 26 が、スクロールする部品の端（ステータスバーの下など）に自動で付けるぼかしを切る。付いたままだと、端の行の文字と絵がぼける
        for edge in [t.topEdgeEffect, t.bottomEdgeEffect, t.leftEdgeEffect, t.rightEdgeEffect] { edge.isHidden = true }
        t.getTerminal().changeHistorySize(2000)
        t.getTerminal().setCursorStyle(.steadyBlock)
        // PC の画面がまだ無い間に、左上のカーソルだけが見えないように隠しておく（PC は、描くたびに「出す」か「隠す」を必ず送る）
        t.feed(text: "\u{1b}[?25l")
        t.terminalDelegate = ensureRelay()
        return t
    }

    private func installTerminal(_ t: PassiveTerminalView) {
        term = t
        insertSubview(t, belowSubview: touch)
    }
}

/// 端末の自動応答だけを、ホストへ渡す。TerminalViewDelegate の要求は、ほかは何もしない
private final class ReplyRelay: TerminalViewDelegate {
    var onReply: ((Data) -> Void)?

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func send(source: TerminalView, data: ArraySlice<UInt8>) { onReply?(Data(data)) }
    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func bell(source: TerminalView) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
