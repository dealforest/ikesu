import Foundation
import os
import ImageIO
import XCTest
import zlib
import IkesuCore

/// 設計 5.2 の表1〜3 の「通す」「捨てる」を、行ごとに確かめる。期待値は表から決めた。
final class TerminalInputFilterTests: XCTestCase {
    private typealias Filter = TerminalInputFilter
    private let E = "\u{1B}"
    private let BEL = "\u{07}"
    private let ST = "\u{1B}\\"

    // MARK: - 試験の部品

    private func filter(_ parts: [[UInt8]], limits: Filter.Limits = Filter.Limits(), size: (Int, Int) = (80, 24)) -> [UInt8] {
        Self.filter(parts, limits: limits, size: size)
    }

    private static func filter(_ parts: [[UInt8]], limits: Filter.Limits = Filter.Limits(), size: (Int, Int) = (80, 24)) -> [UInt8] {
        var f = Filter(limits: limits)
        f.setTerminalSize(cols: size.0, rows: size.1)
        var out: [UInt8] = []
        for p in parts { out += Array(f.filter(Data(p))) }
        return out
    }

    private func run(_ s: String, limits: Filter.Limits = Filter.Limits(), size: (Int, Int) = (80, 24)) -> String {
        String(decoding: filter([Array(s.utf8)], limits: limits, size: size), as: UTF8.self)
    }

    private func runBytes(_ b: [UInt8], limits: Filter.Limits = Filter.Limits()) -> String {
        String(decoding: filter([b], limits: limits), as: UTF8.self)
    }

    /// 「列 + ok」を通すと、列の部分がそのまま出て、後の ok が出る（通る列）。
    private func passes(_ seq: String) -> Bool { run(seq + "ok") == seq + "ok" }

    /// 「列 + ok」を通すと、列は消えて ok だけが出る（捨てる列）。
    private func drops(_ seq: String) -> Bool { run(seq + "ok") == "ok" }

    private func kitty(_ body: String, st: Bool = true) -> String {
        E + "_G" + body + (st ? ST : BEL)
    }

    /// 24 バイトの PNG の先頭（印と IHDR）を base64 にしたもの。
    private func pngHead(width: Int, height: Int) -> String {
        var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52]
        for v in [width, height] {
            bytes += [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }
        return Data(bytes).base64EncodedString()
    }

    /// 出力が「完結した列」だけでできているかを見る。実装とは別に、単純に書いた読み取り器。
    private static func readsAsCompleteSequences(_ out: [UInt8]) -> Bool {
        var i = 0
        while i < out.count {
            let b = out[i]
            if b != 0x1B {
                if b < 0x20 && ![0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F].contains(b) { return false }
                if b == 0x7F { return false }
                i += 1
                continue
            }
            guard i + 1 < out.count else { return false }
            switch out[i + 1] {
            case 0x5B:   // CSI: 終わりの文字まで
                var j = i + 2
                while j < out.count, (0x20...0x3F).contains(out[j]) { j += 1 }
                guard j < out.count, (0x40...0x7E).contains(out[j]) else { return false }
                i = j + 1
            case 0x5D:   // OSC: BEL か ESC \ まで
                var j = i + 2
                while j < out.count, out[j] != 0x07, !(out[j] == 0x1B && j + 1 < out.count && out[j + 1] == 0x5C) { j += 1 }
                guard j < out.count else { return false }
                i = out[j] == 0x07 ? j + 1 : j + 2
            case 0x5F:   // APC（Kitty）: ESC \ まで。中は印字できる ASCII だけ（端末は 0x18・0x1A・0x9C でも列を終える）
                var j = i + 2
                while j < out.count, (0x20...0x7E).contains(out[j]) { j += 1 }
                guard j > i + 2, out[i + 2] == 0x47, j + 1 < out.count, out[j] == 0x1B, out[j + 1] == 0x5C else { return false }
                i = j + 2
            case 0x28, 0x29:
                guard i + 2 < out.count else { return false }
                i += 3
            case 0x37, 0x38, 0x3D, 0x3E, 0x4D, 0x44, 0x45, 0x48:
                i += 2
            default:
                return false
            }
        }
        return true
    }

    // MARK: - 表1: ふつうの文字と C0・C1

    func testPlainTextAndAllowedC0Pass() {
        let s = "ok\u{07}\u{08}\u{09}\n\u{0B}\u{0C}\r\u{0E}\u{0F}吐く道あ"
        XCTAssertEqual(run(s), s)
    }

    func testOtherC0DELAndCANInGroundAreDropped() {
        XCTAssertEqual(runBytes([0x00, 0x01, 0x18, 0x1A, 0x7F, 0x41, 0x1F]), "A")
    }

    func testC1IsDropped() {
        XCTAssertEqual(runBytes([0x41, 0xC2, 0x90, 0x42, 0xC2, 0x9C, 0x43]), "ABC")
    }

    func testJapaneseSurvivesSplitAtEveryByteAndOneByteAtATime() {
        let text = Array("吐く道あ".utf8)
        let whole = filter([text])
        XCTAssertEqual(whole, text)
        for cut in 1..<text.count {
            XCTAssertEqual(filter([Array(text[..<cut]), Array(text[cut...])]), text, "切れ目 \(cut)")
        }
        XCTAssertEqual(filter(text.map { [$0] }), text)
    }

    func testInvalidUTF8BecomesOneReplacementPerBrokenCharacter() {
        XCTAssertEqual(runBytes([0x90]), "\u{FFFD}")                 // 単独の 0x90
        XCTAssertEqual(runBytes([0xE5, 0x90, 0x41]), "\u{FFFD}A")     // 途中で終わった文字
        XCTAssertEqual(runBytes([0xE5, 0x90, 0x90]), "吐")            // 0x90 を C1 と取り違えない
    }

    func testEscapesOutsideTheTableAreDropped() {
        XCTAssertTrue(drops(E + "c"))          // ESC c（初期化）
        XCTAssertTrue(drops(E + "\\"))         // 単独の ST
        XCTAssertTrue(drops(E + "#8"))         // ESC # 8
        XCTAssertTrue(passes(E + "7"))
        XCTAssertEqual(run(E + "8"), E + "8" + E + "[?7h", "位置を戻した後に、折り返しを付け直す")
        for end in ["[?1049l", "[?25;1049l"] { XCTAssertEqual(run(E + end), E + end + E + "[?7h") }
        for other in ["[?25l", "[?1049h", "7"] { XCTAssertTrue(passes(E + other), other) }
        XCTAssertTrue(passes(E + "="))
        XCTAssertTrue(passes(E + ">"))
        XCTAssertTrue(passes(E + "M"))
        XCTAssertTrue(passes(E + "D"))
        XCTAssertTrue(passes(E + "E"))
        XCTAssertTrue(passes(E + "H"))
        XCTAssertTrue(passes(E + "(B"))
        XCTAssertTrue(passes(E + "(0"))
        XCTAssertTrue(passes(E + ")B"))
        XCTAssertTrue(passes(E + ")0"))
        XCTAssertTrue(drops(E + "(A"))
    }

    func testDCSSOSPMAndOtherAPCAreDroppedUpToTheTerminator() {
        XCTAssertEqual(run(E + "P q #0;2;0;0;0#0~~@@vv@@~~" + ST + "ok"), "ok")
        XCTAssertEqual(run(E + "Xabc" + BEL + "ok"), "ok")
        XCTAssertEqual(run(E + "^abc" + ST + "ok"), "ok")
        XCTAssertEqual(run(E + "_Xabc" + ST + "ok"), "ok")
        // CAN・SUB で打ち切る（その後は地の文）
        for opener in ["P", "X", "^", "_X"] {
            XCTAssertEqual(run(E + opener + "abc\u{18}ok"), "ok", "CAN \(opener)")
            XCTAssertEqual(run(E + opener + "abc\u{1A}ok"), "ok", "SUB \(opener)")
        }
    }

    // MARK: - 表2: CSI

