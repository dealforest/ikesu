import XCTest
import UIKit
import IkesuCore
@testable import Ikesu

/// 守りを通った列を本物の端末に食べさせて、1マスに重なる文字・行の挿入・画像の表示の量が、決めた範囲に収まるかを見る（設計 5.2）。
/// 上限の決まりそのものは IkesuCoreTests の TerminalWorkLimitTests。ここは、SwiftTerm の側の判定（どの文字が新しいマスを取るか・どこにつなぐか）と合っているかを見る
@MainActor final class TerminalWorkLimitScreenTests: XCTestCase {
    private var window: UIWindow!

    override func setUp() async throws {
        window = UIWindow(windowScene: try testWindowScene())
        window.isHidden = false
    }

    override func tearDown() async throws {
        window.isHidden = true
        window = nil
    }

    private func host(cols: Int, rows: Int, feedBudget: Duration = .seconds(60)) -> TerminalHostView {
        let view = TerminalHostView(feedBudget: feedBudget)
        window.addSubview(view)
        view.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        view.layoutIfNeeded()
        let cell = view.cellSize
        view.frame = CGRect(x: 0, y: 0, width: CGFloat(cols) * CGFloat(cell.width) + 0.5, height: CGFloat(rows) * CGFloat(cell.height) + 0.5)
        view.layoutIfNeeded()
        return view
    }

    private func filter(cols: Int, rows: Int) -> TerminalInputFilter {
        var f = TerminalInputFilter()
        f.setTerminalSize(cols: cols, rows: rows)
        return f
    }

    /// 守りが「新しいマスの字」とした文字は、端末でも、1文字ずつ別のマスに出る。
    /// 1つでも違うと、守りの数え直しの後も端末は前のマスに足し続け、上限が効かなくなる。
    /// 漢字・ハングルの音節・私用領域・未割り当ては、同じ扱いの文字が並ぶので、間を飛ばして見る（SwiftTerm の版を上げる時に見る物）
    func testEveryCharacterTheGuardTreatsAsANewCellTakesItsOwnCell() {
        let view = host(cols: 80, rows: 24)
        var checked = 0
        var chunk: [Unicode.Scalar] = []
        func flush() {
            view.feed(Data("\u{1B}[H\u{1B}[2J".utf8))
            view.feed(Data(String(String.UnicodeScalarView(chunk)).utf8))
            let cells = view.cellRows().joined().filter { $0 != "" && $0 != " " }
            if cells.map({ Array($0.unicodeScalars) }) != chunk.map({ [$0] }) {
                let shown = Set(cells.filter { $0.unicodeScalars.count == 1 }.map { $0.unicodeScalars.first! })
                let bad = chunk.filter { !shown.contains($0) }.prefix(10).map { "U+" + String($0.value, radix: 16) }
                XCTFail("自分のマスに出ない文字がある: \(bad)、重なったマス: \(cells.filter { $0.unicodeScalars.count > 1 }.prefix(5))")
            }
            checked += chunk.count
            chunk = []
        }
        for v in UInt32(0xA0)...0x10FFFF {
            guard let s = Unicode.Scalar(v) else { continue }
            switch s.properties.generalCategory {
            case .privateUse, .unassigned: if v % 997 != 0 { continue }
            case .otherLetter: if s.properties.isIdeographic || (0xAC00...0xD7A3).contains(v), v % 61 != 0 { continue }
            default: break
            }
            if (0x1F1E6...0x1F1FF).contains(v) { continue }   // 国旗の文字は、2つで1マス（3つ目はつながらない）
            var f = TerminalInputFilter()
            if f.filter(Data(("\r" + String(s)).utf8)).count == 1 { continue }   // 列・制御文字の直後に捨てる = 前の字に足す文字
            chunk.append(s)
            if chunk.count == 900 { flush() }   // 幅 2 でも 1 画面（1,920 マス）に収まる
        }
        flush()
        XCTAssertGreaterThan(checked, 30_000, "見た文字の数")
    }

