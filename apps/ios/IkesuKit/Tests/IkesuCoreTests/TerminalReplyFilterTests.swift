import Foundation
import XCTest
import IkesuCore

/// 端末が返す応答のうち、PC へ送ってよい形だけを通すかを確かめる。
/// 期待値は Go の `isAllowedTerminalReply`（internal/bridge/android/screen.go）の許可の表から決めた。
/// Go は列の中に1つでも断るものがあると列全部を断るが、ここは断るものだけを捨てて残りを通す（Kotlin の filter と同じ）。
final class TerminalReplyFilterTests: XCTestCase {
    private let E = "\u{1B}"
    private let BEL = "\u{07}"
    private let ST = "\u{1B}\\"

    private func run(_ s: String) -> String {
        String(decoding: TerminalReplyFilter.filter(Data(s.utf8)), as: UTF8.self)
    }

    /// 列を通したとき、列がそのまま残る（通る列）。
    private func passes(_ seq: String) -> Bool { run(seq) == seq }

    /// 列を通したとき、何も残らない（捨てる列）。ふつうの文字も捨てるので、列だけを見る。
    private func drops(_ seq: String) -> Bool { run(seq) == "" }

    // MARK: - 通す

    func testSwiftTermRepliesThatGoAllows() {
        let samples = [
            "\(E)[6;32;16t",                     // セルの大きさ（Kitty）
            "\(E)[4;1200;800t",                  // 画面の画素の大きさ
            "\(E)[6;16;10t",
            "\(E)[4;80;200t",
            "\(E)[0n",                           // 状態の応答 OK
            "\(E)[3;6R",                         // カーソルの位置
            "\(E)[?65;4;1;2;6;21;22;17;28c",     // DA1
            "\(E)[?62;22c",
            "\(E)[>65;20;1c",                    // DA2
            "\(E)[>1;10;0c",
            "\(E)]10;rgb:ffff/ffff/ffff\(BEL)",  // 前景色（BEL で終わる）
            "\(E)]11;rgb:0000/0000/0000\(ST)",   // 背景色（ST で終わる）
            "\(E)]11;rgb:1e1e/1e1e/1e1e\(BEL)",
            "\(E)_Gi=1;OK\(ST)",                 // Kitty の画像の応答
            "\(E)_Gi=42;OK\(BEL)",
        ]
        for s in samples {
            XCTAssertEqual(run(s), s, s)
        }
    }

    func testOptionalParametersThatGoAllows() {
        // Go の表は `[?` と `[>` の後の数字を省いてもよい（DA の形だけを見る）。
        XCTAssertTrue(passes("\(E)[?c"))
        XCTAssertTrue(passes("\(E)[>c"))
        XCTAssertTrue(passes("\(E)[?;c"))
        XCTAssertTrue(passes("\(E)[1;1R"))
        XCTAssertTrue(passes("\(E)[12345;12345R"), "数字は1〜5桁")
        XCTAssertTrue(passes("\(E)[4;12345;1t"), "5桁の境目")
        XCTAssertTrue(passes("\(E)[6;1;99999t"))
    }

    // MARK: - 捨てる

    func testDigitLimitsAreExact() {
        XCTAssertTrue(drops("\(E)[123456;1R"), "6桁は捨てる（1超え）")
        XCTAssertTrue(drops("\(E)[4;123456;1t"), "6桁は捨てる（1超え）")
        XCTAssertTrue(drops("\(E)[6;1;123456t"))
        XCTAssertTrue(drops("\(E)[;1R"), "空の数は捨てる")
    }

    func testWindowMetricNeedsExactlyThePrefixAndThreeParts() {
        XCTAssertTrue(drops("\(E)[5;1;1t"), "4 と 6 以外")
        XCTAssertTrue(drops("\(E)[7;1;1t"))
        XCTAssertTrue(drops("\(E)[6;1t"), "数が足りない")
        XCTAssertTrue(drops("\(E)[6;1;1;1t"), "数が多い")
        XCTAssertTrue(drops("\(E)[6;a;1t"))
    }

    func testStatusAndDaNeedTheExactForm() {
        XCTAssertTrue(drops("\(E)[1n"), "0n 以外の状態")
        XCTAssertTrue(drops("\(E)[00n"))
        XCTAssertTrue(drops("\(E)[?0n"))
        XCTAssertTrue(drops("\(E)[1c"), "DA は ? か > で始まる")
        XCTAssertTrue(drops("\(E)[?1016;2$y"), "DECRQM は捨てる（マウスの形を変えない）")
        XCTAssertTrue(drops("\(E)[I"), "フォーカスの報告")
        XCTAssertTrue(drops("\(E)[A"), "カーソルキー")
    }