    func testCSIThatTheTableAllows() {
        let allowed = [
            E + "[H", E + "[2J", E + "[1;2H", E + "[2K", E + "[38:5:196m", E + "[0m", E + "[m",
            E + "[?25h", E + "[?25l", E + "[?1049h", E + "[?1000;1002h", E + "[?1016$p",
            E + "[?1004h", E + "[?2026l", E + "[?2031h", E + "[14t", E + "[16t", E + "[5n",
            E + "[?996n", E + "[>1u", E + "[<1u", E + "[>4;2m", E + "[>4m", E + "[1@", E + "[5r", E + "[3S",
        ]
        for seq in allowed { XCTAssertTrue(passes(seq)) }
    }

    func testCSIThatTheTableDrops() {
        let dropped = [
            E + "[2 q", E + "[ q", E + "[0 q", E + "[6 q", E + "[1;2 q", E + "[;2 q",   // カーソルの形
            E + "[5b", E + "[b",                                                    // くり返し
            E + "[?999h", E + "[?25;1000;9999h", E + "[?h", E + "[?1016p",          // 表に無い番号・$ が無い
            E + "[t", E + "[15t", E + "[6n", E + "[?5n", E + "[u", E + "[>u", E + "[<2u",
            E + "[>5m", E + "[=1c", E + "[c", E + "[?25$p",
        ]
        for seq in dropped { XCTAssertTrue(drops(seq)) }
    }

    func testCSIColonFormIsOnlyForSGR() {
        XCTAssertTrue(passes(E + "[4:3m"))
        for seq in ["[1:2H", "[?25:1000h", "[>4:2m", "[>1:2u"] { XCTAssertTrue(drops(E + seq), seq) }
    }

    func testCSINumbersAreCheckedByValueAndDigitCount() {
        XCTAssertTrue(passes(E + "[00025m"))
        XCTAssertTrue(drops(E + "[000025m"))
        XCTAssertTrue(passes(E + "[65535m"))
        XCTAssertTrue(drops(E + "[65536m"))
        XCTAssertTrue(drops(E + "[99999m"))
    }

    func testCSIArgumentCountLimit() {
        let sixtyFour = Array(repeating: "1", count: 64).joined(separator: ":")
        let sixtyFive = Array(repeating: "1", count: 65).joined(separator: ":")
        XCTAssertTrue(passes(E + "[" + sixtyFour + "m"))
        XCTAssertTrue(drops(E + "[" + sixtyFive + "m"))
    }

    func testCSILengthLimitBoundary() {
        var limits = Filter.Limits()
        limits.csiBytes = 10
        XCTAssertEqual(run(E + "[0;0;0;0m" + "ok", limits: limits), E + "[0;0;0;0mok")   // ちょうど 10 バイト
        XCTAssertEqual(run(E + "[0;0;0;0;m" + "ok", limits: limits), "ok")               // 11 バイト
        XCTAssertEqual(run(E + "[0;0;0;0;0;0m" + "ok", limits: limits), "ok")
    }

    func testCSIInterruptedByControlOrEscapeOrUTF8() {
        XCTAssertEqual(run(E + "[31\nmok"), "\nmok")
        XCTAssertEqual(run(E + "[31" + E + "[0m"), E + "[0m")
        XCTAssertEqual(run(E + "[31あ"), "あ")
        XCTAssertEqual(run(E + "[31\u{7F}ok"), "ok")
    }

    func testOverlongCSIIsDiscardedToItsFinalByte() {
        var limits = Filter.Limits()
        limits.csiBytes = 10
        XCTAssertEqual(run(E + "[1234567890123456789m" + "ok", limits: limits), "ok")
    }

    // MARK: - 表1: OSC

    func testOSCBackgroundQueryPasses() {
        XCTAssertTrue(passes(E + "]11;?" + BEL))
        XCTAssertTrue(passes(E + "]11;?" + ST))
    }

    /// 上限は、終わりの印（BEL は1バイト、ST は2バイト）まで入れて数える
    func testOSCLengthBoundaryIncludingTerminator() {
        var limits = Filter.Limits()
        limits.oscBytes = 7
        XCTAssertEqual(run(E + "]11;?" + BEL + "ok", limits: limits), E + "]11;?" + BEL + "ok")
        XCTAssertEqual(run(E + "]11;?" + ST + "ok", limits: limits), "ok")
    }

    /// 題名は通さない。文字を持つ列は、端末が途中で打ち切ると、残りが画面の字や命令になる（アプリは題名を使わない）
    func testOSCTitlesAreDropped() {
        for title in ["title", "", "日本語", "🔴 ikesu", "ßGa=T,f=24,s=1,v=1,c=1,r=20000,q=2;AAAA"] {
            for end in [BEL, ST] { XCTAssertTrue(drops(E + "]0;" + title + end), title) }
        }
    }

    func testOSCOtherNumbersAndBadBodiesAreDropped() {
        XCTAssertTrue(drops(E + "]11;rgb:1/2/3" + BEL))
        XCTAssertTrue(drops(E + "]8;;http://example.com" + BEL))
        XCTAssertTrue(drops(E + "]52;c;SGVsbG8=" + BEL))
        XCTAssertTrue(drops(E + "]1337;File=" + BEL))
        XCTAssertTrue(drops(E + "]7767;x" + BEL))
        XCTAssertTrue(drops(E + "]0" + BEL))                          // 番号の後に ; が無い
        XCTAssertTrue(drops(E + "]0;a\u{18}b" + BEL))                  // CAN は本文の C0
        XCTAssertTrue(drops(E + "]0;a\u{7F}" + BEL))                   // DEL
        // 途中の ESC は列を打ち切り、その ESC から読み直す。BEL は地の文の制御として通る
        XCTAssertEqual(run(E + "]0;a" + E + BEL + "ok"), BEL + "ok")
        XCTAssertEqual(runBytes([0x1B, 0x5D, 0x30, 0x3B, 0x61, 0xC2, 0x9B, 0x07, 0x6F, 0x6B]), "ok")   // C1 の文字（U+009B）
        XCTAssertEqual(runBytes([0x1B, 0x5D, 0x30, 0x3B, 0x61, 0xFF, 0x07, 0x6F, 0x6B]), "ok")        // 正しくない UTF-8
    }

    func testOverlongOSCIsDiscardedAndAnEscapeInsideStartsANewSequence() {
        let body = E + "]0;" + String(repeating: "a", count: 5000)
        XCTAssertEqual(run(body + E + "[0m" + "ok"), E + "[0mok")
        XCTAssertEqual(run(body + BEL + "ok"), "ok")
    }

    // MARK: - 表3: Kitty の画像

    func testKittyFormsThatTheTableAllows() {
        XCTAssertTrue(passes(kitty("a=d,d=I,i=1;")))
        XCTAssertTrue(passes(kitty("a=d,d=I,i=1")))
        XCTAssertTrue(passes(kitty("a=d,d=I,i=1,q=2;")))
        XCTAssertTrue(passes(kitty("a=d,d=i,i=5,p=2,q=2;")))
        XCTAssertTrue(passes(kitty("a=p,U=1,i=5,p=0,c=4,r=2,z=0,q=2;")))            // ikesu の仮想の配置（graphics.go:126）
        XCTAssertTrue(passes(kitty("a=p,i=5,p=1,c=4,r=2,z=-1,C=1,q=2;")))
        XCTAssertTrue(passes(kitty("a=p,i=5,p=1,c=4,r=2,C=1,x=0,y=0,w=10,h=10,X=1,Y=2;")))
        XCTAssertTrue(passes(kitty("a=p,i=5,p=1,c=4,r=2;")))
        XCTAssertTrue(passes(kitty("a=p,U=1,i=5,p=1,c=4,r=2;")))
        XCTAssertTrue(passes(kitty("a=t,t=d,f=32,s=1,v=1,i=1,m=0,q=2;AAAAAA==")))
    }

