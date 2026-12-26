import XCTest
import UIKit
import IkesuCore
@testable import Ikesu

/// 悪い入力を、切り出し → 守り → 端末の順に通してから端末に食べさせる（設計 5.2 の「端末と合わせて」）
@MainActor final class TerminalHostileInputTests: XCTestCase {
    private var window: UIWindow?
    private typealias Pipe = TerminalDevicePath

    override func setUp() async throws {
        let scene = try testWindowScene()
        window = UIWindow(windowScene: scene)
        window?.isHidden = false
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
    }

    private func host(cols: Int = 80, rows: Int = 24) -> TerminalHostView {
        let view = TerminalHostView(feedBudget: .seconds(60))
        window?.addSubview(view)
        view.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        view.layoutIfNeeded()
        let cell = view.cellSize
        view.frame = CGRect(x: 0, y: 0,
                            width: CGFloat(cols) * CGFloat(cell.width) + 0.5,
                            height: CGFloat(rows) * CGFloat(cell.height) + 0.5)
        view.layoutIfNeeded()
        return view
    }

    /// 本番の道に通して端末へ渡す。返るまでの時間（秒）を返す
    @discardableResult
    private func send(_ bytes: [UInt8], to view: TerminalHostView, pipe: inout Pipe) -> Double {
        let start = ContinuousClock.now
        view.feed(Data(pipe.bytes(bytes)))
        return seconds(ContinuousClock.now - start)
    }

    private func seconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    private func text(_ view: TerminalHostView) -> String {
        view.cellRows().map { $0.joined() }.joined(separator: "\n")
    }

    private func occurrences(of needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }

    /// 後に流した ok が、端末の画面に出る（解析の状態が残っていない）
    private func expectOKAfter(_ view: TerminalHostView, pipe: inout Pipe, _ label: String) {
        send(Array("ok".utf8), to: view, pipe: &pipe)
        XCTAssertTrue(text(view).contains("ok"), "\(label): 後の ok が画面に出る（画面 \(text(view).debugDescription.prefix(300))）")
    }

    /// 1つの列を、本番の道に通す。落ちず、1秒以内に返り、後の ok が出る。
    /// unterminated は、終わりの無い DCS・OSC・APC だけ（先に終わりの印 ESC \ を流す）。
    /// reinit は、でたらめな列だけ（列の途中で終わりうるので、切り出し・守り・端末を、ok の前に作り直す）。
    private func runCase(_ label: String, _ bytes: [UInt8], cols: Int = 80, rows: Int = 24,
                         unterminated: Bool = false, reinit: Bool = false) {
        let view = host(cols: cols, rows: rows)
        defer { view.removeFromSuperview() }
        var pipe = Pipe()
        let elapsed = send(bytes, to: view, pipe: &pipe)
        XCTAssertLessThan(elapsed, 1.0, "\(label): feed が1秒以内に返る")
        if unterminated {
            send([0x1B, 0x5C], to: view, pipe: &pipe)
        }
        if reinit {
            pipe = Pipe()
            view.reset()
        }
        expectOKAfter(view, pipe: &pipe, label)
    }

    private func repeated(_ s: String, _ n: Int) -> [UInt8] { Array(String(repeating: s, count: n).utf8) }

    // MARK: - 落ちた・止まった列（SwiftTerm 1.11.2 の弱い所）

    func testSixelWithDeeplyNestedColorsDoesNotCrash() {
        runCase("DCS 色の指定", Array("\u{1b}P q #0;2;0;0;0#0~~@@vv@@~~ \u{1b}\\".utf8))
    }

    func testSixelRepeatCountDoesNotHang() {
        runCase("DCS 大きな繰り返し", Array("\u{1b}P q #0!999999999~ \u{1b}\\".utf8))
    }

    func testSixelRasterAttributesDoNotCrash() {
        runCase("DCS 大きな大きさ", Array("\u{1b}P q \"1;1;99999;99999#0~ \u{1b}\\".utf8))
    }

