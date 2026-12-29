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
    private var placed = false   // 最初の配置が済んだ

    // 端末へ食べさせる仕事を、画面の操作に番を回しながら行う（設計 5.2「小分け」）。どの列がどれだけ重いかを数え切れないので、時間で切る
    private static let feedStep = 64             // 1回に渡すバイト。重い列（画像の表示など）が1〜2個しか入らない大きさ（ふつうの文字の速さは、まとめて渡すのとほぼ同じ。実測）
    private let feedBudget: Duration             // 続けて食べさせてよい時間
    private let waitingLimit: Int                // 溜めてよいバイト
    private var busySince: ContinuousClock.Instant?   // 主スレッドが続けて動き始めた時（nil なら、まだ数えていない）
    private var waiting: [UInt8] = []            // まだ食べさせていない物（頭の eaten バイトは済み）
    private var eaten = 0
    private var feedRound = 0                    // 端末を作り直すと進む。前の端末のための続きを止める
    private var resumeScheduled = false
    var hasWaitingOutput: Bool { waitingByteCount > 0 }
    var waitingByteCount: Int { waiting.count - eaten }
    private(set) var outputOverflowed = false

    var onReply: ((Data) -> Void)? {
        get { relay?.onReply }
        set { ensureRelay().onReply = newValue }
    }
    /// cols, rows（丸めた後）。表示できる間だけ。**呼ぶのは layoutTerminal の1か所だけ**（SwiftTerm の sizeChanged は使わない）
    var onSize: ((Int, Int) -> Void)?
    /// セルの大きさ（ピクセル）だけが変わった
    var onCellSize: ((Int, Int) -> Void)?
    /// 表示できる・できない。最初の配置で必ず1回知らせ、その後は変わったときだけ。onDisplayable(true) の後は、列・行が同じでも onSize を呼ぶ
    var onDisplayable: ((Bool) -> Void)?

    /// feedBudget と waitingLimit は試験だけが替える（feedBudget を大きくすれば、feed から戻った時に全部出ている）
    init(frame: CGRect = .zero, feedBudget: Duration = .milliseconds(10), waitingLimit: Int = 64 << 20) {
        self.feedBudget = feedBudget
        self.waitingLimit = waitingLimit
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = .black
        installTerminal(makeTerminal())
        addSubview(touch)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    /// 端末へ食べさせる。軽ければ、戻った時に全部出ている。feedBudget を超えたら、残りは画面の操作に番を回してから、届いた順に続ける。
    /// 溜まった量が waitingLimit を超えたら、全部捨てて、作り直すまで受けない（呼ぶ側が outputOverflowed を見て、画面を閉じる）
    func feed(_ data: Data) {
        guard !outputOverflowed else { return }
        guard waitingByteCount + data.count <= waitingLimit else {
            dropWaitingOutput()
            outputOverflowed = true
            return
        }
        waiting.append(contentsOf: data)
        if !resumeScheduled { eat() }
    }

    /// 主スレッドが続けて動いている時間を、feed をまたいで、間の仕事（届いた通の解析など）も入れて数える。画面の操作に番が回ったら（主スレッドの手が空いたら）、数え直す。
    /// 数え始めの1回分は、必ず進む
    private func eat() {
        var fresh = busySince == nil
        let start = busySince ?? .now
        if fresh { startCounting(from: start) }
        while hasWaitingOutput {
            let busy = ContinuousClock.now - start
            if !fresh, busy > feedBudget { return resume(after: min(max(busy, .milliseconds(4)), .milliseconds(100))) }
            fresh = false
            var end = min(eaten + Self.feedStep, waiting.count)
            while end < waiting.count, waiting[end] & 0xC0 == 0x80 { end += 1 }   // 文字の途中で切らない（SwiftTerm は、渡した束の先頭の 0x80〜0x9F を制御文字として読む）
            term?.feed(byteArray: waiting[eaten..<end])
            eaten = end
        }
        waiting = []
        eaten = 0
        applyFont()
    }

    private func startCounting(from start: ContinuousClock.Instant) {
        busySince = start
        let idle = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 0) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.busySince = nil }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), idle, .commonModes)
    }

    /// 使った時間と同じだけ（4〜100 ミリ秒）、画面の操作に空ける
    private func resume(after pause: Duration) {
        if eaten > waiting.count / 2 {
            waiting.removeFirst(eaten)
            eaten = 0
        }
        resumeScheduled = true
        let round = feedRound
        Task { [weak self] in
            try? await Task.sleep(for: pause)
            guard let self, self.feedRound == round else { return }
            self.resumeScheduled = false
            self.busySince = nil   // 空けた
            self.eat()
        }
    }

    private func dropWaitingOutput() {
        waiting = []
        eaten = 0
        resumeScheduled = false
        feedRound += 1
    }

    /// 端末を作り直す。同期に行い、戻った時点で次の feed を受けられる。まだ食べさせていない物は捨てる（前の画面の中身なので、新しい端末に出さない）
    func reset() {
        touch.model?.terminalReset()   // 前の画面へのなぞりは、ここで終わらせる（画面を開き直した後に、続きを送らない）
        dropWaitingOutput()
        outputOverflowed = false
        let fresh = makeTerminal()
        fresh.frame = CGRect(origin: .zero, size: CGSize(width: terminalFrameSize.width, height: terminalFrameSize.height))
        let old = term
        installTerminal(fresh)
        old?.removeFromSuperview()
        fresh.layoutIfNeeded()
        layoutTerminal(ignoringHold: true)   // 待たせていた文字の大きさは、新しい端末に入っている。次に受ける物を、古い列・行で数えない。作り直しは止めを無視する（前の操作の送り先は無効）
    }

    /// 指の操作が終わって、大きさの止めが解けた。止めている間に待たせた文字の大きさを当て、列・行を配り直す
    func holdEnded() {
        applyFont()
        setNeedsLayout()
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
            applyFont()
        }
    }

    /// 出していない物が残っている間は替えず、出し終えてから替える: 守りは、元の大きさのまま置く画像が何マスになるかを、受けた時の文字の大きさで数えている。指の操作で大きさを止めている間も、替えない（解けた時に holdEnded が当てる）
    private func applyFont() {
        guard !hasWaitingOutput, !holdingLayout, let t = term, t.font.pointSize != CGFloat(fontValue) else { return }
        t.font = UIFont.monospacedSystemFont(ofSize: CGFloat(fontValue), weight: .regular)
        layoutTerminal()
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
        dropWaitingOutput()
        touch.detach()
        onReply = nil
        onSize = nil
        onCellSize = nil
        onDisplayable = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        touch.frame = bounds
        placed = true
        layoutTerminal()
    }

    /// 指の操作で、端末の大きさを止めている（キーボードを閉じて広がった分は、解けた後に1度だけ配置する）
    private var holdingLayout: Bool { touch.model?.layoutHeld == true }

    /// 今の文字の大きさと枠から、列・行を決めて知らせる。最初の配置の前は、まだ枠が決まっていないので何もしない。
    /// 止めている間は、表示できる・できないが前の知らせと同じなら、何もしない。変わった時は止めを無視し、表示できない知らせ（送り先を無くす）を通す
    private func layoutTerminal(ignoringHold: Bool = false) {
        guard placed, let t = term else { return }
        let cell = cellSize
        let layout = TerminalGeometry.layout(
            bounds: TerminalGeometry.Size(width: Double(bounds.width), height: Double(bounds.height)),
            cell: TerminalGeometry.Size(width: cell.width, height: cell.height))
        if !ignoringHold, holdingLayout, reportedDisplayable == !layout.tooSmall { return }
        let px = cellPixels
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

    var gridSize: (cols: Int, rows: Int) { (lastLayout?.cols ?? 0, lastLayout?.rows ?? 0) }

    var cellPixels: (width: Int, height: Int) {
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