    func testKittyFormsThatTheTableDrops() {
        XCTAssertTrue(drops(kitty("a=t,t=f,f=24,s=1,v=1,i=1,m=0;AAAA")))              // t=f
        XCTAssertTrue(drops(kitty("a=t,t=s,f=24,s=1,v=1,i=1,m=0;AAAA")))
        XCTAssertTrue(drops(kitty("a=q,i=1;")))
        XCTAssertTrue(drops(kitty("a=T,i=1,c=1,r=1;")))
        XCTAssertTrue(drops(kitty("a=p,i=1,p=1,c=1,r=1,x=1,foo=2;")))                    // 表に無いキー
        XCTAssertTrue(drops(kitty("a=p,i=1,i=2,p=1,c=1,r=1;")))                           // 同じキーが2回
        XCTAssertTrue(drops(kitty("a=p,i=0,p=1,c=1,r=1;")))
        XCTAssertTrue(drops(kitty("a=p,i=4294967296,p=1,c=1,r=1;")))
        XCTAssertTrue(drops(kitty("a=p,i=01,p=1,c=1,r=1;")))                              // 頭に 0
        XCTAssertTrue(drops(kitty("a=p,i=1,p=1,c=1,r=1;AAAA")))                           // 表示にデータ
        XCTAssertTrue(drops(kitty("a=p,i=1,p=1,c=1;")))                                   // r が無い
        XCTAssertTrue(drops(kitty("a=p,i=1,p=1,r=1;")))                                   // c が無い
        XCTAssertTrue(drops(kitty("a=p,i=1,p=1,c=0,r=1;")))
        XCTAssertTrue(drops(kitty("a=p,U=2,i=1,p=1,c=1,r=1;")))
        XCTAssertTrue(drops(kitty("a=p,i=5,c=4,r=2;")))                               // p が無い（置き換わらずに増え続ける）
        XCTAssertTrue(drops(kitty("a=p,U=1,i=5,c=4,r=2;")))
        XCTAssertTrue(drops(kitty("a=p,i=1,p=0,c=1,r=1;")))                           // U=1 の無い p=0
        XCTAssertTrue(drops(kitty("a=p,U=1,i=1,p=4294967296,c=1,r=1;")))
        XCTAssertTrue(drops(kitty("a=p,i=1,p=4294967296,c=1,r=1;")))
        XCTAssertTrue(drops(kitty("a=p,i=1,p=01,c=1,r=1;")))
        XCTAssertTrue(drops(kitty("a=d,d=i,i=1;")))                                   // 配置の番号が無い
        XCTAssertTrue(drops(kitty("a=d,d=i,i=1,p=0;")))
        XCTAssertTrue(drops(kitty("a=d,d=I,i=1,p=1;")))                               // 画像ごと消すのに p
        XCTAssertTrue(drops(kitty("a=d,d=I,i=1;AAAA")))                               // 削除にデータ
        XCTAssertTrue(drops(kitty("a=d,d=I")))
        XCTAssertTrue(drops(kitty("a=d,d=I,i=1;", st: false)))                        // BEL で終わった列
    }

    func testKittyDisplayLimitsFollowTheTerminalSize() {
        XCTAssertEqual(run(kitty("a=p,i=1,p=1,c=320,r=48;") + "ok", size: (80, 24)), kitty("a=p,i=1,p=1,c=320,r=48;") + "ok")
        XCTAssertEqual(run(kitty("a=p,i=1,p=1,c=160,r=96;") + "ok", size: (80, 24)), kitty("a=p,i=1,p=1,c=160,r=96;") + "ok")
        XCTAssertEqual(run(kitty("a=p,i=1,p=1,c=320,r=49;") + "ok", size: (80, 24)), "ok")      // 画面 8 枚分を超える
        XCTAssertEqual(run(kitty("a=p,i=1,p=1,c=321,r=1;") + "ok", size: (80, 24)), "ok")
        XCTAssertEqual(run(kitty("a=p,i=1,p=1,c=1,r=97;") + "ok", size: (80, 24)), "ok")
        XCTAssertEqual(run(kitty("a=p,i=1,p=1,c=1000,r=1;") + "ok", size: (300, 200)), kitty("a=p,i=1,p=1,c=1000,r=1;") + "ok")
        XCTAssertEqual(run(kitty("a=p,i=1,p=1,c=1001,r=1;") + "ok", size: (300, 200)), "ok")
        XCTAssertEqual(run(kitty("a=p,i=1,p=1,c=400,r=250;") + "ok", size: (300, 200)), kitty("a=p,i=1,p=1,c=400,r=250;") + "ok")
        XCTAssertEqual(run(kitty("a=p,i=1,p=1,c=401,r=250;") + "ok", size: (300, 200)), "ok")   // 面積 100,250
    }

    func testKittyDisplayDoesNotDependOnTheImageSize() {
        // 元の画像が 2×2 でも、表示の指定だけが大きければ捨てる
        let start = kitty("a=t,t=d,f=24,s=2,v=2,i=9,m=0;" + String(repeating: "A", count: 16))
        XCTAssertEqual(run(start + kitty("a=p,i=9,p=1,c=321,r=1;") + "ok"), start + "ok")
    }

    func testKittyTransferOfAnImageThenShowingIt() {
        let parts = [
            kitty("a=t,t=d,f=24,s=2,v=2,i=7,m=1;" + String(repeating: "A", count: 8)),
            kitty("m=0;" + String(repeating: "A", count: 8)),
            kitty("a=p,i=7,p=1,c=2,r=1;"),
        ]
        let all = parts.joined()
        XCTAssertEqual(run(all + "ok"), all + "ok")
    }

    func testKittyPixelLimitBoundary() {
        XCTAssertTrue(passes(kitty("a=t,t=d,f=24,s=16000000,v=1,i=1,m=1;AAAA")))
        XCTAssertTrue(drops(kitty("a=t,t=d,f=24,s=16000001,v=1,i=1,m=1;AAAA")))
        XCTAssertTrue(drops(kitty("a=t,t=d,f=24,s=9999999999,v=1,i=1,m=1;AAAA")))
        XCTAssertTrue(drops(kitty("a=t,t=d,f=24,s=1,v=9999999999,i=1,m=1;AAAA")))    // 掛けると大きい（落ちずに捨てる）
    }

    func testKittyDecodedSizeMustNotExceedTheImage() {
        XCTAssertTrue(drops(kitty("a=t,t=d,f=24,s=1,v=1,i=1,m=0;AAAAAAAA")))   // 6 バイト > 3
        XCTAssertTrue(drops(kitty("a=t,t=d,f=24,s=1,v=1,i=1,m=1;AAAAAAAA")))
    }

    /// 足りない画像も通さない。端末は断って、同じ番号の前の画像を持ち続けるので、数え方がずれる
    func testKittyDecodedSizeMustMatchAtTheEnd() {
        XCTAssertTrue(drops(kitty("a=t,t=d,f=24,s=2,v=1,i=1,m=0;AAAA")))   // 3 バイト < 6
        XCTAssertTrue(drops(kitty("a=t,t=d,f=32,s=1,v=1,i=1,m=0;AAAA")))   // 3 バイト < 4
        let start = kitty("a=t,t=d,f=24,s=3,v=1,i=1,m=1;AAAA")
        XCTAssertEqual(run(start + kitty("m=0;AAAA") + "ok"), start + E + "_Ga=d,d=I,i=1,q=2;" + ST + "ok", "分割の最後で足りなければ、途中の異常と同じ")
        XCTAssertEqual(run(start + kitty("m=0;AAAAAAAA") + "ok"), start + kitty("m=0;AAAAAAAA") + "ok")
    }

    /// 送り直した画像は、大きい方で数える。中身の壊れた PNG は端末が断り、前の大きな画像が残る
    func testKittyResendingASmallerImageKeepsCountingTheLargerOne() {
        let small = image(1, 2, 2), size = small.utf8.count - kitty("a=t,t=d,f=100,i=1,m=0;").utf8.count
        var limits = Filter.Limits()
        limits.kittyTotalBytes = 2 * size + 16
        func raw(_ id: Int, _ size: Int) -> String { kitty("a=t,t=d,f=24,s=\(size / 4),v=1,i=\(id),m=0;" + String(repeating: "A", count: size)) }
        let large = raw(1, size + 16), next = raw(2, size + 4)   // next は、大きい方と合わせると上限を超え、小さい方となら収まる
        XCTAssertEqual(run(large + small + next, limits: limits), large + small)
        XCTAssertEqual(run(small + next, limits: limits), small + next, "前提: 小さい方だけなら入る")
        let delete = kitty("a=d,d=I,i=1;")
        XCTAssertEqual(run(large + small + delete + next, limits: limits), large + small + delete + next, "画像ごと消せば空く")
    }