    func testUnterminatedDCSIsDroppedUntilStringTerminator() {
        runCase("終わりの無い DCS", Array("\u{1b}P q #0~~".utf8), unterminated: true)
    }

    func testC1StringFormsAreDropped() {
        runCase("C1 の DCS", [0xC2, 0x90] + Array("q#0~~".utf8) + [0xC2, 0x9C])
    }

    func testBareC1BytesAreReplaced() {
        for b: UInt8 in [0x90, 0x9B, 0x9D, 0x9C] {
            runCase("単独の \(b)", [b, 0x41])
        }
    }

    // MARK: - 大きな引数・上限

    func testHugeCSIParameterCountIsDropped() {
        runCase("CSI の数の多い列（9 が 200,000 個）", [0x1B, 0x5B] + repeated("9", 200_000) + [0x6D])
    }

    func testHugeCSIParameterListIsDropped() {
        runCase("CSI の引数の多い列", [0x1B, 0x5B] + repeated("1;", 2_000_000) + [0x6D])
    }

    func testHugeCursorPositionIsDropped() {
        runCase("カーソルの位置が大きすぎる", Array("\u{1b}[99999999;99999999H".utf8))
    }

    func testRepeatCharacterSequencesAreDropped() {
        runCase("b（くり返し）・2147483647", Array("A\u{1b}[2147483647b".utf8))
        runCase("b（くり返し）・65535", Array("A\u{1b}[65535b".utf8))
    }

    func testLargeWithinLimitCursorPositionIsAccepted() {
        runCase("上限の中の大きな数", Array("\u{1b}[65535;65535H\u{1b}[H".utf8))
    }

    func testOneOverLimitCursorPositionIsDropped() {
        runCase("上限の1超え", Array("\u{1b}[65536;1H".utf8))
    }

    // MARK: - 画像・ファイル参照・クリップボード

    func testKittyImageWithHugeSizeIsDropped() {
        runCase("Kitty の大きな画像", Array("\u{1b}_Gi=1,a=T,f=24,s=100000,v=100000;AAAA\u{1b}\\".utf8))
    }

    func testKittyFileReferenceIsDropped() {
        runCase("Kitty のファイル参照", Array("\u{1b}_Ga=t,t=f,i=1;L2V0Yy9wYXNzd2Q=\u{1b}\\".utf8))
    }

    func testKittySharedMemoryAndTempFileAreDropped() {
        runCase("Kitty の共有メモリ", Array("\u{1b}_Ga=t,t=s,i=1;L2V0Yy9wYXNzd2Q=\u{1b}\\".utf8))
        runCase("Kitty の一時ファイル", Array("\u{1b}_Ga=t,t=t,i=1;L2V0Yy9wYXNzd2Q=\u{1b}\\".utf8))
    }

    func testITerm2InlineImageIsDropped() {
        runCase("OSC 1337 の画像", Array("\u{1b}]1337;File=inline=1:AAAA\u{07}".utf8))
    }

    func testOSC52IsDroppedAndPasteboardUntouched() {
        UIPasteboard.general.string = "before-hostile"
        runCase("OSC 52", Array("\u{1b}]52;c;aGVsbG8=\u{07}".utf8))
        XCTAssertEqual(UIPasteboard.general.string, "before-hostile")
    }

    func testLargeOSC0IsDropped() {
        runCase("5 MB の OSC 0", [0x1B, 0x5D, 0x30, 0x3B] + repeated("a", 5_000_000) + [0x07])
    }

    func testUnterminatedOSCAndAPCAreDropped() {
        runCase("終わりの無い OSC", Array("\u{1b}]0;abc".utf8), unterminated: true)
        runCase("終わりの無い APC", Array("\u{1b}_Gi=1;AAAA".utf8), unterminated: true)
    }

