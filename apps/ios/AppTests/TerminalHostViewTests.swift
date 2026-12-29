import XCTest
import IkesuFeatures
import IkesuCore
import UIKit
import SwiftTerm
@testable import Ikesu

/// 端末の包み（TerminalHostView）の大きさ・表示・作り直し・外し方を確かめる
@MainActor final class TerminalHostViewTests: XCTestCase {
    private var window: UIWindow?

    override func setUp() async throws {
        let scene = try testWindowScene()
        window = UIWindow(windowScene: scene)
        window?.isHidden = false
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
    }

    /// 窓に載せた包みを、大きさを決めて配置する
    private func host(width: CGFloat, height: CGFloat) -> TerminalHostView {
        let view = TerminalHostView(feedBudget: .seconds(60))
        view.frame = CGRect(x: 0, y: 0, width: width, height: height)
        window?.addSubview(view)
        view.layoutIfNeeded()
        return view
    }

    /// 配置の結果（配置の後に呼ぶ）
    private func layoutFor(_ view: TerminalHostView) -> TerminalHostView.LayoutSnapshot {
        guard let layout = view.lastLayout else { fatalError("配置の前に読んだ") }
        return layout
    }

    /// 1: 大きさを決めたら、SwiftTerm の端末も同じ列・行になり、onSize は同じ値を知らせる
    func testFrameChangeReportsGridSizeAndTerminalAgrees() {
        let view = TerminalHostView(feedBudget: .seconds(60))
        var sizes: [(Int, Int)] = []
        view.onSize = { sizes.append(($0, $1)) }
        view.onDisplayable = { _ in }
        window?.addSubview(view)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        view.layoutIfNeeded()
        let expected = layoutFor(view)
        XCTAssertEqual(sizes.count, 1)
        XCTAssertEqual(sizes.first?.0, expected.cols)
        XCTAssertEqual(sizes.first?.1, expected.rows)
        XCTAssertEqual((view.terminalView?.getTerminal().cols ?? -1), expected.cols, "SwiftTerm の列数が、知らせた列数と同じ")
        XCTAssertEqual((view.terminalView?.getTerminal().rows ?? -1), expected.rows, "SwiftTerm の行数が、知らせた行数と同じ")
    }

    /// 2: 日本語の全角と英字が、マスの並びどおりに出る
    func testFeedJapaneseLandsOnCells() {
        let view = host(width: 400, height: 300)
        view.feed(Data("日本語 abc".utf8))
        let line = view.cellRows()[0]
        XCTAssertEqual(Array(line.prefix(10)), ["日", "", "本", "", "語", "", " ", "a", "b", "c"])
    }

    /// 3: 機器の問い合わせ（DA1）には、応答が onReply に出る
    func testDeviceAttributesReplyGoesToOnReply() {
        let view = host(width: 400, height: 300)
        var replies: [Data] = []
        view.onReply = { replies.append($0) }
        view.feed(Data("\u{1b}[c".utf8))
        let text = replies.map { String(decoding: $0, as: UTF8.self) }.joined()
        XCTAssertTrue(text.hasPrefix("\u{1b}[?"), "DA1 の応答が来る（実際: \(text.debugDescription)）")
        XCTAssertTrue(text.hasSuffix("c"), "応答は最後まで届く（実際: \(text.debugDescription)）")
    }

    /// 4: OSC 52（クリップボードへの書き込み）は、クリップボードを変えず、応答も出さない
    func testOSC52DoesNotTouchPasteboardOrReply() {
        let view = host(width: 400, height: 300)
        var replies: [Data] = []
        view.onReply = { replies.append($0) }
        UIPasteboard.general.string = "before-t22"
        view.feed(Data("\u{1b}]52;c;aGVsbG8=\u{07}".utf8))
        XCTAssertEqual(UIPasteboard.general.string, "before-t22")
        XCTAssertTrue(replies.isEmpty)
    }