    func testKittyPNGHeaderIsChecked() {
        XCTAssertTrue(passes(kitty("a=t,t=d,f=100,i=3,m=1;" + pngHead(width: 2, height: 2))))
        XCTAssertTrue(drops(kitty("a=t,t=d,f=100,i=3,m=1;" + pngHead(width: 20_000_000, height: 1))))
        XCTAssertTrue(drops(kitty("a=t,t=d,f=100,i=3,m=1;" + pngHead(width: 1, height: 16_000_001))))
        XCTAssertTrue(drops(kitty("a=t,t=d,f=100,i=3,m=1;" + pngHead(width: 1, height: 0))))
        XCTAssertTrue(drops(kitty("a=t,t=d,f=100,i=3,m=1;" + Data(repeating: 0, count: 24).base64EncodedString())))   // 印が無い
        XCTAssertTrue(drops(kitty("a=t,t=d,f=100,i=3,m=1;AAAAAAAA")))                                              // IHDR に足りない
    }

    // MARK: - 元の大きさのまま置く画像（c=0,r=0。鯉の絵）

    /// 1マスが 8×16 画素の端末に流す
    private func natural(_ s: String, limits: Filter.Limits = Filter.Limits(), cell: (Int, Int)? = (8, 16)) -> String {
        var f = Filter(limits: limits)
        f.setTerminalSize(cols: 80, rows: 24)
        if let cell { f.setCellSize(width: cell.0, height: cell.1) }
        return String(decoding: f.filter(Data(s.utf8)), as: UTF8.self)
    }

    /// 白黒の PNG 1枚を、1片で送る列
    private func image(_ id: Int, _ width: Int, _ height: Int) -> String {
        let bytes = png([("IDAT", deflated(zeros(height * (1 + (width + 7) / 8))))], size: (width, height), depth: 1, color: 0)
        return kitty("a=t,t=d,f=100,i=\(id),m=0;" + Data(bytes).base64EncodedString())
    }

    func testNaturalSizeImagesPassWhenTheirSizeIsKnown() {
        let koi = kitty("a=p,i=7,p=1,c=0,r=0,z=-101,C=1,q=2,x=3,y=0,w=61,h=48,X=3,Y=5;")
        XCTAssertEqual(natural(image(7, 64, 48) + koi), image(7, 64, 48) + koi)
        let raw = kitty("a=t,t=d,f=32,s=1,v=1,i=8,m=0;AAAAAA=="), dot = kitty("a=p,i=8,p=1,c=0,r=0;")
        XCTAssertEqual(natural(raw + dot), raw + dot, "PNG でない画像は s・v から")
        XCTAssertEqual(natural(koi), "", "送られていない画像")
        XCTAssertEqual(natural(image(7, 64, 48) + koi, cell: nil), image(7, 64, 48), "マスの大きさが分からない")
        XCTAssertEqual(natural(image(7, 64, 48) + koi, cell: (0, 0)), image(7, 64, 48))
        for bad in ["a=p,i=7,p=1,c=0,r=3;", "a=p,i=7,p=1,c=8,r=0;", "a=p,U=1,i=7,p=1,c=0,r=0;", "a=p,i=7,p=1;"] {
            XCTAssertEqual(natural(image(7, 64, 48) + kitty(bad)), image(7, 64, 48), bad)
        }
        let delete = kitty("a=d,d=I,i=7,q=2;")
        XCTAssertEqual(natural(image(7, 64, 48) + delete + koi), image(7, 64, 48) + delete, "画像ごと消えた後")
        let start = kitty("a=t,t=d,f=24,s=2,v=1,i=7,m=1;AAAA")
        XCTAssertEqual(natural(image(7, 64, 48) + start + kitty("a=x;") + koi), image(7, 64, 48) + start + E + "_Ga=d,d=I,i=7,q=2;" + ST, "送り直しの異常で消えた後")
    }

    /// 上限は、c・r を書いた表示と同じ物を、画素から出したマスの数に掛ける（端数は切り上げ）
    func testNaturalSizeImagesCountTheirCells() {
        let place = kitty("a=p,i=7,p=1,c=0,r=0;")
        for (width, height, fits) in [(8 * 320, 16 * 48, true), (8 * 320 + 1, 16, false), (8, 16 * 96, true), (8, 16 * 96 + 1, false), (8 * 160 + 1, 16 * 96, false)] {
            XCTAssertEqual(natural(image(7, width, height) + place), image(7, width, height) + (fits ? place : ""), "\(width)×\(height)")
        }
        // 画面 8 枚分（15,360 マス）の残り 1 マス
        let nearly = kitty("a=p,i=1,p=1,c=319,r=48;") + kitty("a=p,i=1,p=2,c=1,r=47;")
        XCTAssertEqual(natural(image(7, 8, 16) + nearly + place), image(7, 8, 16) + nearly + place)
        XCTAssertEqual(natural(image(7, 9, 16) + nearly + place), image(7, 9, 16) + nearly)
        let crop = kitty("a=p,i=7,p=1,c=0,r=0,x=1,y=1,w=8,h=16;")
        XCTAssertEqual(natural(image(7, 800, 160) + nearly + crop), image(7, 800, 160) + nearly + crop, "切り抜いた大きさで数える")
        for over in ["w=9,h=16", "w=8,h=17"] {
            XCTAssertEqual(natural(image(7, 800, 160) + nearly + kitty("a=p,i=7,p=1,c=0,r=0,\(over);")), image(7, 800, 160) + nearly, over)
        }
        let tooWide = kitty("a=p,i=7,p=1,c=0,r=0,w=9999999999,h=0;")
        XCTAssertEqual(natural(image(7, 8, 16) + nearly + tooWide), image(7, 8, 16) + nearly + tooWide, "画像より大きい切り抜き・0 は、画像の大きさ")
    }

    /// 送り直しは、大きい方で数える（端末がどちらを持っているかは分からない）
    func testNaturalSizeKeepsTheLargerOfResentImages() {
        let place = kitty("a=p,i=7,p=1,c=0,r=0;")
        for (first, second) in [((2_561, 16), (8, 16)), ((8, 16), (2_561, 16)), ((8, 1_537), (8, 16))] {
            let sent = image(7, first.0, first.1) + image(7, second.0, second.1)
            XCTAssertEqual(natural(sent + place), sent, "\(first) \(second)")
        }
    }

    // MARK: - PNG の中身

    private func be(_ n: Int) -> [UInt8] { [24, 16, 8, 0].map { UInt8((n >> $0) & 0xFF) } }

    /// zlib の圧縮
    private func deflated(_ raw: [UInt8]) -> [UInt8] {
        var size = compressBound(uLong(raw.count))
        var out = [UInt8](repeating: 0, count: Int(size))
        XCTAssertEqual(compress2(&out, &size, raw, uLong(raw.count), 9), Z_OK)
        return Array(out[..<Int(size)])
    }

    private func zeros(_ n: Int) -> [UInt8] { [UInt8](repeating: 0, count: n) }

    /// PNG の塊を並べた物（検査の値は 0。守りは見ない）。大きさは 2×2・8 ビットの RGB = 画素のデータは 14 バイト
    private func png(_ chunks: [(String, [UInt8])], size: (Int, Int) = (2, 2), depth: Int = 8, color: Int = 2, interlaced: Bool = false, end: Bool = true) -> [UInt8] {
        let shape: [UInt8] = [UInt8(depth), UInt8(color), 0, 0, interlaced ? 1 : 0]
        var out: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        for (type, body) in [("IHDR", be(size.0) + be(size.1) + shape)] + chunks + (end ? [("IEND", [])] : []) { out += be(body.count) + Array(type.utf8) + body + be(0) }
        return out
    }

    private var image2x2: (String, [UInt8]) { ("IDAT", deflated(zeros(14))) }