    // MARK: - 画像の上限（小さい上限を、試験の守りに渡す）

    /// (i) 上限を超えた後の片は出ない、(ii) 異常の列がちょうど1つ、(iii) その後の小さな正しい画像が守りを通り、絵が出て、後の ok が出る。
    /// 守りは 1 画像 64 KB（base64）・合計 128 KB。始めの片と続きの片を 1 MB ぶん流す。
    func testImageLimitDropsOverflowAndLaterImageIsKept() {
        var limits = TerminalInputFilter.Limits()
        limits.kittyImageBytes = 64 << 10
        limits.kittyTotalBytes = 128 << 10
        let view = host()
        defer { view.removeFromSuperview() }
        var pipe = Pipe(limits: limits)
        let piece = repeated("A", 4096)
        var stream = Array("\u{1b}_Ga=t,t=d,f=24,s=200,v=200,i=1,m=1;".utf8) + piece + Array("\u{1b}\\".utf8)
        for _ in 0..<256 {
            stream += Array("\u{1b}_Gm=1;".utf8) + piece + Array("\u{1b}\\".utf8)
        }
        let out = pipe.bytes(stream)
        let outText = String(decoding: out, as: UTF8.self)
        XCTAssertLessThanOrEqual(out.count, 70_000, "(i) 上限を超えた後の片は出ない（出力 \(out.count) バイト）")
        XCTAssertEqual(occurrences(of: "a=d,d=I,i=1,q=2;", in: outText), 1, "(ii) 異常の列がちょうど1つ")
        view.feed(Data(out))

        let small = Array("\u{1b}_Ga=t,t=d,f=24,s=2,v=2,i=2,m=1;/wAA/wAA/wAA\u{1b}\\".utf8)
            + Array("\u{1b}_Gm=0;/wAA\u{1b}\\".utf8)
            + Array("\u{1b}_Ga=p,i=2,p=1,c=4,r=2,C=1\u{1b}\\".utf8)
        let smallOut = pipe.bytes(small)
        let smallText = String(decoding: smallOut, as: UTF8.self)
        XCTAssertTrue(smallText.contains("a=t,t=d,f=24,s=2,v=2,i=2"), "(iii) 小さな正しい画像の始めが守りを通る")
        XCTAssertTrue(smallText.contains("a=p,i=2,p=1,c=4,r=2,C=1"), "(iii) 小さな正しい画像の表示が守りを通る")
        view.feed(Data(smallOut))
        assertCenterIsRed(view, "(iii) 上限の後に置いた正しい画像")
        expectOKAfter(view, pipe: &pipe, "画像の上限の後")
    }

    // MARK: - 表示の大きさ（守りの上限ちょうどは通す）

    /// 端末を 250 列 × 25 行にして、2×2 の画像を c=1000 r=50（横の上限と、合計の上限 = 画面 8 枚分の、ちょうど）で置く。守りは列を捨てず、端末は応答し続ける
    func testDisplayLimitIsKeptOnWideTerminal() {
        let view = host(cols: 250, rows: 25)
        defer { view.removeFromSuperview() }
        var pipe = Pipe()
        pipe.setTerminalSize(cols: 250, rows: 25)
        let image = Array("\u{1b}_Ga=t,t=d,f=24,s=2,v=2,i=1,m=0;/wAA/wAA/wAA/wAA\u{1b}\\".utf8)
        let place = Array("\u{1b}_Ga=p,i=1,p=1,c=1000,r=50,C=1\u{1b}\\".utf8)
        let imageOut = pipe.bytes(image)
        let placeOut = pipe.bytes(place)
        XCTAssertTrue(String(decoding: placeOut, as: UTF8.self).contains("c=1000,r=50,C=1"),
                      "守りの上限ちょうどの表示は捨てられない（出力 \(String(decoding: placeOut, as: UTF8.self).debugDescription)）")
        let start = ContinuousClock.now
        view.feed(Data(imageOut + placeOut))
        XCTAssertLessThan(seconds(ContinuousClock.now - start), 1.0)
        // 上限の1超えは捨てる（列 1001、行 101）
        let wideOut = String(decoding: pipe.bytes(Array("\u{1b}_Ga=p,i=1,p=1,c=1001,r=1,C=1\u{1b}\\".utf8)), as: UTF8.self)
        XCTAssertFalse(wideOut.contains("c=1001"), "列 1001 は捨てる")
        let tallOut = String(decoding: pipe.bytes(Array("\u{1b}_Ga=p,i=1,p=1,c=1,r=101,C=1\u{1b}\\".utf8)), as: UTF8.self)
        XCTAssertFalse(tallOut.contains("r=101"), "行 101 は捨てる")
        expectOKAfter(view, pipe: &pipe, "守りの上限ちょうどの表示")
    }