    func testOscAndApcAreOnlyForColorsAndKittyAcks() {
        XCTAssertTrue(drops("\(E)]52;c;aGk=\(BEL)"), "クリップボード（OSC 52）")
        XCTAssertTrue(drops("\(E)]100;rgb:0/0/0\(BEL)"), "10; で始まらない")
        XCTAssertTrue(drops("\(E)]1;x\(BEL)"))
        XCTAssertTrue(drops("\(E)]\(BEL)"), "空の OSC")
        XCTAssertTrue(drops("\(E)]10;abc\ndef\(BEL)"), "制御文字を含む")
        XCTAssertTrue(drops("\(E)]10;ab\u{7F}c\(BEL)"), "DEL を含む")
        XCTAssertTrue(drops("\(E)]10;ab\(E)c\(BEL)"), "ESC を含む")
        XCTAssertTrue(drops("\(E)_Pbad\(ST)"), "G で始まらない APC")
        XCTAssertTrue(drops("\(E)_\(ST)"), "空の APC")
        XCTAssertTrue(drops("\(E)_Gi=1;a\nb\(ST)"), "APC の中の制御文字")
    }

    func testUnterminatedStringsAreDropped() {
        XCTAssertTrue(drops("\(E)]10;abc"), "終わりが来ない OSC")
        XCTAssertTrue(drops("\(E)_Gi=1;OK"), "終わりが来ない APC")
        XCTAssertTrue(drops("\(E)[6;32"), "終わりが来ない CSI")
    }

    func testPlainTextAndKeystrokesAreDropped() {
        XCTAssertEqual(run("ls\r"), "")
        XCTAssertEqual(run("hello world\r\n"), "")
        XCTAssertEqual(run(""), "")
        XCTAssertEqual(run("\(E)"), "", "末尾の ESC だけ")
        XCTAssertEqual(run("\(E)M"), "", "ESC M は通さない")
    }

    // MARK: - 混ざったとき

    func testMixedChunkKeepsOnlyTheAllowedReplies() {
        let mixed = "noise\(E)[?1016;2$y\(E)[6;32;16t\(E)]52;c;abc\(BEL)\(E)[4;960;640t\(E)[0n"
        XCTAssertEqual(run(mixed), "\(E)[6;32;16t\(E)[4;960;640t\(E)[0n")
    }

    func testAllowedReplyNextToADisallowedTailKeepsOnlyTheReply() {
        // Go は列の中に1つでも断るものがあると全部断る。ここは断る部分だけを捨て、通る応答は残す。
        XCTAssertEqual(run("\(E)[6;32;16tls"), "\(E)[6;32;16t")
        XCTAssertEqual(run("\(E)]10;abc\ndef\(BEL)\(E)[0n"), "\(E)[0n")
    }

    // MARK: - 結合文字（印の直後の U+0301）

    func testCombiningMarkNextToAReplyIsDroppedOrKeptByTheReplyOnly() {
        XCTAssertEqual(run("\(E)[0n\u{301}"), "\(E)[0n", "応答の後ろの結合文字は、ふつうの文字として捨てる")
        XCTAssertEqual(run("\(E)\u{301}[0n"), "", "ESC の後ろに結合文字が来たら、応答ではない")
        XCTAssertEqual(run("\(E)]10;x\u{301}\(BEL)"), "\(E)]10;x\u{301}\(BEL)", "色の応答の中の結合文字は、制御文字ではないので通る（Go と同じ）")
        XCTAssertEqual(run("\(E)[6;1;1t\u{301}\(E)[0n"), "\(E)[6;1;1t\(E)[0n")
    }

    // MARK: - でたらめな列

    /// 出力は、通る応答だけからできていること（同じ入力を2回通しても変わらない）。
    func testRandomBytesGiveOnlyAllowedRepliesAndAreStable() {
        var seed: UInt64 = 0xC0FFEE
        func next() -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return seed >> 33 }
        let alphabet: [UInt8] = Array(E.utf8) + Array("[]_G\\;?>0123456789ncRtyx$".utf8) + [0x07, 0x0a, 0x7f, 0x9b, 0x41]
        for _ in 0..<2000 {
            let n = Int(next() % 60) + 1
            let input = Data((0..<n).map { _ in alphabet[Int(next() % UInt64(alphabet.count))] })
            let once = TerminalReplyFilter.filter(input)
            XCTAssertLessThanOrEqual(once.count, input.count)
            XCTAssertEqual(TerminalReplyFilter.filter(once), once, "通した結果を、もう一度通しても変わらない")
            // 出力は、通る応答だけ（先頭が ESC で、断る形を含まない）。
            XCTAssertTrue(once.isEmpty || once.first == 0x1B, "出力は ESC で始まる応答だけ")
            XCTAssertFalse(String(decoding: once, as: UTF8.self).contains("ls"), "ふつうの文字は出ない")
        }
    }
}