    /// 転送の列にする。1片の base64 は step 文字
    private func transfer(_ bytes: [UInt8], step: Int = 4_096) -> [String] {
        var rest = Substring(Data(bytes).base64EncodedString()), out: [String] = []
        while !rest.isEmpty {
            let piece = rest.prefix(step)
            rest = rest.dropFirst(step)
            out.append(kitty((out.isEmpty ? "a=t,t=d,f=100,i=3," : "") + "m=\(rest.isEmpty ? 0 : 1);\(piece)"))
        }
        return out
    }

    /// 通した（そのまま出た）なら true。断った（始めから渡さないか、途中で捨てさせて、最後の片を渡さない）なら false。どちらの形でもなければ nil
    private func passesPNG(_ bytes: [UInt8], step: Int = 4_096) -> Bool? {
        let sent = transfer(bytes, step: step).joined(), out = run(sent)
        if out == sent { return true }
        let dropped = out.isEmpty || out.hasSuffix(kitty("a=d,d=I,i=3,q=2;"))
        return dropped && !out.contains("m=0") ? false : nil
    }

    /// 端末が、ほどくか解析する塊は、合計 64 KB まで
    func testKittyPNGPackedChunksAreLimited() {
        let limit = 64 << 10, text = Array("k\0\0\0\0\0".utf8)
        XCTAssertEqual(passesPNG(png([("zTXt", zeros(limit)), image2x2])), true, "ちょうど")
        XCTAssertEqual(passesPNG(png([("zTXt", zeros(limit + 1)), image2x2])), false, "1 多い")
        XCTAssertEqual(passesPNG(png([("iCCP", zeros(3_000)), ("zTXt", zeros(30_000)), ("iTXt", text + zeros(limit - 33_006)), image2x2])), true, "3種類の合計がちょうど")
        XCTAssertEqual(passesPNG(png([("iCCP", zeros(3_000)), ("zTXt", zeros(30_000)), ("iTXt", text + zeros(limit - 33_005)), image2x2])), false, "3種類の合計が 1 多い")
        XCTAssertEqual(passesPNG(png([image2x2, ("zTXt", zeros(40_000)), ("zTXt", zeros(40_000))])), false, "画素の後")
        XCTAssertEqual(passesPNG(Array(png([("zTXt", zeros(limit + 1))]).prefix(45))), false, "1片だけの時も見る（長さは、頭に書いてある値）")
    }

    /// 圧縮した iTXt は、短くても通さない（XMP なら、端末はほどいて XML として読む）
    func testKittyPNGCompressedInternationalTextIsRefused() {
        let xmp = Array("XML:com.adobe.xmp\0".utf8)
        XCTAssertEqual(passesPNG(png([("iTXt", xmp + [0, 0, 0, 0] + zeros(500)), image2x2])), true, "圧縮していない")
        for step in [32, 36, 4_096] { XCTAssertEqual(passesPNG(png([("iTXt", xmp + [1, 0, 0, 0] + zeros(500)), image2x2]), step: step), false, "圧縮した \(step)") }
        XCTAssertEqual(passesPNG(png([("iTXt", Array(repeating: 0x6B, count: 79) + [0, 0, 0, 0, 0]), image2x2])), true, "キーワードが 79 文字")
        XCTAssertEqual(passesPNG(png([("iTXt", Array(repeating: 0x6B, count: 80) + [0, 0, 0, 0, 0]), image2x2])), false, "キーワードが長すぎて、印が読めない")
        XCTAssertEqual(passesPNG(png([("iTXt", []), image2x2])), false, "中身が無い")
    }

    /// 画素でない塊は、種類を問わず、塊の頭も入れて合計 1 MB まで（表・小さい塊の数・知らない塊）
    func testKittyPNGExtraChunksAreLimited() {
        let room = (1 << 20) - 25 - 12 - 12   // IHDR・IDAT・IEND の分
        XCTAssertEqual(passesPNG(png([("eXIf", zeros(room - 12)), image2x2])), true, "ちょうど")
        XCTAssertEqual(passesPNG(png([("eXIf", zeros(room - 11)), image2x2])), false, "1 多い")
        XCTAssertEqual(passesPNG(png([image2x2] + Array(repeating: ("abCd", []), count: room / 12))), true, "空の塊")
        XCTAssertEqual(passesPNG(png([image2x2] + Array(repeating: ("ABCD", []), count: room / 12 + 1))), false, "空の塊が 1 つ多い")
        XCTAssertEqual(passesPNG(png([image2x2] + Array(repeating: ("IDAT", []), count: room / 12 + 1))), false, "空の IDAT も、頭は数える")
    }

    /// 画素のデータは、ほどいた長さが、画像の大きさから決まる長さとちょうど同じ物だけを通す（圧縮すると千分の1になるので、届いた長さでは分からない）
    func testKittyPNGPixelsMustMatchTheImage() {
        for (length, fits) in [(14, true), (13, false), (15, false), (0, false), (50_000_000, false)] {
            XCTAssertEqual(passesPNG(png([("IDAT", deflated(zeros(length)))])), fits, "\(length)")
        }
        XCTAssertEqual(run(transfer(png([("IDAT", deflated(zeros(50_000_000)))])).joined()), "", "最後まで待たず、超えた片で止める")
        var unknown = png([image2x2])
        unknown[28] = 2   // 段に分ける形の印は 0 か 1
        XCTAssertEqual(passesPNG(unknown), false, "知らない段の印")
        let packed = deflated((0..<14).map { UInt8($0) })
        for cut in [0, 1, 2, 5, packed.count - 1, packed.count] {
            XCTAssertEqual(passesPNG(png([("IDAT", Array(packed[..<cut])), ("IDAT", Array(packed[cut...]))]), step: 36), true, "塊をまたぐ \(cut)")
        }
        XCTAssertEqual(passesPNG(png([image2x2, ("IDAT", [0])])), false, "終わった後の続き")
        XCTAssertEqual(passesPNG(png([("IDAT", image2x2.1 + [0])])), false, "同じ塊の中の続き")
        XCTAssertEqual(passesPNG(png([("IDAT", [0x79, 0x9C, 1, 2, 3])])), false, "壊れている")
        XCTAssertEqual(passesPNG(png([("IDAT", Array(image2x2.1.dropLast(4)))])), false, "圧縮の終わりの検査の値が無い")
        XCTAssertEqual(passesPNG(png([])), false, "画素のデータが無い")
        XCTAssertEqual(passesPNG(png([("IHDR", be(4_000) + be(4_000) + [8, 6, 0, 0, 0]), ("IDAT", deflated(zeros(10_000)))])), false, "2つ目の IHDR で大きさを替える")
        for (depth, color) in [(3, 2), (0, 0), (8, 1), (8, 5)] { XCTAssertEqual(passesPNG(png([image2x2], depth: depth, color: color)), false, "無い形 \(depth) \(color)") }
    }

    /// 中身の無いブロックを並べた画素のデータは、ほどいた長さが正しくても通さない（端末は、表示のたびに全部ほどく）
    func testKittyPNGPixelsMayNotHideEmptyBlocks() {
        let packed = image2x2.1
        // 中身の無いブロックの並び: そのまま入れる形（5 バイト）と、決まった符号の形（10 ビット。4 つで 5 バイト）
        for (piece, count, most) in [([0, 0, 0, 0xFF, 0xFF] as [UInt8], 1, 1_023), ([0x02, 0x08, 0x20, 0x80, 0x00], 4, 1_020)] {   // 画素の 1 つと合わせて 1,024 まで
            for (blocks, fits) in [(most, true), (most + count, false), (400_000, false)] {
                let filler = Array(repeating: piece, count: blocks / count).flatMap { $0 }
                for step in blocks > 10_000 ? [4_096] : [36, 4_096] {
                    XCTAssertEqual(passesPNG(png([("IDAT", packed[..<2] + filler + packed[2...])]), step: step), fits, "\(count) \(blocks) \(step)")
                }
            }
        }
        // 大きい画像は、その分だけ多く許す
        let large = deflated(zeros(1_024 * 1_024)), filler = Array(repeating: [0, 0, 0, 0xFF, 0xFF] as [UInt8], count: 1_500).flatMap { $0 }
        XCTAssertEqual(passesPNG(png([("IDAT", large[..<2] + filler + large[2...])], size: (1_023, 1_024), color: 0)), true, "1 MB")
    }