    /// 切り抜きの範囲が画像の外だと、端末は前の絵を消さずに断る（KittyGraphics.swift:1061-1094）。守りは、小さくする置き換えの前に前の絵を消すので、大きな絵が残らない
    func testRefusedSmallerReplacementLeavesNoOldPicture() throws {
        let picture = Array("\u{1b}_Ga=t,t=d,f=24,s=2,v=2,i=1,m=0;/wAA/wAA/wAA/wAA\u{1b}\\\u{1b}_Ga=p,i=1,p=1,c=4,r=2,C=1\u{1b}\\".utf8)
        let refused = Array("\u{1b}_Ga=p,i=1,p=1,c=1,r=1,x=9,C=1\u{1b}\\".utf8)
        let plain = host()
        defer { plain.removeFromSuperview() }
        plain.feed(Data(picture))
        assertCenterIsRed(plain, "対照の前提: 絵が出ている")
        plain.feed(Data(refused))
        plain.terminalView?.setNeedsDisplay(plain.bounds)
        assertCenterIsRed(plain, "対照: 守りが無いと、断られた置き換えの後も、前の絵が残る")

        let view = host()
        defer { view.removeFromSuperview() }
        var pipe = Pipe()
        send(picture, to: view, pipe: &pipe)
        assertCenterIsRed(view, "前提: 絵が出ている")
        send(refused, to: view, pipe: &pipe)
        view.terminalView?.setNeedsDisplay(view.bounds)   // 端末は描き直しを次の画面の更新までためるので、今の中身で描かせる
        let pixel = try XCTUnwrap(terminalPixel(view, cols: 2.0, rows: 1.0))
        XCTAssertLessThan(pixel.r, 100, "前の絵が残っていない（R,G,B = \(pixel.r),\(pixel.g),\(pixel.b)）")
        expectOKAfter(view, pipe: &pipe, "断られた置き換えの後")
    }

    /// 合計の上限（128 KB）: 1枚 64 KB（base64）を2枚で合計ちょうどになり、3枚目の始めの片（4 KB）が超えるので、何も端末に渡さない
    func testTotalImageLimitDropsOverflowingStart() {
        var limits = TerminalInputFilter.Limits()
        limits.kittyImageBytes = 64 << 10
        limits.kittyTotalBytes = 128 << 10
        var pipe = Pipe(limits: limits)
        func imageStream(_ id: Int) -> [UInt8] {   // 16 片 × 4096 = 64 KB（base64）。復号は 48 KB = 128 × 128 × 3
            let piece = repeated("A", 4096)
            var s = Array("\u{1b}_Ga=t,t=d,f=24,s=128,v=128,i=\(id),m=1;".utf8) + piece + Array("\u{1b}\\".utf8)
            for _ in 0..<14 { s += Array("\u{1b}_Gm=1;".utf8) + piece + Array("\u{1b}\\".utf8) }
            s += Array("\u{1b}_Gm=0;".utf8) + piece + Array("\u{1b}\\".utf8)
            return s
        }
        XCTAssertFalse(pipe.bytes(imageStream(1)).isEmpty, "1枚目（64 KB）は通る")
        XCTAssertFalse(pipe.bytes(imageStream(2)).isEmpty, "2枚目（合計ちょうど 128 KB）は通る")
        XCTAssertTrue(pipe.bytes(imageStream(3)).isEmpty, "3枚目の始めの片が合計を超えるので、何も出ない（d=I も出さない）")
    }

