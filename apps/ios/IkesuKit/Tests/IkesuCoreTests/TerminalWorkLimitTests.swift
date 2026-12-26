import XCTest
@testable import IkesuCore

/// 端末に重い仕事をさせる列の上限（設計 5.2「1マスに重なる文字」・表2 の行と文字の挿入・表3 の置いている表示の合計）
final class TerminalWorkLimitTests: XCTestCase {
    private let mark = "\u{301}"
    private let joiner = "\u{200D}"
    private let esc = "\u{1B}"

    private func run(_ input: String, size: (Int, Int)? = nil, limits: TerminalInputFilter.Limits = .init()) -> String {
        var f = TerminalInputFilter(limits: limits)
        if let size { f.setTerminalSize(cols: size.0, rows: size.1) }
        return String(decoding: f.filter(Data(input.utf8)), as: UTF8.self)
    }
    private func repeated(_ s: String, _ n: Int) -> String { String(repeating: s, count: n) }

    /// 本物の文章・絵文字は、1バイトも変わらない
    func testOrdinaryClustersPassUnchanged() {
        let samples = [
            "e\u{301}a\u{308}", "か\u{3099}ハ\u{309A}", "👍🏽", "❤️", "👩‍👩‍👧‍👦", "👩🏻‍❤️‍💋‍👨🏻", "🏳️‍🌈", "👁️‍🗨️", "🇯🇵🇺🇸",
            "🏴\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}", "क\u{94D}\u{200D}ष", "ก\u{E34}\u{E48}", "각\u{1112}\u{1161}\u{11AB}",
            "\u{10EEEE}\u{305}\u{30D}\u{30E}", "1\u{FE0F}\u{20E3}", "۱\u{200C}ب",
        ]
        for s in samples { XCTAssertEqual(run(s), s, s.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " ")) }
    }

    /// 1マスに重なるのは、元の字を入れて16個まで。超えた分だけを捨て、次の字はふつうに通る
    func testMarksOnOneCellStopAtTheLimit() {
        XCTAssertEqual(run("e" + repeated(mark, 15) + "x"), "e" + repeated(mark, 15) + "x", "16個ちょうど")
        XCTAssertEqual(run("e" + repeated(mark, 16) + "x"), "e" + repeated(mark, 15) + "x", "17個目を捨てる")
        XCTAssertEqual(run("e" + repeated(mark, 30_000) + "x" + mark), "e" + repeated(mark, 15) + "x" + mark, "次の字からは、数え直す")
        XCTAssertEqual(run(repeated("か" + repeated("\u{3099}", 500), 3)), repeated("か" + repeated("\u{3099}", 15), 3), "どのマスでも同じ")
    }

    /// 幅の無い文字の、どの種類でも同じ（数え直しの起点にならない）
    func testEveryZeroWidthKindCountsTowardTheSameCell() {
        let kinds = ["\u{301}", "\u{903}", "\u{20DD}", "\u{200B}", "\u{2028}", "\u{2029}", "\u{FE0F}", "🏽", "\u{1161}", "\u{11AB}", "\u{D7B0}", "\u{E0067}", "\u{202E}", "\u{2060}"]
        for k in kinds {
            let out = run("e" + repeated(k, 40) + repeated(mark, 40))
            XCTAssertEqual(out.unicodeScalars.count, 16, "U+\(String(k.unicodeScalars.first!.value, radix: 16))")
        }
        XCTAssertEqual(run("e" + repeated("\u{AD}", 20)), "e" + repeated("\u{AD}", 20), "U+00AD だけは、幅 1 の字")
    }

    /// 列・制御文字を挟んだ後は、新しいマスの字が来るまで足せない（最後に書いた位置には、別の字が入っていることがある）
    func testNothingCanBeAddedToACellAfterAControl() {
        for control in ["\(esc)[m", "\(esc)[H", "\(esc)[M", "\(esc)[?1049h", "\(esc)[?1049l", "\(esc)7", "\n", "\r", "\u{8}", "\u{7}", "\(esc)]0;t\u{7}"] {
            XCTAssertEqual(run("e" + control + mark + joiner + mark + "x" + mark), "e" + control + "x" + mark, control.debugDescription)
        }
        XCTAssertEqual(run(mark + "a"), "a", "まだ何も書いていない時も足せない")
        var f = TerminalInputFilter()
        _ = f.filter(Data("e".utf8))
        f.reset()
        XCTAssertEqual(f.filter(Data((mark + "a").utf8)), Data("a".utf8), "作り直した後も同じ")
    }

    /// ZWJ は、次の字と1つにつながる時だけ、その字と一緒に渡す。ZWJ で終わるマスを、端末に残さない
    func testJoinerIsSentOnlyTogetherWithTheCharacterItJoins() {
        XCTAssertEqual(run("👩" + joiner), "👩", "続きを待つ")
        XCTAssertEqual(run("👩" + joiner + "a"), "👩a", "つながらない字")
        XCTAssertEqual(run("👩" + joiner + "漢"), "👩漢")
        XCTAssertEqual(run("👩" + joiner + "\(esc)[m👩"), "👩\(esc)[m👩", "列を挟んだら、つながない")
        XCTAssertEqual(run("👩" + joiner + mark), "👩" + mark, "幅の無い文字が続く時も、ZWJ を残さない")
        XCTAssertEqual(run("👩" + joiner + joiner + "👩"), "👩" + joiner + "👩", "ZWJ が続いても1つ")
        XCTAssertEqual(run(joiner + "👩"), "👩")
    }

    /// 呼び出しの切れ目をまたいでも、同じ結果になる
    func testSplitInputGivesTheSameResult() {
        let bytes = Array(("👩‍👩‍👧‍👦e" + repeated(mark, 20) + joiner + "\(esc)[m" + mark + "か\u{3099}").utf8)
        let whole = run(String(decoding: bytes, as: UTF8.self))
        for cut in 1..<bytes.count {
            var f = TerminalInputFilter()
            XCTAssertEqual(f.filter(Data(bytes[..<cut])) + f.filter(Data(bytes[cut...])), Data(whole.utf8), "\(cut) バイト目")
        }
    }

    /// つながる絵文字を並べ続けても、1マスは16個まで。入りきらない字は、新しいマスに出る（消えない）
    func testEndlessJoinedEmojiIsSplitIntoCells() {
        let out = run("👩" + repeated(joiner + "👩", 1_000))
        XCTAssertEqual(out.unicodeScalars.filter { $0 == "👩" }.count, 1_001, "字は1つも消えない")
        XCTAssertLessThanOrEqual(out.map { $0.unicodeScalars.count }.max() ?? 0, 16)
    }

    /// 国旗の文字には、何も重ねない。端末は2つ続いた国旗の文字を1マスにまとめる（間に列があってもまとめる）ので、重ねると、数えた字と端末に入る字が変わる
    func testNothingIsStackedOnFlagLetters() {
        XCTAssertEqual(run("🇯🇵" + mark + "\u{FE0F}" + "🏽" + "x" + mark), "🇯🇵x" + mark)
        XCTAssertEqual(run("🇯" + mark + "🇵"), "🇯🇵")
        XCTAssertEqual(run("🇯\(esc)[m🇵" + mark), "🇯\(esc)[m🇵", "間に列があっても、端末はまとめる")
        XCTAssertEqual(run("🇯🇵" + joiner + "👩"), "🇯🇵👩")
    }

    /// 端末の字の表に入る種類の上限。もう入っている字は、上限の後も出る
    func testDistinctClustersStopAtTheLimit() {
        var limits = TerminalInputFilter.Limits()
        limits.cellKinds = 3
        let text = "a" + mark + "b" + mark + "😀" + "c" + mark + "😁" + "a" + mark + "😀" + "漢"
        XCTAssertEqual(run(text, limits: limits), "a" + mark + "b" + mark + "😀" + "c" + "\u{FFFD}" + "a" + mark + "😀" + "漢")
        let family = "👩" + joiner + "👧"   // 種類は3つ（👩・👩ZWJ・👩ZWJ👧）
        XCTAssertEqual(run(family, limits: limits), family)
        limits.cellKinds = 2
        XCTAssertEqual(run(family, limits: limits), "👩\u{FFFD}", "つながりを作れなければ、別のマスの字として扱う")
        var f = TerminalInputFilter(limits: limits)
        _ = f.filter(Data(("a" + mark + "b" + mark).utf8))
        f.reset()
        XCTAssertEqual(f.filter(Data(("c" + mark).utf8)), Data(("c" + mark).utf8), "端末を作り直したら、数え直す")
    }

    /// 行・文字の挿入・削除・スクロールは、画面の行数・列数まで
    func testEditingSequencesStopAtTheScreenSize() {
        let size = (50, 20)
        for (finals, limit) in [("LMST", 20), ("@PX", 50)] {
            for f in finals {
                for ok in ["\(esc)[\(f)", "\(esc)[0\(f)", "\(esc)[\(limit)\(f)"] {
                    XCTAssertEqual(run(ok + "x", size: size), ok + "x")
                }
                for bad in ["\(esc)[\(limit + 1)\(f)", "\(esc)[65535\(f)", "\(esc)[1;\(limit + 1)\(f)"] {
                    XCTAssertEqual(run(bad + "x", size: size), "x")
                }
            }
        }
        XCTAssertEqual(run("\(esc)[65535H\(esc)[999Cx", size: size), "\(esc)[65535H\(esc)[999Cx", "カーソルの移動は、今までどおり")
    }

    // MARK: - 置いている表示の合計

    private func show(_ image: Int, _ placement: Int, _ c: Int, _ r: Int, virtual: Bool = false) -> String {
        "\(esc)_Ga=p,\(virtual ? "U=1," : "")i=\(image),p=\(placement),c=\(c),r=\(r);\(esc)\\"
    }
    private func remove(_ image: Int, _ placement: Int) -> String { "\(esc)_Ga=d,d=i,i=\(image),p=\(placement);\(esc)\\" }
    /// 小さくする置き換えの前に、守りが足す列
    private func clear(_ image: Int, _ placement: Int) -> String { "\(esc)_Ga=d,d=i,i=\(image),p=\(placement),q=2;\(esc)\\" }
    private func removeImage(_ image: Int) -> String { "\(esc)_Ga=d,d=I,i=\(image);\(esc)\\" }

    /// 画面 8 枚分まで置ける。消した分・置き換えた分は空く
    func testPlacedImagesStopAtEightScreens() {
        var f = TerminalInputFilter()
        f.setTerminalSize(cols: 50, rows: 20)
        func passes(_ s: String) -> Bool { f.filter(Data(s.utf8)) == Data(s.utf8) }
        for p in 1...8 { XCTAssertTrue(passes(show(1, p, 50, 20)), "\(p) 枚目") }
        XCTAssertFalse(passes(show(1, 9, 1, 1)), "9枚目は、1マスでも置けない")
        XCTAssertTrue(passes(show(1, 8, 50, 20)), "同じ番号の置き換えは、増えない")
        XCTAssertFalse(passes(show(1, 8, 51, 20)), "大きくなる置き換えは、合計で見る")
        XCTAssertTrue(passes(show(2, 1, 50, 20, virtual: true)), "仮想の配置は、それだけでは絵を作らない")
        XCTAssertTrue(passes(remove(1, 8)))
        XCTAssertTrue(passes(show(1, 9, 50, 20)), "消した分は空く")
        XCTAssertTrue(passes(remove(1, 77)), "置いていない番号を消しても、合計は変わらない")
        XCTAssertFalse(passes(show(1, 10, 1, 1)))
        XCTAssertTrue(passes(removeImage(1)))
        for p in 1...8 { XCTAssertTrue(passes(show(3, p, 50, 20)), "画像ごと消した分も空く") }
        f.reset()
        f.setTerminalSize(cols: 50, rows: 20)
        for p in 1...8 { XCTAssertTrue(passes(show(1, p, 50, 20)), "作り直したら、数え直す") }
        XCTAssertEqual(f.filter(Data(show(1, 8, 10, 10).utf8)), Data((clear(1, 8) + show(1, 8, 10, 10)).utf8))
        XCTAssertTrue(passes(show(1, 8, 50, 20)), "大きくする置き換えは、前の大きさを引いてから数える")
    }

    /// 小さくする置き換えの前には、前の表示を消す列を足す。SwiftTerm は、切り抜きの範囲が画像の外だと前の表示を消さずに戻るので、消さないと大きな絵が残る。
    /// 同じ大きさ・大きくする置き換え・初めての表示には足さない（ikesu のふだんの出力は変わらない）
    func testShrinkingAPlacementClearsTheOldOneFirst() {
        var f = TerminalInputFilter()
        f.setTerminalSize(cols: 50, rows: 20)
        func feed(_ s: String) -> String { String(decoding: f.filter(Data(s.utf8)), as: UTF8.self) }
        XCTAssertEqual(feed(show(1, 1, 10, 10)), show(1, 1, 10, 10))
        XCTAssertEqual(feed(show(1, 1, 20, 5)), show(1, 1, 20, 5), "同じ面積")
        XCTAssertEqual(feed(show(1, 1, 20, 10)), show(1, 1, 20, 10), "大きくする")
        let outside = "\(esc)_Ga=p,i=1,p=1,c=1,r=1,x=999;\(esc)\\"
        XCTAssertEqual(feed(outside), clear(1, 1) + outside)
        XCTAssertEqual(feed(show(1, 1, 5, 5)), show(1, 1, 5, 5))
        XCTAssertEqual(feed(show(1, 1, 5, 5, virtual: true)), clear(1, 1) + show(1, 1, 5, 5, virtual: true), "仮想の配置への置き換え")
        XCTAssertEqual(feed(show(1, 0, 5, 5, virtual: true)), show(1, 0, 5, 5, virtual: true))
    }

    /// 番号の無い仮想の配置は、端末の中で置き換わらずに増えるので、1回ごとに1つと数える
    func testUnnumberedVirtualPlacementsAreCountedEveryTime() {
        var limits = TerminalInputFilter.Limits()
        limits.kittyPlacements = 3
        var f = TerminalInputFilter(limits: limits)
        func passes(_ s: String) -> Bool { f.filter(Data(s.utf8)) == Data(s.utf8) }
        let one = show(1, 0, 1, 1, virtual: true)
        for n in 1...3 { XCTAssertTrue(passes(one), "\(n) 回目") }
        XCTAssertFalse(passes(one), "上限の後")
        XCTAssertTrue(passes(removeImage(1)))
        XCTAssertTrue(passes(one), "画像ごと消すと空く")
        f.reset()
        for n in 1...3 { XCTAssertTrue(passes(one), "作り直した後の \(n) 回目") }
    }

    /// 転送の途中の異常で画像ごと消えた時も、その画像の表示の分が空く
    func testPlacementsOfAnInterruptedImageAreForgotten() {
        var f = TerminalInputFilter()
        f.setTerminalSize(cols: 50, rows: 20)
        func feed(_ s: String) -> String { String(decoding: f.filter(Data(s.utf8)), as: UTF8.self) }
        for p in 1...8 { XCTAssertEqual(feed(show(5, p, 50, 20)), show(5, p, 50, 20)) }
        _ = feed("\(esc)_Ga=t,t=d,f=24,s=2,v=2,i=5,m=1;AAAA\(esc)\\")
        XCTAssertTrue(feed("\(esc)_Gx\(esc)\\").contains("d=I,i=5"), "前提: 途中の異常で、画像ごと消す")
        XCTAssertEqual(feed(show(6, 1, 50, 20)), show(6, 1, 50, 20))
    }

    /// 画面が狭くなって上限を超えていても、小さくする置き換えは通る（そうしないと、古い大きな絵が残り続ける）
    func testShrinkingAPlacementIsAllowedAfterTheScreenShrinks() {
        var f = TerminalInputFilter()
        f.setTerminalSize(cols: 100, rows: 40)
        func passes(_ s: String) -> Bool { f.filter(Data(s.utf8)) == Data(s.utf8) }
        for p in 1...8 { XCTAssertTrue(passes(show(1, p, 100, 40))) }
        f.setTerminalSize(cols: 50, rows: 20)
        for p in 1...8 { XCTAssertEqual(f.filter(Data(show(1, p, 50, 20).utf8)), Data((clear(1, p) + show(1, p, 50, 20)).utf8), "\(p)") }
        XCTAssertFalse(passes(show(1, 9, 1, 1)))
    }

    /// 数の上限（仮想の配置も数える）
    func testNumberOfPlacementsIsLimited() {
        var limits = TerminalInputFilter.Limits()
        limits.kittyPlacements = 2
        var f = TerminalInputFilter(limits: limits)
        func passes(_ s: String) -> Bool { f.filter(Data(s.utf8)) == Data(s.utf8) }
        XCTAssertTrue(passes(show(1, 0, 1, 1, virtual: true)))
        XCTAssertTrue(passes(show(1, 1, 1, 1)))
        XCTAssertFalse(passes(show(2, 1, 1, 1)))
        XCTAssertTrue(passes(show(1, 1, 2, 2)), "置き換えは通る")
        XCTAssertTrue(passes(remove(1, 1)))
        XCTAssertTrue(passes(show(2, 1, 1, 1)))
        XCTAssertTrue(passes(removeImage(1)))
        XCTAssertTrue(passes(show(2, 2, 1, 1)))
    }
}