    /// IEND まで来ない物は、最後の片で断る。IEND の後ろの物は、端末も読まないので見ない
    func testKittyPNGMustReachItsEnd() {
        for step in [36, 4_096] {
            XCTAssertEqual(passesPNG(png([image2x2], end: false), step: step), false, "IEND が無い")
            XCTAssertEqual(passesPNG(png([image2x2, ("iTXt", Array("k\0\u{1}\0\0\0".utf8))]).dropLast(12 + 4 + 2).map { $0 }, step: step), false, "塊の途中で終わる")
            for cut in 1...4 { XCTAssertEqual(passesPNG(Array(png([image2x2]).dropLast(cut)), step: step), false, "IEND の終わりが \(cut) バイト無い") }
            XCTAssertEqual(passesPNG(png([image2x2, ("IEND", [0])]), step: step), false, "中身のある IEND")
            XCTAssertEqual(passesPNG(png([image2x2]) + be(100_000) + Array("zTXt".utf8) + zeros(100), step: step), true, "後ろに余りがある")
        }
    }

    /// 段に分けた形（Adam7）も、どの大きさ・色でも通る
    func testKittyInterlacedPNGsFit() {
        let passes = [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]
        for (width, height) in [(1, 1), (1, 9), (9, 1), (5, 5), (33, 17), (1, 3_000), (200, 100)] {
            for (depth, color, channels) in [(1, 0, 1), (8, 2, 3), (16, 6, 4)] {
                let raw = passes.reduce(0) { sum, pass in
                    let w = (width - pass.0 + pass.2 - 1) / pass.2, h = (height - pass.1 + pass.3 - 1) / pass.3
                    return w > 0 && h > 0 ? sum + h * (1 + (w * channels * depth + 7) / 8) : sum
                }
                for (length, fits) in [(raw, true), (raw + 1, false), (raw - 1, false)] {
                    XCTAssertEqual(passesPNG(png([("IDAT", deflated(zeros(length)))], size: (width, height), depth: depth, color: color, interlaced: true)), fits, "\(width)×\(height) \(depth) \(color) \(length)")
                }
            }
        }
    }