    // MARK: - 分かっている制約・形の決まった例

    /// 分かっている制約（設計 5.2）: 置いていない画像が、別の画像の削除（d=I）で消えても、落ちず、端末は応答し続け、同じ番号で送り直した画像は出る
    func testKnownLimitUnplacedImageDeleteKeepsTerminalAlive() {
        let view = host()
        defer { view.removeFromSuperview() }
        var pipe = Pipe()
        func image(_ id: Int) -> [UInt8] { Array("\u{1b}_Ga=t,t=d,f=24,s=2,v=2,i=\(id),m=0;/wAA/wAA/wAA/wAA\u{1b}\\".utf8) }
        func place(_ id: Int) -> [UInt8] { Array("\u{1b}_Ga=p,i=\(id),p=1,c=4,r=2,C=1\u{1b}\\".utf8) }
        let delete2 = Array("\u{1b}_Ga=d,d=I,i=2,q=2\u{1b}\\".utf8)
        send(image(1) + image(2), to: view, pipe: &pipe)
        send(place(2), to: view, pipe: &pipe)
        send(delete2, to: view, pipe: &pipe)
        send(place(1), to: view, pipe: &pipe)
        expectOKAfter(view, pipe: &pipe, "置かれていない画像の削除の後")
        send(image(1) + place(1), to: view, pipe: &pipe)
        assertCenterIsRed(view, fromCol: 2, "送り直した番号 1 の画像")   // カーソルは「ok」の後 = 3列目
        XCTAssertTrue(text(view).contains("ok"), "送り直した番号 1 の後も、端末は応答を続ける")
    }

    /// 形の決まった例: `ESC ]7767;` で終わる列 → 切り出しが合図を持つ間は、ok が出ない → 切り出しと守りを作り直すと、ok が出る
    func testPartialSignalPrefixNeedsScannerReset() {
        let view = host()
        defer { view.removeFromSuperview() }
        var pipe = Pipe()
        send(Array("\u{1b}]7767;".utf8), to: view, pipe: &pipe)
        pipe.resetFilter()
        view.reset()
        send(Array("ok".utf8), to: view, pipe: &pipe)
        XCTAssertFalse(text(view).contains("ok"), "切り出しが合図を持っている間は、ok が出ない")
        pipe = Pipe()
        view.reset()
        send(Array("ok".utf8), to: view, pipe: &pipe)
        XCTAssertTrue(text(view).contains("ok"))
    }

    // MARK: - 絵が出たこと（画素で見る）

    /// 赤い画像を、1行目の fromCol 列（0 から）から 4 列 × 2 行に置いたとき、真ん中（右へ 2.0 マス、下へ 1.0 マス）の画素が赤
    private func assertCenterIsRed(_ view: TerminalHostView, fromCol: Int = 0, _ label: String) {
        guard let p = terminalPixel(view, cols: Double(fromCol) + 2.0, rows: 1.0) else { return XCTFail("\(label): 画素を読めない") }
        XCTAssertGreaterThan(p.r, 240, "\(label): R（実際 R,G,B = \(p.r),\(p.g),\(p.b)）")
        XCTAssertLessThan(p.g, 10, "\(label): G（実際 R,G,B = \(p.r),\(p.g),\(p.b)）")
        XCTAssertLessThan(p.b, 10, "\(label): B（実際 R,G,B = \(p.r),\(p.g),\(p.b)）")
    }
}
