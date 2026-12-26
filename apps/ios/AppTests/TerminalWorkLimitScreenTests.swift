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

    private func host(cols: Int, rows: Int) -> TerminalHostView {
        let view = TerminalHostView()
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
                      "\u{1B}[?1049h", "\u{1B}[?1049l", "\n", "\r", "\u{8}"]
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

    /// 上限まで重ねたマスを、行の削除・挿入・画面の入れ替えで「最後に書いた位置」へ動かしてから、さらに重ねる。
    /// 端末は最後のマスを位置で覚えているので、守りが列の前で区切らないと、別の字へ足されて上限を超える
    func testMovingAFullCellUnderTheLastPositionDoesNotLetItGrow() {
        let marks = String(repeating: "\u{301}", count: 15)
        let cases: [(String, String)] = [
            ("行の削除", "\u{1B}[2;1He" + marks + "\u{1B}[1;1Hx\u{1B}[M" + marks),
            ("行の挿入", "\u{1B}[1;1He" + marks + "\u{1B}[2;1Hx\u{1B}[1;1H\u{1B}[L" + marks),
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