    /// 端末の OS が書いた PNG（色の情報・EXIF つき）が、そのまま通る
    func testPNGWrittenBySystemPasses() throws {
        for size in [1, 37, 600] {
            let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
            let context = try XCTUnwrap(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            for i in 0..<size {
                context.setFillColor(red: Double(i % 256) / 255, green: Double(i * 7 % 256) / 255, blue: 0.3, alpha: 0.8)
                context.fill(CGRect(x: i, y: i * 13 % size, width: 9, height: size / 2 + 1))
            }
            let data = NSMutableData()
            let out = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
            let about: [CFString: Any] = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "試し"], kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGTitle: "題"]]
            CGImageDestinationAddImage(out, try XCTUnwrap(context.makeImage()), about as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(out))
            XCTAssertEqual(passesPNG([UInt8](data as Data)), true, "\(size)")
        }
    }

    /// 塊の頭がどの片の境目にかかっても、同じ所で止まる
    func testKittyPNGChunkHeadersAreFoundAcrossPieces() {
        for shift in 0..<12 {
            for step in [32, 36, 64, 4_096] { XCTAssertEqual(passesPNG(png([("tEXt", zeros(shift)), ("zTXt", zeros((64 << 10) + 1))]), step: step), false, "\(shift) \(step)") }
            XCTAssertEqual(passesPNG(png([("tEXt", zeros(shift)), ("zTXt", zeros(64 << 10)), image2x2]), step: 36), true, "\(shift)")
        }
    }

    func testKittyPNGWithoutIHDRNameIsDropped() throws {
        var bytes = [UInt8](try XCTUnwrap(Data(base64Encoded: pngHead(width: 2, height: 2))))
        bytes[12] = 0x58   // "XHDR"
        XCTAssertTrue(drops(kitty("a=t,t=d,f=100,i=3,m=1;" + Data(bytes).base64EncodedString())))
    }

    func testKittyPaddingIsOnlyForTheLastPiece() {
        let start = kitty("a=t,t=d,f=32,s=2,v=1,i=5,m=1;AAAA")   // 8 バイトの画像
        XCTAssertTrue(drops(kitty("a=t,t=d,f=24,s=9,v=1,i=5,m=1;AAA=")))
        XCTAssertEqual(run(start + kitty("m=1;AAA=") + "ok"), start + E + "_Ga=d,d=I,i=5,q=2;" + ST + "ok")
        XCTAssertEqual(run(start + kitty("m=0;AAAAAAA=") + "ok"), start + kitty("m=0;AAAAAAA=") + "ok")
    }

    func testResetForgetsATransferInProgressAndTheTotal() {
        var limits = Filter.Limits()
        limits.kittyTotalBytes = 8
        var f = Filter(limits: limits)
        _ = f.filter(Data(kitty("a=t,t=d,f=24,s=9,v=1,i=5,m=1;AAAAAAAA").utf8))
        f.reset()
        let next = kitty("a=t,t=d,f=24,s=2,v=1,i=6,m=0;AAAAAAAA")
        let out = f.filter(Data((kitty("m=0;AAAA") + next).utf8))
        XCTAssertEqual(String(decoding: out, as: UTF8.self), next, "前の端末の続きの片は捨て、合計も 0 から数える")
    }

    /// 端末は APC の中の 0x18・0x1A・0x9C で列を終える。値に入れて、残りを生のまま端末へ流させない。
    func testKittyValuesCannotCarryBytesThatEndTheSequence() {
        let png = pngHead(width: 2, height: 2)
        XCTAssertTrue(passes(kitty("a=t,t=d,f=100,s=2,v=2,i=3,q=2,m=1;" + png)))     // ikesu は PNG にも s・v を付ける
        for key in ["s", "v", "q"] {
            for bad in ["\u{18}", "\u{1A}x", "\u{9C}", "\u{90}q#0", "1 ", "-1", "01"] {
                XCTAssertTrue(drops(kitty("a=t,t=d,f=100,i=3,m=1,\(key)=\(bad);" + png)), "\(key)=\(bad.debugDescription)")
            }
        }
        for bad in ["\u{18}", "\u{9C}"] {
            XCTAssertTrue(drops(kitty("a=p,i=1,p=1,c=1,r=1,x=\(bad);")))
            XCTAssertTrue(drops(kitty("a=d,d=I,i=1,q=\(bad);")))
            XCTAssertTrue(drops(kitty("a=t,t=d,f=24,s=1,v=1,i=1,m=0;AA\(bad)A")))
        }
    }

    func testKittyChunkSizeLimit() {
        let big = String(repeating: "A", count: 4_100)   // 4,096 を超える片
        XCTAssertTrue(drops(kitty("a=t,t=d,f=24,s=1000,v=1000,i=1,m=1;" + big)))
        XCTAssertTrue(passes(kitty("a=t,t=d,f=24,s=1024,v=1,i=1,m=0;" + String(repeating: "A", count: 4_096))))
    }

    func testKittyTotalBudgetWithinAnInterruptedTransfer() {
        var limits = Filter.Limits()
        limits.kittyTotalBytes = 12
        let first = kitty("a=t,t=d,f=24,s=2,v=1,i=1,m=0;AAAAAAAA")                  // 8 バイト
        let second = kitty("a=t,t=d,f=24,s=2,v=1,i=2,m=1;AAAA")                      // 4 バイト（転送の途中）
        let overflow = kitty("m=0;AAAA")                                             // 合計 12 → 16 で超える
        let third = kitty("a=t,t=d,f=24,s=1,v=1,i=3,m=0;AAAA")                       // 異常で捨てた分が残っていると超える
        let out = run(first + second + overflow + third + "ok", limits: limits)
        let delete2 = E + "_Ga=d,d=I,i=2,q=2;" + ST
        XCTAssertEqual(out, first + second + delete2 + third + "ok")
    }

    func testKittyInterruptionAlsoReleasesTheOlderImageOfTheSameNumber() {
        var limits = Filter.Limits()
        limits.kittyTotalBytes = 12
        let old = kitty("a=t,t=d,f=24,s=2,v=1,i=1,m=0;AAAAAAAA")       // 1番に 8 バイト
        let again = kitty("a=t,t=d,f=24,s=2,v=1,i=1,m=1;AAAA")          // 1番を送り直す途中（計 12）
        let next = kitty("a=t,t=d,f=24,s=3,v=1,i=2,m=0;AAAAAAAAAAAA")   // 12 バイト。1番の分が残っていると超える
        XCTAssertEqual(run(old + again + kitty("m=2;") + next, limits: limits),
                       old + again + E + "_Ga=d,d=I,i=1,q=2;" + ST + next)
    }

    func testKittyResendingTheSameNumberReplacesItsSize() {
        var limits = Filter.Limits()
        limits.kittyTotalBytes = 16
        let image = kitty("a=t,t=d,f=24,s=2,v=1,i=1,m=0;AAAAAAAA")
        XCTAssertEqual(run(image + image + image, limits: limits), image + image + image)
        let delete = kitty("a=d,d=I,i=1;"), placement = kitty("a=d,d=i,i=1,p=1;")
        let big = kitty("a=t,t=d,f=24,s=3,v=1,i=2,m=0;AAAAAAAAAAAA")
        XCTAssertEqual(run(image + placement + big, limits: limits), image + placement, "配置を消しても、画像の分は減らない")
        XCTAssertEqual(run(image + delete + big, limits: limits), image + delete + big, "画像ごと消すと減る")
    }

    func testKittyImageLimitCountsEveryPiece() {
        var limits = Filter.Limits()
        limits.kittyImageBytes = 8
        XCTAssertEqual(run(kitty("a=t,t=d,f=24,s=3,v=1,i=1,m=0;AAAAAAAAAAAA") + "ok", limits: limits), "ok")
        let start = kitty("a=t,t=d,f=24,s=9,v=1,i=1,m=1;AAAA"), more = kitty("m=1;AAAA")
        XCTAssertEqual(run(start + more + more + "ok", limits: limits), start + more + E + "_Ga=d,d=I,i=1,q=2;" + ST + "ok")
    }

    func testKittyInterruptionsEmitOneDeleteAndDropTheRest() {
        var limits = Filter.Limits()
        limits.kittyTotalBytes = 1_000
        let start = kitty("a=t,t=d,f=24,s=1,v=2,i=5,m=1;AAAA")
        let delete5 = E + "_Ga=d,d=I,i=5,q=2;" + ST
        // 続きの片でない列（表示）が来た
        XCTAssertEqual(run(start + kitty("a=p,i=5,p=1,c=1,r=1;") + "ok"), start + delete5 + "ok")
        // 形に合わない片（m=2）
        XCTAssertEqual(run(start + kitty("m=2;AAAA") + "ok"), start + delete5 + "ok")
        // BEL で終わった片
        XCTAssertEqual(run(start + kitty("m=0;AAAA", st: false) + "ok"), start + delete5 + "ok")
        // ESC で切られた片
        XCTAssertEqual(run(start + E + "_Gm=0;AAAA" + E + "[0m" + "ok"), start + delete5 + E + "[0mok")
        // 残りの片（形は合っていても転送が終わっている）は捨てる
        XCTAssertEqual(run(start + kitty("m=0;AAAA") + kitty("m=0;AAAA") + "ok"), start + kitty("m=0;AAAA") + "ok")
    }

    func testKittyNewImageAfterAnInterruptionPasses() {
        let start = kitty("a=t,t=d,f=24,s=1,v=2,i=5,m=1;AAAA")
        let fresh = [
            kitty("a=t,t=d,f=24,s=1,v=2,i=6,m=1;AAAA"),
            kitty("m=0;AAAA"),
            kitty("a=p,i=6,p=1,c=1,r=1;"),
        ].joined()
        XCTAssertEqual(run(start + kitty("a=p,i=5,p=1,c=1,r=1;") + fresh + "ok"),
                       start + E + "_Ga=d,d=I,i=5,q=2;" + ST + fresh + "ok")
    }

    func testKittyContinuationWithoutTransferIsDropped() {
        XCTAssertTrue(drops(kitty("m=0;AAAA")))
        XCTAssertTrue(drops(kitty("m=1;AAAA")))
    }

    func testKittyRejectsALastChunkWhoseBase64IsNotAMultipleOfFour() {
        XCTAssertTrue(drops(kitty("a=t,t=d,f=24,s=1,v=1,i=1,m=0;AAA")))
    }

    // 1片で終わる空の転送は、置いた画像として数えず、始めから通さない。分割の最後の片だけが空なのは正常。
    func testKittyEmptySinglePieceTransferIsNotPassed() {
        XCTAssertTrue(drops(kitty("a=t,t=d,f=24,s=1,v=1,i=1,m=0;")))
        // 空の転送が数えられていないので、同じ番号の画像は、そのまま通る（数が要らない）
        let image = kitty("a=t,t=d,f=24,s=2,v=1,i=1,m=0;AAAAAAAA")
        XCTAssertEqual(run(kitty("a=t,t=d,f=24,s=1,v=1,i=1,m=0;") + image + "ok"), image + "ok")
    }

    func testKittyEmptyLastPieceAfterDataIsNormal() {
        let parts = kitty("a=t,t=d,f=24,s=1,v=1,i=1,m=1;AAAA") + kitty("m=0;")
        XCTAssertEqual(run(parts + "ok"), parts + "ok", "合計が 4 あるので、空の最後の片は正常")
    }

    func testKittySplitTransferWithEmptyStartAndEmptyEndIsInterrupted() {
        let start = kitty("a=t,t=d,f=24,s=1,v=1,i=1,m=1;")
        XCTAssertEqual(run(start + kitty("m=0;") + "ok"), start + E + "_Ga=d,d=I,i=1,q=2;" + ST + "ok",
                       "合計 0 のまま終わる分割は途中の異常と同じ扱い")
    }

    func testDefaultImageCountLimit() {
        XCTAssertEqual(TerminalInputFilter.Limits().kittyImages, 10_000)
    }

    // 置いている画像の数の上限（kittyImages = 3）。ちょうどは通り、1超えは通さない。
    // 置き換え・消した後・途中で異常に終わった番号の扱いも確かめる。
    private func imageLimits(_ n: Int) -> Filter.Limits {
        var limits = Filter.Limits()
        limits.kittyImages = n
        return limits
    }

    private func oneImage(_ id: Int) -> String {
        kitty("a=t,t=d,f=24,s=1,v=1,i=\(id),m=0;AAAA")
    }

    func testKittyImageCountLimitAcceptsExactlyTheLimit() {
        let limits = imageLimits(3)
        let three = oneImage(1) + oneImage(2) + oneImage(3)
        XCTAssertEqual(run(three + "ok", limits: limits), three + "ok", "ちょうど 3 件は通る")
    }

    func testKittyImageCountLimitRejectsANewNumberOneAboveTheLimit() {
        let limits = imageLimits(3)
        let four = oneImage(1) + oneImage(2) + oneImage(3)
        XCTAssertEqual(run(four + oneImage(4) + "ok", limits: limits), four + "ok", "4 件目（新しい番号）は通さない")
        // 通さなかった画像の続きも、通らない（転送は始まっていない）
        let split = kitty("a=t,t=d,f=24,s=1,v=1,i=9,m=1;AAAA") + kitty("m=0;")
        XCTAssertEqual(run(four + split + "ok", limits: limits), four + "ok")
    }

    func testKittyImageCountLimitStillAllowsReplacingAnExistingNumber() {
        let limits = imageLimits(3)
        let three = oneImage(1) + oneImage(2) + oneImage(3)
        XCTAssertEqual(run(three + oneImage(2) + "ok", limits: limits), three + oneImage(2) + "ok", "同じ番号の置き換えは、上限にいても通す")
    }

    func testKittyImageCountLimitFreesASlotAfterDelete() {
        let limits = imageLimits(3)
        let three = oneImage(1) + oneImage(2) + oneImage(3)
        let delete1 = kitty("a=d,d=I,i=1;")
        XCTAssertEqual(run(three + delete1 + oneImage(4) + "ok", limits: limits), three + delete1 + oneImage(4) + "ok",
                       "消したら数が減り、新しい番号が通る")
    }

    func testKittyImageCountIgnoresANumberWhoseTransferEndedAbnormally() {
        let limits = imageLimits(3)
        let two = oneImage(1) + oneImage(2)
        // 3 番を送り始めて、形の合わない片で異常に終わらせる（3 番は数えない）
        let broken = kitty("a=t,t=d,f=24,s=1,v=1,i=3,m=1;AAAA") + kitty("m=2;AAAA")
        let startPiece = kitty("a=t,t=d,f=24,s=1,v=1,i=3,m=1;AAAA")   // 3 番の始めの片は、端末へ渡る（途中）
        let deleted3 = E + "_Ga=d,d=I,i=3,q=2;" + ST                 // 異常で、端末に捨てさせる
        XCTAssertEqual(run(two + broken + oneImage(4) + "ok", limits: limits), two + startPiece + deleted3 + oneImage(4) + "ok",
                       "異常で終わった番号は数えないので、4 番（3 件目）が通る")
        XCTAssertEqual(run(two + broken + oneImage(4) + oneImage(5) + "ok", limits: limits),
                       two + startPiece + deleted3 + oneImage(4) + "ok", "4 番の後の 5 番は、上限（3 件）に当たって通らない")
    }

    // MARK: - 終わりの無い列と、初期化

    func testUnterminatedStringsStayBoundedAndAreRecoveredByTerminator() {
        let tenMB = [UInt8](repeating: 0x41, count: 10 * 1024 * 1024)
        var f = Filter()
        for opener in ["\u{1B}P", "\u{1B}]0;", "\u{1B}_Gm=1;"] {
            let out = f.filter(Data(Array(opener.utf8) + tenMB))
            XCTAssertTrue(out.isEmpty, "出力は空のはず: \(opener.debugDescription)")
            XCTAssertLessThanOrEqual(f.bufferedBytes, 4_352)
            let after = f.filter(Data(Array((BEL + "ok").utf8)))
            XCTAssertEqual(String(decoding: after, as: UTF8.self), "ok", "終わりの印の後: \(opener.debugDescription)")
            f.reset()
        }
    }

    func testResetClearsBufferedStateButKeepsTheTerminalSize() {
        var f = Filter()
        f.setTerminalSize(cols: 300, rows: 200)
        _ = f.filter(Data((E + "]0;unfinished").utf8))
        f.reset()
        XCTAssertEqual(f.bufferedBytes, 0)
        let out = f.filter(Data((kitty("a=p,i=1,p=1,c=1000,r=1;") + "ok").utf8))
        XCTAssertEqual(String(decoding: out, as: UTF8.self), kitty("a=p,i=1,p=1,c=1000,r=1;") + "ok")
    }

    // MARK: - 切れ目と、でたらめな入力

    func testMixedInputGivesTheSameOutputWhateverTheSplit() {
        let input = Array(("吐く " + E + "[1;31m赤" + E + "[0m " + E + "]0;題" + BEL + kitty("a=p,i=1,p=1,c=1,r=1;") + E + "[2 q" + "ok").utf8)
        let whole = filter([input])
        XCTAssertEqual(filter(input.map { [$0] }), whole)
        for cut in stride(from: 1, to: input.count, by: 7) {
            XCTAssertEqual(filter([Array(input[..<cut]), Array(input[cut...])]), whole, "切れ目 \(cut)")
        }
    }

    /// 正しい列を1バイトだけ壊して並べる。でたらめなバイト列では、画像の列の中まで届かないため。
    func testBrokenButPlausibleSequencesNeverLeakControlBytes() {
        var seed: UInt64 = 0xD1B5_4A32_D192_ED03
        func next(_ n: Int) -> Int {
            seed ^= seed << 13
            seed ^= seed >> 7
            seed ^= seed << 17
            return Int((seed >> 11) % UInt64(n))
        }
        let good = [
            kitty("a=t,t=d,f=100,s=2,v=2,i=3,q=2,m=1;" + pngHead(width: 2, height: 2)),
            kitty("a=t,t=d,f=24,s=2,v=2,i=7,m=1;AAAAAAAA"), kitty("m=1;AAAA"), kitty("m=0;AAAA"),
            kitty("a=p,U=1,i=5,p=0,c=4,r=2,z=0,q=2;"), kitty("a=p,i=5,p=1,c=4,r=2,z=-1,C=1,q=2,x=0,y=0,w=9,h=9;"),
            kitty("a=d,d=I,i=7,q=2;"), kitty("a=d,d=i,i=5,p=2,q=2;"),
            E + "[1;31m", E + "[?1000;1002h", E + "]0;題" + BEL, E + "]11;?" + ST, "吐く", E + "(B",
        ].map { Array($0.utf8) }
        let breakers: [UInt8] = [0x18, 0x1A, 0x9C, 0x90, 0x1B, 0x07, 0x00, 0x7F, 0x3B, 0x2C, 0x3D, 0x30]
        var images = 0
        for round in 0..<20_000 {
            var input: [UInt8] = []
            for _ in 0..<(1 + next(5)) {
                var seq = good[next(good.count)]
                if next(2) == 0 { seq[next(seq.count)] = breakers[next(breakers.count)] }
                input += seq
            }
            let out = filter([input])
            XCTAssertTrue(Self.readsAsCompleteSequences(out), "切れた列が出た (\(round)): \(input)")
            XCTAssertEqual(Array(String(decoding: out, as: UTF8.self).utf8), out, "正しい UTF-8 でない (\(round))")
            if out.starts(with: [0x1B, 0x5F]) { images += 1 }
        }
        XCTAssertGreaterThan(images, 1_000, "画像の列が通る入力も、十分に混ざっている")
    }

    func testRandomBytesGiveValidUTF8WithoutC1AndCompleteSequences() {
        let special: [UInt8] = [0x1B, 0x5B, 0x5D, 0x5F, 0x50, 0x5C, 0x07, 0x18, 0x1A, 0x47, 0x3B, 0x2C, 0x3D, 0x41]
        let problems = OSAllocatedUnfairLock(initialState: [String]())
        // 1,000 回を、全部のコアで同時に流す（1回ごとに独立。乱数の種は回の番号から決める）
        DispatchQueue.concurrentPerform(iterations: 1_000) { round in
            var seed = 0x9E37_79B9_7F4A_7C15 ^ (UInt64(round + 1) &* 0xD1B5_4A32_D192_ED03)
            func next() -> UInt64 {
                seed ^= seed << 13
                seed ^= seed >> 7
                seed ^= seed << 17
                return seed
            }
            var input: [UInt8] = []
            input.reserveCapacity(4_096)
            let halfBiased = round % 2 == 0
            for _ in 0..<4_096 {
                let r = next()
                if halfBiased && r % 2 == 0 {
                    input.append(special[Int((r >> 8) % UInt64(special.count))])
                } else if r % 3 == 0 {
                    input.append(UInt8(truncatingIfNeeded: r >> 16 & 0xFF))
                } else {
                    input.append(UInt8(0x80 + Int((r >> 16) % 0x80)))
                }
            }
            let out = Self.filter([input])
            let text = String(decoding: out, as: UTF8.self)
            if Array(text.utf8) != out { problems.withLock { $0.append("正しい UTF-8 でない (\(round))") } }
            if text.unicodeScalars.contains(where: { (0x80...0x9F).contains($0.value) }) { problems.withLock { $0.append("C1 が出た (\(round))") } }
            if !Self.readsAsCompleteSequences(out) { problems.withLock { $0.append("途中で切れた列が出た (\(round))") } }
        }
        XCTAssertEqual(problems.withLock { $0 }, [])
    }
}