    /// 重ねる文字・つなぐ文字に、行の移動・画面の入れ替え・位置の移動をでたらめに混ぜても、どのマスも上限を超えない
    func testNoCellGrowsPastTheLimitUnderRandomEdits() {
        let pieces = ["e", "x", "👩", "👩", "क", "🇯", "🇵", "漢", "\u{301}", "\u{301}\u{301}\u{301}\u{301}", "\u{94D}", "\u{200D}", "\u{200D}", "\u{200D}👩", "\u{94D}\u{200D}क",
                      "\u{FE0F}", "🏽", "\u{200B}", "\u{1161}", "\u{1B}[m", "\u{1B}[H", "\u{1B}[2;1H", "\u{1B}[M", "\u{1B}[L", "\u{1B}[P", "\u{1B}[@", "\u{1B}[S", "\u{1B}[T",
                      "\u{1B}[?1049h", "\u{1B}[?1049l", "\u{1B}7", "\u{1B}8", "\u{1B}[1;20H", "\u{1B}[1;20H漢", "\n", "\r", "\u{8}"]
        var seed: UInt64 = 20_261_227
        func next(_ n: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(n))
        }
        for round in 0..<20 {
            let view = host(cols: 20, rows: 4)
            defer { view.removeFromSuperview() }
            var f = filter(cols: 20, rows: 4)
            let input = (0..<4_000).map { _ in pieces[next(pieces.count)] }.joined()
            view.feed(f.filter(Data(input.utf8)))
            let most = view.cellRows().joined().map { $0.unicodeScalars.count }.max() ?? 0
            XCTAssertLessThanOrEqual(most, 16, "\(round) 回目: 1マスに \(most) 個")
        }
    }

    /// 端末は、2つ続いた国旗の文字を1マスにまとめる（間に列があってもまとめる）。そのマスには、ほかの文字が重ならない
    /// （重なると、守りが数えた字と端末の表に入る字が変わり、種類の上限が効かない）
    func testNothingIsStackedOnAFlagCell() {
        let marks = "\u{301}\u{302}"
        for (name, input) in [("続けて", "🇯🇵" + marks), ("間に列", "🇯\u{1B}[m🇵" + marks), ("間に印", "🇯" + marks + "🇵" + marks)] {
            let view = host(cols: 20, rows: 4)
            defer { view.removeFromSuperview() }
            view.feed(Data(input.utf8))
            XCTAssertTrue(view.cellRows()[0].contains { $0.unicodeScalars.contains("\u{301}") }, "対照（守りなし、\(name)）: 印が重なる")
            let guarded = host(cols: 20, rows: 4)
            defer { guarded.removeFromSuperview() }
            var f = filter(cols: 20, rows: 4)
            guarded.feed(f.filter(Data(input.utf8)))
            XCTAssertEqual(guarded.cellRows()[0].filter { $0 != "" && $0 != " " }, ["🇯🇵"], name)
        }
    }

    /// 上限まで重ねたマスを、行の削除・挿入・画面の入れ替えで「最後に書いた位置」へ動かしてから、さらに重ねる。折り返しが切れた端末の右の端でも重ねる。
    /// 端末は最後のマスを位置で覚えているので、守りが列の前で区切らないと、別の字へ足されて上限を超える
    func testMovingAFullCellUnderTheLastPositionDoesNotLetItGrow() {
        let marks = String(repeating: "\u{301}", count: 15)
        let cases: [(String, String)] = [
            ("行の削除", "\u{1B}[2;1He" + marks + "\u{1B}[1;1Hx\u{1B}[M" + marks),
            ("行の挿入", "\u{1B}[1;1He" + marks + "\u{1B}[2;1Hx\u{1B}[1;1H\u{1B}[L" + marks),
            ("保存なしの ESC 8 の後の、右の端の幅 2 の字", "\u{1B}8\u{1B}[1;1H" + String(repeating: "x", count: 20) + String(repeating: "漢" + marks, count: 50)),
            ("保存なしの ?1049l の後の、右の端の幅 2 の字", "\u{1B}[?1049l\u{1B}[1;1H" + String(repeating: "x", count: 20) + String(repeating: "漢" + marks, count: 50)),
            ("画面の入れ替え", "\u{1B}[1;1He" + marks + "\u{1B}[?1049h\u{1B}[1;1Hx\u{1B}[?1049l" + marks),
        ]
        for (name, input) in cases {
            let view = host(cols: 20, rows: 4)
            defer { view.removeFromSuperview() }
            var f = filter(cols: 20, rows: 4)
            view.feed(f.filter(Data(input.utf8)))
            XCTAssertEqual(view.cellRows().joined().map { $0.unicodeScalars.count }.max(), 16, name)
        }
    }

    /// 1マスに足し続ける・全部のマスに重ねる・絵文字をつなぎ続ける。どれも1秒以内に返り、後の字が出る
    func testStackedCharactersReturnInTime() {
        let mark = "\u{301}"
        let cases: [(String, String)] = [
            ("1マスに3万個", "e" + String(repeating: mark, count: 30_000)),
            ("全部のマスに60個ずつ", String(repeating: "e" + String(repeating: mark, count: 60), count: 1_920)),
            ("列を挟む", "e" + String(repeating: mark + "\u{1B}[m", count: 10_000)),
            ("絵文字をつなぐ", String(repeating: "👩\u{200D}", count: 10_000)),
        ]
        for (name, input) in cases {
            let view = host(cols: 80, rows: 24)
            defer { view.removeFromSuperview() }
            var f = filter(cols: 80, rows: 24)
            let bytes = f.filter(Data(input.utf8))
            let start = ContinuousClock.now
            view.feed(bytes)
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(1), name)
            view.feed(f.filter(Data("\r\nok".utf8)))
            XCTAssertTrue(view.cellRows().map { $0.joined() }.joined(separator: "\n").contains("ok"), name)
        }
    }

    /// 履歴が一杯の端末で、行と文字の挿入・削除・スクロールを、大きな数で送り続ける
    func testEditingWithHugeCountsReturnsInTime() {
        let view = host(cols: 80, rows: 24)
        var f = filter(cols: 80, rows: 24)
        view.feed(f.filter(Data((String(repeating: "行\r\n", count: 2_100) + "\u{1B}[H").utf8)))
        for final in "LMST@PX" {
            let bytes = f.filter(Data(String(repeating: "\u{1B}[65535\(final)", count: 4_000).utf8))
            let start = ContinuousClock.now
            view.feed(bytes)
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(1), "\(final)")
        }
        view.feed(f.filter(Data("\u{1B}[Hok".utf8)))
        XCTAssertTrue(view.cellRows()[0].joined().hasPrefix("ok"))
    }

    /// 上限の中の列でも、重い物を1通（48 KB）に詰めると、全部で数秒〜数十秒かかる。その間も主スレッドを長く続けて止めず、画面の操作に番が回る。
    /// ほかの作業の重さに左右されないように、主スレッドが使った CPU 時間で測る
    func testHeavyOutputLeavesTurnsForTheScreen() async throws {
        let esc = "\u{1B}"
        func fill(_ piece: String) -> String { String(repeating: piece, count: 48_000 / piece.utf8.count) }
        let picture = "\(esc)_Ga=t,t=d,f=24,s=2,v=2,i=1,m=0;/wAA/wAA/wAA/wAA\(esc)\\"
        let png = UIGraphicsImageRenderer(size: CGSize(width: 4_000, height: 4_000), format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }()).pngData { c in
            UIColor.red.setFill(); c.fill(CGRect(x: 0, y: 0, width: 4_000, height: 4_000))
        }.base64EncodedString()
        var pieces: [String] = []
        var rest = Substring(png)
        while !rest.isEmpty { pieces.append(String(rest.prefix(4_096))); rest = rest.dropFirst(4_096) }
        let largePicture = pieces.enumerated().map { n, data in
            "\(esc)_G" + (n == 0 ? "a=t,t=d,f=100,i=2," : "") + "m=\(n == pieces.count - 1 ? 0 : 1);\(data)\(esc)\\"
        }.joined()
        let many = picture + (1...10_000).map { "\(esc)_Ga=p,U=1,i=1,p=\($0),c=1,r=1;\(esc)\\" }.joined()
        let cases: [(String, String, String)] = [
            ("画面 8 枚分の置き換え", picture, fill("\(esc)[H\(esc)_Ga=p,i=1,p=1,c=200,r=70,C=1;\(esc)\\")),
            ("大きい PNG を1マスに置き換え", largePicture, fill("\(esc)_Ga=p,i=2,p=1,c=1,r=1,C=1;\(esc)\\")),
            ("表示を1万個置いた後の、無い画像の削除", many, fill("\(esc)_Ga=d,d=I,i=9;\(esc)\\")),
            ("行数いっぱいのスクロール", "", fill("\(esc)[35T")),
            ("画面の消去", "", fill("\(esc)[2J")),
        ]
        func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }
        for (name, before, input) in cases {
            let ready = host(cols: 50, rows: 35, feedBudget: .milliseconds(10))
            defer { ready.removeFromSuperview() }
            var f = filter(cols: 50, rows: 35)
            ready.feed(f.filter(Data(before.utf8)))
            while ready.hasWaitingOutput { try await Task.sleep(for: .milliseconds(5)) }
            // 測る区切りは、番が回って来た時だけ。区切りの間に使った時間は、続きの分も含めて全部数える
            var longest = 0.0, last = cpu(), left = Int.max, resumed = 0
            func turn() {
                let now = cpu()
                longest = max(longest, now - last)
                last = now
                if ready.waitingByteCount < left { resumed += 1; left = ready.waitingByteCount }
            }
            ready.feed(f.filter(Data(input.utf8)))
            turn()
            let limit = ContinuousClock.now + .seconds(20)
            while resumed < 4, ready.hasWaitingOutput, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(1))
                turn()
            }
            XCTAssertGreaterThanOrEqual(resumed, 4, "\(name): 番を回した後に、続きが進まない")
            XCTAssertLessThan(longest, 1, name)
            ready.reset()   // 残りを捨てる（全部を待つと数十秒）
            ready.feed(Data("ok".utf8))
            while ready.hasWaitingOutput { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(ready.cellRows()[0].joined().hasPrefix("ok"), name)
        }
    }

    /// 短くて重い出力を続けて渡されても（画面が開く前に届いていた分を、まとめて出す時など）、時間は合わせて数える
    func testShortHeavyPiecesShareOneBudget() async throws {
        let view = host(cols: 50, rows: 35, feedBudget: .milliseconds(10))
        var f = filter(cols: 50, rows: 35)
        view.feed(f.filter(Data("\u{1B}_Ga=t,t=d,f=24,s=2,v=2,i=1,m=0;/wAA/wAA/wAA/wAA\u{1B}\\".utf8)))
        while view.hasWaitingOutput { try await Task.sleep(for: .milliseconds(5)) }
        let pieces = (0..<200).map { _ in f.filter(Data("\u{1B}[H\u{1B}_Ga=p,i=1,p=1,c=200,r=70,C=1;\u{1B}\\".utf8)) }
        XCTAssertLessThanOrEqual(pieces.map(\.count).max() ?? .max, 64, "前提: 1回分より短い")
        for piece in pieces { view.feed(piece) }   // 間に、番を回さない
        XCTAssertGreaterThan(view.waitingByteCount, pieces.map(\.count).reduce(0, +) / 2, "短い物を、続けて全部食べさせた")
    }

    /// 続けて動いている間の、ほかの仕事（届いた通の解析など）の時間も数える。画面に番を回していないので
    func testTimeSpentBetweenFeedsCountsAgainstTheBudget() async throws {
        let view = host(cols: 50, rows: 35, feedBudget: .milliseconds(10))
        for _ in 0..<50 {
            view.feed(Data("a".utf8))
            let until = ContinuousClock.now + .milliseconds(1)
            while ContinuousClock.now < until {}
        }
        XCTAssertGreaterThan(view.waitingByteCount, 25)
        while view.hasWaitingOutput { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertEqual(view.cellRows()[0].joined(), String(repeating: "a", count: 50))
        try await Task.sleep(for: .milliseconds(30))   // 使ってよい時間より長く空ける
        await withCheckedContinuation { done in   // 主スレッドの手が空く
            let idle = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 0) { _, _ in done.resume() }
            CFRunLoopAddObserver(CFRunLoopGetMain(), idle, .commonModes)
        }
        view.feed(Data("b".utf8))
        XCTAssertFalse(view.hasWaitingOutput, "手が空いた後は数え直すので、待たせない")
        XCTAssertTrue(view.cellRows()[1].joined().hasPrefix("b"))
    }

    /// 番号を変えながら画面いっぱいの画像を置き続けても、守りを通るのは画面 8 枚分まで
    func testStackedImagesStopAtEightScreens() {
        let view = host(cols: 50, rows: 20)
        var f = filter(cols: 50, rows: 20)
        view.feed(f.filter(Data("\u{1B}_Ga=t,t=d,f=24,s=2,v=2,i=1,m=0;/wAA/wAA/wAA/wAA\u{1B}\\".utf8)))
        let input = (1...200).map { "\u{1B}[H\u{1B}_Ga=p,i=1,p=\($0),c=50,r=20,C=1;\u{1B}\\" }.joined()
        let bytes = f.filter(Data(input.utf8))
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self).components(separatedBy: "a=p").count - 1, 8)
        let start = ContinuousClock.now
        view.feed(bytes)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        view.feed(f.filter(Data("\u{1B}[Hok".utf8)))
        XCTAssertTrue(view.cellRows()[0].joined().hasPrefix("ok"))
    }
}