    /// 5: 包みと端末の部品は、第一応答者にならない
    func testPassiveTerminalCannotBecomeFirstResponder() {
        let passive = PassiveTerminalView(frame: CGRect(x: 0, y: 0, width: 200, height: 100), font: nil)
        window?.addSubview(passive)
        XCTAssertFalse(passive.canBecomeFirstResponder)
        XCTAssertFalse(passive.canBecomeFocused)
        XCTAssertFalse(passive.becomeFirstResponder())
        XCTAssertFalse(passive.isFirstResponder)
        let view = host(width: 400, height: 300)
        XCTAssertFalse(view.canBecomeFirstResponder)
        XCTAssertFalse(view.becomeFirstResponder())
        XCTAssertFalse(view.isFirstResponder)
    }

    /// 6: 大きい包み（4000×3000 pt・文字 7 pt）は、300×200 で止まり、部品は包みより小さく、余白は nil
    func testHugeHostClampsGridAndLeavesMargin() {
        let view = TerminalHostView(feedBudget: .seconds(60))
        view.fontSize = 7
        var sizes: [(Int, Int)] = []
        view.onSize = { sizes.append(($0, $1)) }
        window?.addSubview(view)
        view.frame = CGRect(x: 0, y: 0, width: 4000, height: 3000)
        view.layoutIfNeeded()
        XCTAssertEqual(sizes.last?.0, 300)
        XCTAssertEqual(sizes.last?.1, 200)
        let cell = view.cellSize
        XCTAssertLessThan(layoutFor(view).width, 4000, "部品は包みより小さい（余白がある）")
        XCTAssertLessThan(layoutFor(view).height, 3000)
        _ = cell
    }

    /// 7: 最初の配置の前に文字の大きさを入れても、大きさは届かない。最初の配置で、表示できる → 大きさの順に1回ずつ。小さすぎる・戻る、の順も確かめる
    func testDisplayableBeforeSizeOrderAndSmallWindow() {
        let view = TerminalHostView(feedBudget: .seconds(60))
        var events: [String] = []
        view.onDisplayable = { events.append("displayable(\($0))") }
        view.onSize = { events.append("size(\($0),\($1))") }
        view.fontSize = 13
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
        XCTAssertTrue(events.isEmpty, "最初の配置の前は何も知らせない")
        window?.addSubview(view)
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        view.layoutIfNeeded()
        let cols = layoutFor(view).cols, rows = layoutFor(view).rows
        XCTAssertEqual(events, ["displayable(true)", "size(\(cols),\(rows))"])

        events.removeAll()
        view.frame = CGRect(x: 0, y: 0, width: 60, height: 40)
        view.layoutIfNeeded()
        XCTAssertEqual(events, ["displayable(false)"], "小さすぎると、表示できないを1回だけ知らせ、大きさは知らせない")
        XCTAssertEqual(view.terminalView?.isHidden, true, "小さすぎる間は端末を隠す")

        events.removeAll()
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        view.layoutIfNeeded()
        XCTAssertEqual(events, ["displayable(true)", "size(\(cols),\(rows))"], "戻ったら、同じ列・行でも今の大きさを送る")
    }

    /// 列だけが変わった（行は同じ）ときも、今の列・行を送る
    func testColsChangeAloneSendsSize() {
        let view = host(width: 400, height: 800)
        var sizes: [(Int, Int)] = []
        view.onSize = { sizes.append(($0, $1)) }
        let oldCols = layoutFor(view).cols
        sizes.removeAll()
        view.frame = CGRect(x: 0, y: 0, width: 300, height: 800)
        view.layoutIfNeeded()
        XCTAssertEqual(sizes.count, 1)
        XCTAssertNotEqual(oldCols, layoutFor(view).cols, "列が変わる広さにした")
        XCTAssertEqual(sizes.first?.0, layoutFor(view).cols)
        XCTAssertEqual(sizes.first?.1, layoutFor(view).rows)
    }

    /// 文字の大きさは 7〜28 に丸めて入る
    func testFontSizeIsClampedToRange() {
        let view = host(width: 400, height: 300)
        view.fontSize = 3
        XCTAssertEqual(view.fontSize, 7)
        view.fontSize = 40
        XCTAssertEqual(view.fontSize, 28)
    }

    /// 7b: 高さだけ 1 行ぶん（10 行に足りない）→ 表示できるままで、行は 10、部品は左上から 10 行ぶん
    func testShortHeightKeepsTenRowsAndTopLeft() {
        let view = host(width: 400, height: 800)
        var events: [String] = []
        view.onDisplayable = { events.append("displayable(\($0))") }
        var lastRows = -1
        view.onSize = { _, rows in lastRows = rows }
        events.removeAll()
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 26)
        view.layoutIfNeeded()
        XCTAssertTrue(events.isEmpty, "表示できるままなら、表示できるかは知らせない")
        XCTAssertEqual(lastRows, 10)
        let cellH = view.cellSize.height
        XCTAssertEqual(view.subviews.compactMap { $0 as? TerminalView }.first?.frame.minY ?? -1, 0)
        XCTAssertGreaterThan(view.subviews.compactMap { $0 as? TerminalView }.first?.frame.height ?? 0, view.bounds.height)
        XCTAssertEqual(view.subviews.compactMap { $0 as? TerminalView }.first?.frame.height ?? 0, CGFloat(10) * CGFloat(cellH), accuracy: 0.5)
        XCTAssertEqual(layoutFor(view).rows, 10)
        XCTAssertEqual(view.touch.frame, view.bounds, "透明な入れ物は包みと同じ大きさ")
    }

    /// 8: 文字の大きさを変えても列・行が同じなら、onCellSize が1回だけ、onSize は呼ばれない
    func testCellChangeWithSameGridSendsCellSizeOnly() {
        let view = host(width: 170, height: 200)
        let exact = layoutFor(view)   // 端数を無くして、少し小さくしても列・行が増えないようにする
        view.frame = CGRect(x: 0, y: 0, width: exact.width + 0.5, height: exact.height + 0.5)
        view.layoutIfNeeded()
        var sizeCalls = 0
        var cellCalls: [(Int, Int)] = []
        view.onSize = { _, _ in sizeCalls += 1 }
        view.onCellSize = { cellCalls.append(($0, $1)) }
        let before = layoutFor(view)
        view.fontSize -= 0.5
        view.layoutIfNeeded()
        XCTAssertEqual(layoutFor(view).cols, before.cols, "列は変わらない")
        XCTAssertEqual(layoutFor(view).rows, before.rows, "行は変わらない")
        XCTAssertEqual(cellCalls.count, 1)
        XCTAssertEqual(sizeCalls, 0)
    }

    /// 9: 作り直しは同期に行われ、新しい端末に、作り直した後の入力だけが残る
    func testResetIsSynchronousAndForgetsOldScreen() {
        let view = host(width: 400, height: 300)
        view.feed(Data("old-text".utf8))
        view.reset()
        view.feed(Data("new-text".utf8))
        let text = view.cellRows().map { $0.joined() }.joined(separator: "\n")
        XCTAssertTrue(text.contains("new-text"))
        XCTAssertFalse(text.contains("old-text"))
        XCTAssertEqual(view.subviews.compactMap { $0 as? TerminalView }.count, 1, "古い端末は外されている")
        XCTAssertEqual(view.terminalView?.getTerminal().cols, view.lastLayout?.cols, "作り直した端末も、今の列数を持つ")
    }

    /// 履歴は 2000 行
    func testHistoryIsTwoThousandLines() {
        let view = host(width: 400, height: 300)
        XCTAssertEqual(view.terminalView?.getTerminal().options.scrollback, 2000)
    }

    /// 文字の大きさは、作り直しの後も残る（既定の値に戻らない）
    func testFontSizeSurvivesReset() {
        let view = host(width: 400, height: 300)
        view.fontSize = 20
        view.reset()
        XCTAssertEqual(view.fontSize, 20)
    }

    /// カーソルの形は、作った直後も、作り直した後も、文字の大きさを変えた後も、PC から点滅の形が届いた後も steadyBlock のまま
    func testCursorStaysSteadyBlock() {
        let view = host(width: 400, height: 300)
        XCTAssertEqual(view.terminalView?.getTerminal().options.cursorStyle, .steadyBlock)
        var pipe = TerminalDevicePath()
        for seq in ["\u{1b}[1 q", "\u{1b}[ q", "\u{1b}[3 q", "\u{1b}[5 q"] {
            view.feed(Data(pipe.bytes(Array(seq.utf8))))
            XCTAssertEqual(view.terminalView?.getTerminal().options.cursorStyle, .steadyBlock, "\(seq.debugDescription) の後も")
        }
        view.fontSize = 20
        XCTAssertEqual(view.terminalView?.getTerminal().options.cursorStyle, .steadyBlock, "文字の大きさを変えた後も")
        view.reset()
        XCTAssertEqual(view.terminalView?.getTerminal().options.cursorStyle, .steadyBlock, "作り直した後も")
    }

    /// PC の画面が届くまではカーソルを隠す。PC が「出す」を送ったら出し、作り直したら、また隠す（出ているかは、端末への問い合わせ DECRQM の応答で見る）
    func testCursorIsHiddenUntilThePCShowsIt() {
        let view = host(width: 400, height: 300)
        var replies = ""
        view.onReply = { replies += String(decoding: $0, as: UTF8.self) }
        func cursorMode() -> String {
            replies = ""
            view.feed(Data("\u{1b}[?25$p".utf8))
            return replies
        }
        let shown = "\u{1b}[?25;1$y", hidden = "\u{1b}[?25;2$y"
        XCTAssertEqual(cursorMode(), hidden, "PC の画面が届く前に、カーソルが出ている")
        view.feed(Data("\u{1b}[?25h".utf8))
        XCTAssertEqual(cursorMode(), shown, "PC が出すと決めたカーソルが出ない")
        view.reset()
        XCTAssertEqual(cursorMode(), hidden, "作り直した後に、カーソルが出ている")
    }

    /// 画面の端（ステータスバーの下）に重なっても、端末の中身はぼけず、ずれない。
    /// iOS 26 は、スクロールする部品の端に、自動でぼかしを付ける（付いたままだと、赤が 163 に落ち、画像の外へにじむ）
    func testScreenEdgeDoesNotBlurOrShiftTheTerminal() throws {
        let view = host(width: 400, height: 300)
        XCTAssertGreaterThan(view.window?.safeAreaInsets.top ?? 0, 0, "前提: 画面の上に、重なる帯がある")
        for label in ["作った直後", "作り直した後"] {
            var pipe = TerminalDevicePath()
            let image = "\u{1b}[H\u{1b}_Ga=t,t=d,f=24,s=2,v=2,i=1,m=0;/wAA/wAA/wAA/wAA\u{1b}\\\u{1b}_Ga=p,i=1,p=1,c=4,r=2,C=1\u{1b}\\"
            view.feed(Data(pipe.bytes(Array(image.utf8))))
            view.layoutIfNeeded()
            let terminal = try XCTUnwrap(view.terminalView)
            XCTAssertEqual(terminal.adjustedContentInset, .zero, "\(label): 端に合わせて、中身をずらさない")
            let inside = try XCTUnwrap(terminalPixel(view, cols: 0.5, rows: 0.5))
            XCTAssertGreaterThan(inside.r, 240, "\(label): 画像の左上が、そのままの赤（実際 \(inside)）")
            let outside = try XCTUnwrap(terminalPixel(view, cols: 6, rows: 1))
            XCTAssertLessThan(outside.r, 10, "\(label): 画像の外へにじまない（実際 \(outside)）")
            view.reset()
        }
    }

    /// 2×2 の赤い画像を c=4,r=2 で置くと、置いた範囲の真ん中（x = 2.0 マス、y = 1.0 マス）の画素が赤
    func testPlacedKittyImageIsDrawnRed() {
        let view = host(width: 400, height: 300)
        defer { view.removeFromSuperview() }
        var pipe = TerminalDevicePath()
        let image = Array("\u{1b}_Ga=t,t=d,f=24,s=2,v=2,i=1,m=0;/wAA/wAA/wAA/wAA\u{1b}\\".utf8)
        let place = Array("\u{1b}_Ga=p,i=1,p=1,c=4,r=2,C=1\u{1b}\\".utf8)
        view.feed(Data(pipe.bytes(image + place)))
        guard let p = terminalPixel(view, cols: 2.0, rows: 1.0) else { return XCTFail("画素を読めない") }
        XCTAssertGreaterThan(p.r, 240, "置いた範囲の中央の R（実際 R,G,B = \(p.r),\(p.g),\(p.b)）")
        XCTAssertLessThan(p.g, 10, "G（実際 R,G,B = \(p.r),\(p.g),\(p.b)）")
        XCTAssertLessThan(p.b, 10, "B（実際 R,G,B = \(p.r),\(p.g),\(p.b)）")
    }

    /// 決めた時間を超えたら、残りは画面の操作に番を回してから、届いた順に続ける（時間を 0 にして、1回分ずつにする）
    func testLongOutputIsFedInTurnsAndInOrder() async throws {
        let view = TerminalHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), feedBudget: .zero)
        window?.addSubview(view)
        view.layoutIfNeeded()
        let first = (0..<200).map { "a\($0)\r\n" }.joined(), second = "b\r\n"
        view.feed(Data(first.utf8))
        XCTAssertTrue(view.hasWaitingOutput, "全部を続けて食べさせない")
        XCTAssertTrue(view.cellRows()[0].joined().hasPrefix("a"), "始めの分は、すぐ出る")
        view.feed(Data(second.utf8))
        XCTAssertTrue(view.hasWaitingOutput, "後から届いた物は、前の残りを追い越さない")
        var turns = 0
        while view.hasWaitingOutput, turns < 1_000 {   // 端末に出し終わるまでの間に、主スレッドのほかの仕事に番が回る
            turns += 1
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertGreaterThan(turns, 1)
        let lines = view.cellRows().map { $0.joined().trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        XCTAssertEqual(lines.suffix(3), ["a198", "a199", "b"])
        view.feed(Data("ok".utf8))
        turns = 0
        while view.hasWaitingOutput, turns < 1_000 {
            turns += 1
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(view.cellRows().contains { $0.joined().hasPrefix("ok") }, "続きを出し終えた後に届いた物も出る")
    }

    /// 最初の配置の前は、枠が決まっていないので、文字の大きさを替えても・作り直しても、大きさも「小さすぎる」も知らせない
    func testNothingIsReportedBeforeTheFirstLayout() {
        for frame in [CGRect.zero, CGRect(x: 0, y: 0, width: 400, height: 300)] {
            let view = TerminalHostView(frame: frame)
            var events: [String] = []
            view.onDisplayable = { events.append("displayable(\($0))") }
            view.onSize = { _, _ in events.append("size") }
            view.fontSize = 10
            view.reset()
            XCTAssertEqual(events, [], "\(frame)")
            view.frame.size = CGSize(width: 400, height: 300)
            view.layoutIfNeeded()
            XCTAssertEqual(events, ["displayable(true)", "size"], "\(frame)")
        }
    }

    /// 出していない物が残っている間に文字の大きさを変えたら、出し終えてから替える（守りが、受けた時の大きさで画像のマスを数えているため）
    func testFontChangeWaitsForOutputStillWaiting() async throws {
        let view = TerminalHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), feedBudget: .zero)
        window?.addSubview(view)
        view.layoutIfNeeded()
        let before = view.cellPixels, long = Data((0..<200).map { "a\($0)\r\n" }.joined().utf8)
        var cols: [Int] = []
        view.onSize = { width, _ in cols.append(width) }
        view.feed(long)
        view.fontSize = 8
        XCTAssertEqual(view.fontSize, 8)
        XCTAssertEqual(view.cellPixels.height, before.height, "残っている間は替えない")
        while view.hasWaitingOutput { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertLessThan(view.cellPixels.height, before.height, "出し終えたら替える")
        XCTAssertEqual(cols, [view.lastLayout?.cols], "替えたその場で、列の数も知らせる（次に受ける物を、古い列の数で数えない）")
        let small = view.cellPixels
        view.feed(long)
        view.fontSize = 20
        XCTAssertEqual(view.cellPixels.height, small.height)
        view.reset()
        XCTAssertGreaterThan(view.cellPixels.height, small.height, "捨てて作り直した端末は、新しい大きさ")
        XCTAssertTrue(cols.count == 2 && cols[1] < cols[0], "作り直しから戻った時に、列の数も知らせてある: \(cols)")
    }

    /// 小分けの切れ目は、文字の途中に来ない。SwiftTerm は、渡した束の先頭の 0x80〜0x9F を制御文字として読み、読んでいる途中の列を打ち切る
    func testSlicesNeverStartInsideACharacter() {
        let title = "\u{1B}]0;🔴 ikesu ßGa=T,f=24,s=1,v=1,c=1,r=20,q=2;AAAAÛ35T日本語\u{7}"
        for offset in 0..<64 {
            let view = TerminalHostView(frame: CGRect(x: 0, y: 0, width: 1_200, height: 300), feedBudget: .seconds(60))
            window?.addSubview(view)
            view.layoutIfNeeded()
            view.feed(Data((String(repeating: "x", count: offset) + title + "\r\n" + String(repeating: "あ", count: 40) + "ok").utf8))
            let rows = view.cellRows().map { $0.joined().trimmingCharacters(in: .whitespaces) }
            XCTAssertEqual(rows[0], String(repeating: "x", count: offset), "題名の中身が画面に出た（\(offset)）")
            XCTAssertEqual(rows[1], String(repeating: "あ", count: 40) + "ok", "\(offset)")
            view.removeFromSuperview()
        }
    }

    /// 出し切れない量が溜まったら、途中だけを捨てずに全部捨てて印を立て、作り直すまで受けない
    func testOutputBeyondTheLimitIsDroppedUntilReset() async throws {
        let view = TerminalHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), feedBudget: .zero, waitingLimit: 1_000)
        window?.addSubview(view)
        view.layoutIfNeeded()
        view.feed(Data(repeating: 0x61, count: 1_000))
        XCTAssertFalse(view.outputOverflowed, "ちょうど上限までは受ける")
        XCTAssertEqual(view.waitingByteCount, 1_000 - 64)
        view.feed(Data(repeating: 0x62, count: 64))
        XCTAssertFalse(view.outputOverflowed, "食べさせた分は数えない")
        view.feed(Data(repeating: 0x63, count: 1))
        XCTAssertTrue(view.outputOverflowed)
        XCTAssertFalse(view.hasWaitingOutput)
        let shown = view.cellRows()
        view.feed(Data("d".utf8))
        XCTAssertFalse(view.hasWaitingOutput, "作り直すまで受けない")
        XCTAssertEqual(view.cellRows(), shown, "作り直すまで出さない")
        view.reset()
        XCTAssertFalse(view.outputOverflowed)
        view.feed(Data("new".utf8))
        while view.hasWaitingOutput { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(view.cellRows()[0].joined().hasPrefix("new"))
    }

    /// 端末を作り直したら、前の端末の残りは出さない（前の画面の中身を、新しい画面に出さない）
    func testResetDropsOutputStillWaiting() async throws {
        let view = TerminalHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), feedBudget: .zero)
        window?.addSubview(view)
        view.layoutIfNeeded()
        let long = Data((0..<200).map { "a\($0)\r\n" }.joined().utf8)
        view.feed(long)
        XCTAssertTrue(view.hasWaitingOutput)
        view.reset()
        XCTAssertFalse(view.hasWaitingOutput)
        view.feed(Data("new".utf8))
        try await Task.sleep(for: .milliseconds(50))   // 前の続きが動く時間（4ミリ秒）を過ぎるまで
        XCTAssertEqual(view.cellRows().map { $0.joined().trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }, ["new"])
        view.feed(long)
        view.detachWiring()
        XCTAssertFalse(view.hasWaitingOutput, "外した端末に、中身を残さない")
    }

    /// 外した端末は解放され（AppModel が付け替えた後の形）、後から付けた端末の配線は残る
    func testDetachedHostIsReleasedAndNewWiringSurvives() throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cover = PrivacyCoverWindow()
        let app = AppModel(makeTestDependencies(cover: cover, secrets: MemorySecrets(),
                                                operateKey: SecureEnclaveOperateKey(secrets: MemorySecrets()),
                                                machinesFile: folder.appendingPathComponent("machines.json"),
                                                mediaRoot: folder))
        weak var weakFirst: TerminalHostView?
        let second = TerminalHostView(feedBudget: .seconds(60))
        autoreleasepool {
            let first = TerminalHostView(feedBudget: .seconds(60))
            weakFirst = first
            app.attachTerminal(first)
            let replacement = TerminalHostView(feedBudget: .seconds(60))
            app.attachTerminal(replacement)
            first.detachWiring()
            _ = replacement
        }
        XCTAssertNil(weakFirst, "外した端末は解放される")
        app.attachTerminal(second)
        second.onReply = { _ in }
        second.onSize = { _, _ in }
        XCTAssertNotNil(second.onReply)
        XCTAssertNotNil(second.onSize)
    }

    /// detachWiring を2回呼んでも何も起きない
    func testDetachWiringTwiceIsHarmless() {
        let view = TerminalHostView(feedBudget: .seconds(60))
        view.onReply = { _ in }
        view.onSize = { _, _ in }
        view.onCellSize = { _, _ in }
        view.onDisplayable = { _ in }
        view.detachWiring()
        view.detachWiring()
        XCTAssertNil(view.onReply)
        XCTAssertNil(view.onSize)
        XCTAssertNil(view.onCellSize)
        XCTAssertNil(view.onDisplayable)
    }

    /// SwiftUI の入れ物: 作るときに attachTerminal が配線し、その後で configure が1回呼ばれる。外すときは、その端末の配線だけを外す
    func testContainerAttachesThenConfiguresAndDismantlesOwnWiring() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cover = PrivacyCoverWindow()
        let app = AppModel(makeTestDependencies(cover: cover, secrets: MemorySecrets(),
                                                operateKey: SecureEnclaveOperateKey(secrets: MemorySecrets()),
                                                machinesFile: folder.appendingPathComponent("machines.json"),
                                                mediaRoot: folder))
        var configured: [Bool] = []
        let container = TerminalContainer(app: app, configure: { v in configured.append(v.onReply != nil) })
        let mounted = try mountForTest(container)
        defer { mounted.isHidden = true }
        let deadline = ContinuousClock.now + .seconds(1)
        while configured.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(configured, [true], "configure は、配線の後に1回呼ばれる")
        let view = try XCTUnwrap(findHost(in: mounted))
        XCTAssertNotNil(view.onReply)
        TerminalContainer.dismantleUIView(view, coordinator: ())
        XCTAssertNil(view.onReply, "外すと、その端末の配線が外れる")
    }

    // MARK: 文字の読み取り（絵文字・結合文字・全角・空のマス）

    /// 字を、スカラーの16進の並びで書く（Swift の == は結合文字の並びを同じと見るので、比べるのは必ずこれ）
    private func scalarRows(_ rows: [[String]]) -> [[String]] {
        rows.map { row in row.map { $0.unicodeScalars.map { String($0.value, radix: 16, uppercase: true) }.joined(separator: " ") } }
    }

    /// snapshot() の行（TerminalScreenData.lines は IkesuCore の内側の値。試験は、写しの中身を、鏡で読む）
    private func snapshotLines(_ view: TerminalHostView) -> [[String]] {
        let lines = Mirror(reflecting: view.snapshot()).children.first { $0.label == "lines" }?.value
        return lines as? [[String]] ?? []
    }

    /// 絵文字・結合文字・旗・家族の絵文字・全角を流すと、1つの字は1つのマスに、後半は "" に、空のマスは空白に読める（cellRows と snapshot の両方）
    func testCellsReadWholeCharactersAndBlankCellsAsSpaces() {
        let view = host(width: 400, height: 300)
        let cols = layoutFor(view).cols
        view.feed(Data("A😀B\r\ne\u{301}x\r\n🇯🇵 y\r\n👨\u{200D}👩\u{200D}👧 z\r\n漢字".utf8))
        let expected: [[String]] = [
            ["A", "😀", "", "B"],
            ["e\u{301}", "x"],
            ["🇯🇵", "", " ", "y"],
            ["👨\u{200D}👩\u{200D}👧", "", " ", "z"],
            ["漢", "", "字", ""],
        ]
        let total = view.cellRows().count
        let blankRow = Array(repeating: " ", count: cols)
        let padded = expected.map { $0 + Array(repeating: " ", count: cols - $0.count) }
            + Array(repeating: blankRow, count: total - expected.count)
        XCTAssertEqual(scalarRows(view.cellRows()), scalarRows(padded), "cellRows()")
        XCTAssertEqual(scalarRows(snapshotLines(view)), scalarRows(padded), "snapshot()")
    }

    /// 何も書いていないマスは、U+0000 ではなく空白。画面の全部のマスに、NUL が1つも無い
    func testUnusedCellsAreSpacesNeverNul() {
        let view = host(width: 400, height: 300)
        let cols = layoutFor(view).cols
        let blank = scalarRows(view.cellRows())
        XCTAssertFalse(blank.isEmpty)
        XCTAssertEqual(blank, Array(repeating: Array(repeating: "20", count: cols), count: blank.count))
        view.feed(Data("日本".utf8))
        let written = view.cellRows().flatMap { $0 }
        XCTAssertFalse(written.contains { $0.unicodeScalars.contains("\u{0}") }, "NUL が1つも無い")
        XCTAssertEqual(scalarRows(snapshotLines(view)), scalarRows(view.cellRows()))
    }

    /// 絵文字や結合文字を挟んでも、長押しの読み取りは、画面の文字と URL の切れ目が合う
    func testPressReadsURLsAcrossEmojiAndCombiningMatchingTheScreen() {
        let view = host(width: 400, height: 300)
        view.feed(Data("x https://example.com/abc\u{301}\r\n😀https://example.com/z".utf8))
        let screen = view.snapshot()
        let first = TerminalPress.read(screen, col: 5, row: 1)
        XCTAssertEqual(scalarRows([[first.text]]), scalarRows([["https://example.com/abc\u{301}"]]), "押した行の文字は画面どおり")
        XCTAssertEqual(first.url, "https://example.com/abc")
        let second = TerminalPress.read(screen, col: 23, row: 2)
        XCTAssertEqual(scalarRows([[second.text]]), scalarRows([["😀https://example.com/z"]]), "絵文字も画面どおり")
        XCTAssertEqual(second.url, "https://example.com/z")
    }

    private func findHost(in window: UIWindow) -> TerminalHostView? {
        var stack: [UIView] = window.subviews
        while let v = stack.popLast() {
            if let h = v as? TerminalHostView { return h }
            stack.append(contentsOf: v.subviews)
        }
        return nil
    }

    /// 外した端末の layoutSubviews が走っても、知らせは出ない
    func testLayoutAfterDetachSendsNothing() {
        let view = host(width: 400, height: 300)
        var calls = 0
        view.onSize = { _, _ in calls += 1 }
        view.onDisplayable = { _ in calls += 1 }
        view.detachWiring()
        view.frame = CGRect(x: 0, y: 0, width: 500, height: 500)
        view.layoutIfNeeded()
        XCTAssertEqual(calls, 0)
    }

    /// 作り直し（reset）は、なぞりを終わらせる（包みの reset → モデルの terminalReset が配線されている）。作り直した後の続きは送らず、大きさの止めも解く
    func testResetInsideAGestureEndsItAndReleasesTheHold() async throws {
        let (app, w) = startedApp()
        let view = TerminalHostView(feedBudget: .seconds(60))
        view.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        window?.addSubview(view)
        view.layoutIfNeeded()
        let link = try await addOperableWithScreen(app, w, "A", terminal: view)
        let m = TerminalInteractionModel(app: app)
        view.touch.model = m
        m.keyboardShown = { true }
        m.dragBegan()
        m.gestureScrollBegan()   // なぞりの始まり（キーボードが出ていたので、配置も止める）
        m.dragged(rows: 4, col: 2, row: 2)
        let before = link.sent.filter { $0["type"]?.stringValue == "screen_input" }.count
        XCTAssertGreaterThan(before, 0, "作り直す前は、なぞりが送られている")
        XCTAssertTrue(m.layoutHeld)

        view.reset()   // 画面を開き直して、端末を作り直した

        XCTAssertFalse(m.layoutHeld, "作り直しで配置の止めも解く")
        m.dragged(rows: 6, col: 2, row: 2)
        let after = link.sent.filter { $0["type"]?.stringValue == "screen_input" }.count
        XCTAssertEqual(after, before, "作り直した後は、前のなぞりを続けない")
    }
}
