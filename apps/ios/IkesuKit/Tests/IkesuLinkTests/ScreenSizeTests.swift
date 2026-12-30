import XCTest
import IkesuProtocol
import IkesuCore
import IkesuLink

/// 大きさ（送る・待ち・丸め）・入力の分け方・端末の返事の試験（偽の接続・偽の時計）。
/// 「送らない」は、待ちが始まらない（`rig.clock.waiting == 0`・`started` が変わらない）ことも見る。
/// 待ちの始まりは `untilWaiting(1)` で確かめてから `advance` する。
@MainActor
final class ScreenSizeTests: ScreenSessionTestCase {

    private func gen(_ rig: Rig, _ id: String) -> Int { rig.cm.sources[id]?.generation ?? -1 }
    private func resizes(_ link: FakeLink) -> [JSONValue] { link.accepted.filter { $0.string("type") == "screen_resize" } }
    /// 送ろうとした通の数（受け付けられたかは問わない）
    private func attempts(_ link: FakeLink, _ type: String) -> Int {
        link.calls.filter { c in
            if case .send(let j) = c { return j.string("type") == type }
            return false
        }.count
    }
    /// 200ms の待ちが始まるのを待ってから、200ms 進める
    private func advance200(_ rig: Rig) async throws {
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .milliseconds(200))
    }
    /// Kitty の表示（a=p）。c の値だけを変える（守りの表示の上限を、列数の 4 倍と比べる）
    private func kittyDisplay(columns c: Int) -> Data {
        Data([0x1B, 0x5F, 0x47]) + Data("a=p,i=1,p=1,c=\(c),r=10".utf8) + Data([0x1B, 0x5C])
    }

    // MARK: (ア)〜(カ) 大きさを送る

    /// (ア) 見えていない間に開き、大きさが変わり、画面が開いた後に見えるようになる: 200ms 進めても送らず、見えたら1通
    func testSizeChangedWhileHiddenBeforeOpenedSendsOnceWhenVisible() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1)
        s.setVisible(false)
        s.viewSize(cols: 100, rows: 30)
        try await deliver(rig, link, screenOpened(5))
        rig.clock.advance(by: .milliseconds(200))
        XCTAssertEqual(rig.clock.waiting, 0, "見えていない間は、待ちも始まらない")
        XCTAssertEqual(resizes(link).count, 0, "見えていない間は送らない")
        s.setVisible(true)
        try await advance200(rig)
        try await rig.until { self.resizes(link).count == 1 }
        XCTAssertEqual(resizes(link).first?.int("cols"), 100)
        XCTAssertEqual(resizes(link).first?.int("rows"), 30)
    }

    /// (ア) 入れ替え: 画面が開いた後に、見えない間の大きさの変化が来る（viewSize が setVisible(false) の後）。見えたら1通
    func testSizeChangedWhileHiddenAfterOpenedSendsOnceWhenVisible() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        try await deliver(rig, link, screenOpened(5))
        s.setVisible(false)
        s.viewSize(cols: 100, rows: 30)
        XCTAssertEqual(resizes(link).count, 0)
        s.setVisible(true)
        try await advance200(rig)
        try await rig.until { self.resizes(link).count == 1 }
        XCTAssertEqual(resizes(link).first?.int("cols"), 100)
        XCTAssertEqual(resizes(link).first?.int("rows"), 30)
    }

    /// (イ) 見えていない間の E24: 同じ大きさを、見えるようにし直した後に、もう一度知らせても、最後に送った大きさは忘れている → 見えたら1通
    func testSameSizeAfterE24WhileHiddenSendsWhenVisible() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        try await deliver(rig, link, screenOpened(5))
        s.setVisible(false)
        s.setDisplayable(false)
        s.setDisplayable(true)
        s.viewSize(cols: 80, rows: 24)
        rig.clock.advance(by: .milliseconds(200))
        XCTAssertEqual(rig.clock.waiting, 0)
        XCTAssertEqual(resizes(link).count, 0, "見えていない間は送らない")
        s.setVisible(true)
        try await advance200(rig)
        try await rig.until { self.resizes(link).count == 1 }
        XCTAssertEqual(resizes(link).first?.int("cols"), 80)
        XCTAssertEqual(resizes(link).first?.int("rows"), 24)
    }

    /// (イ) 入れ替え: 見えるようにした後に、E24 の後の大きさを知らせる → 200ms 後に1通
    func testSameSizeAfterE24ThenVisibleSendsAfterWait() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        try await deliver(rig, link, screenOpened(5))
        s.setVisible(false)
        s.setDisplayable(false)
        s.setDisplayable(true)
        s.setVisible(true)
        XCTAssertEqual(rig.clock.waiting, 0, "大きさが分からない間は、待ちも始まらない")
        s.viewSize(cols: 80, rows: 24)
        try await advance200(rig)
        try await rig.until { self.resizes(link).count == 1 }
    }

    /// (ウ) 応答待ちの間の E24: 開いた応答が来た時に、その場で1通（次の viewSize を待たない）
    func testE24WhileOpeningSendsImmediatelyOnOpened() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        s.setDisplayable(false)
        s.setDisplayable(true)
        s.viewSize(cols: 80, rows: 24)
        try await deliver(rig, link, screenOpened(5))
        XCTAssertEqual(resizes(link).count, 1, "応答が来た時に、その場で1通")
        XCTAssertEqual(resizes(link).first?.int("cols"), 80)
        rig.clock.advance(by: .milliseconds(200))
        XCTAssertEqual(resizes(link).count, 1, "合計は1通")
    }

    /// (ウ) 入れ替え: 応答が先に来て、大きさは後から。応答では0通、大きさの200ms 後に1通
    func testE24WhileOpeningOpenedFirstSendsAfterWait() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        s.setDisplayable(false)
        s.setDisplayable(true)
        try await deliver(rig, link, screenOpened(5))
        XCTAssertEqual(resizes(link).count, 0, "大きさが分からないので、応答では送らない")
        XCTAssertEqual(rig.clock.waiting, 0)
        s.viewSize(cols: 80, rows: 24)
        try await advance200(rig)
        try await rig.until { self.resizes(link).count == 1 }
    }

    /// (エ) 同じなら送らない: 見えるようにし直しても、戻しても、待ちは始まらない・送らない
    func testSameSizeNeverSendsAndNeverStartsWait() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        try await deliver(rig, link, screenOpened(5))
        s.setVisible(false)
        s.setVisible(true)
        rig.clock.advance(by: .milliseconds(500))
        XCTAssertEqual(resizes(link).count, 0)
        XCTAssertEqual(rig.clock.waiting, 0)

        s.viewSize(cols: 100, rows: 30)
        try await advance200(rig)
        try await rig.until { self.resizes(link).count == 1 }
        s.viewSize(cols: 100, rows: 30)
        let before = rig.clock.started
        s.viewSize(cols: 80, rows: 24)   // 送った大きさへ戻す（待ちは取り消す）
        rig.clock.advance(by: .milliseconds(500))
        XCTAssertEqual(rig.clock.waiting, 0)
        XCTAssertEqual(rig.clock.started, before, "戻した後は、待ちが始まらない")
        XCTAssertEqual(resizes(link).count, 1, "戻したぶんは、送らない")
        s.setVisible(true)
        XCTAssertEqual(rig.clock.started, before, "見えるようにし直しても、待ちは始まらない")
    }

    /// (オ) 積めなかった時は、送っていない扱い: 1回試みて受け付けられず、見えるようにし直した後に送り直す
    func testRefusedResizeIsNotRememberedAsSent() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        try await deliver(rig, link, screenOpened(5))
        link.setAccepts(false)
        s.viewSize(cols: 100, rows: 30)
        try await advance200(rig)
        try await rig.until { self.attempts(link, "screen_resize") == 1 }
        XCTAssertEqual(resizes(link).count, 0, "積めなかった")
        link.setAccepts(true)
        s.setVisible(false)
        s.setVisible(true)
        try await advance200(rig)
        try await rig.until { self.resizes(link).count == 1 }
        XCTAssertEqual(resizes(link).first?.int("cols"), 100)
        XCTAssertEqual(resizes(link).first?.int("rows"), 30)
    }

    /// (カ) 表示できない間の viewSize は無視する（画面がある時）: 戻った後は、大きさは「まだ分からない」のまま、次の viewSize で1通
    func testSizeWhileNotDisplayableIsIgnoredWithScreen() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        try await deliver(rig, link, screenOpened(5))
        s.setDisplayable(false)
        s.viewSize(cols: 100, rows: 30)
        s.setDisplayable(true)
        rig.clock.advance(by: .milliseconds(200))
        XCTAssertEqual(rig.clock.waiting, 0)
        XCTAssertEqual(resizes(link).count, 0)
        s.viewSize(cols: 100, rows: 30)
        try await advance200(rig)
        try await rig.until { self.resizes(link).count == 1 }
        XCTAssertEqual(resizes(link).first?.int("cols"), 100)
    }

    /// (カ) 表示できない間の viewSize は無視する（画面が無い時）: 戻っても screen_open は出ず、次の viewSize で1つ
    func testSizeWhileNotDisplayableIsIgnoredWithoutScreen() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.setDisplayable(false)
        s.viewSize(cols: 100, rows: 30)
        s.setDisplayable(true)
        rig.clock.advance(by: .milliseconds(200))
        XCTAssertEqual(acceptedCount(link, "screen_open"), 0, "大きさが分からないので開かない")
        s.viewSize(cols: 100, rows: 30)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1)
        let open = link.accepted.first { $0.string("type") == "screen_open" }
        XCTAssertEqual(open?.int("cols"), 100)
        XCTAssertEqual(open?.int("rows"), 30)
    }

    // MARK: 続けて入れる・丸め・送るメッセージ

    /// 大きさを続けて3回入れると最後の1つだけが出る（開く応答待ちの間の変化は、応答の後に1回・200ms を待たない）
    func testThreeChangesSendOnlyTheLast() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        s.viewSize(cols: 100, rows: 30)
        try await rig.clock.untilWaiting(1)
        s.viewSize(cols: 110, rows: 31)
        s.viewSize(cols: 120, rows: 32)
        try await advance200(rig)
        try await rig.until { self.resizes(link).count == 1 }
        await rig.clock.settle()
        XCTAssertEqual(resizes(link).count, 1, "最後の1つだけ")
        XCTAssertEqual(resizes(link).first?.int("cols"), 120)
        XCTAssertEqual(resizes(link).first?.int("rows"), 32)
        XCTAssertEqual(resizes(link).first?.int("screen"), 5, "送るメッセージの形（type・screen・cols・rows）")
    }

    /// 開く応答待ちの間の変化は、応答の後に1回出る（200ms を待たない）。最後の1つだけ
    func testChangesWhileOpeningSendOnceOnOpenedWithoutWaiting() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        s.viewSize(cols: 100, rows: 30)
        s.viewSize(cols: 110, rows: 31)
        XCTAssertEqual(rig.clock.waiting, 0, "応答の前は待ちを始めない")
        try await deliver(rig, link, screenOpened(5))
        XCTAssertEqual(resizes(link).count, 1, "応答の時に、その場で1回")
        XCTAssertEqual(resizes(link).first?.int("cols"), 110)
        XCTAssertEqual(resizes(link).first?.int("rows"), 31)
        rig.clock.advance(by: .milliseconds(500))
        XCTAssertEqual(resizes(link).count, 1)
    }

    /// 忘れた後は、同じ大きさでも出る（表示できない間に忘れる → 同じ大きさをもう一度 → 出る）
    func testForgottenSizeIsSentAgain() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        s.viewSize(cols: 100, rows: 30)
        try await advance200(rig)
        try await rig.until { self.resizes(link).count == 1 }
        s.setDisplayable(false)
        s.setDisplayable(true)
        s.viewSize(cols: 100, rows: 30)
        try await advance200(rig)
        try await rig.until { self.resizes(link).count == 2 }
        XCTAssertEqual(resizes(link).count, 2, "忘れた後の同じ大きさも、もう一度送る")
    }

    /// 大きさは 20〜300 列、10〜200 行に丸める（下の端: 20・10 ちょうどは通り、19・9 は 20・10）
    func testLowerClampIsExact() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 19, rows: 9)
        XCTAssertEqual(link.accepted.first { $0.string("type") == "screen_open" }?.int("cols"), 20)
        XCTAssertEqual(link.accepted.first { $0.string("type") == "screen_open" }?.int("rows"), 10)
        let (rig2, s2) = try await fixture()
        s2.viewSize(cols: 20, rows: 10)
        XCTAssertEqual(rig2.links.made[0].accepted.first { $0.string("type") == "screen_open" }?.int("cols"), 20)
        XCTAssertEqual(rig2.links.made[0].accepted.first { $0.string("type") == "screen_open" }?.int("rows"), 10)
    }

    /// 大きさは 20〜300 列、10〜200 行に丸める（上の端: 300・200 ちょうどは通り、301・201 は 300・200）
    func testUpperClampIsExact() async throws {
        let (rig, s) = try await fixture()
        s.viewSize(cols: 301, rows: 201)
        let open = rig.links.made[0].accepted.first { $0.string("type") == "screen_open" }
        XCTAssertEqual(open?.int("cols"), 300)
        XCTAssertEqual(open?.int("rows"), 200)
        let (rig2, s2) = try await fixture()
        s2.viewSize(cols: 300, rows: 200)
        let open2 = rig2.links.made[0].accepted.first { $0.string("type") == "screen_open" }
        XCTAssertEqual(open2?.int("cols"), 300)
        XCTAssertEqual(open2?.int("rows"), 200)
    }

    /// 細部 3: 端末を作り直しても、守りの端末の大きさは残る（200×60 のまま。80×24 に戻らない）。Kitty の表示の上限（列の4倍まで）で見る
    func testFilterKeepsTerminalSizeAcrossReset() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        var shown = Data()
        s.onScreenBytes = { shown += $0 }
        s.terminalGrid = { (200, 60, (8, 16)) }
        s.viewSize(cols: 200, rows: 60)
        try await deliver(rig, link, screenOpened(5))          // 作り直し（onReset）の後も
        try await deliver(rig, link, screenData(5, kittyDisplay(columns: 500)))
        XCTAssertTrue(shown.contains(Data("c=500".utf8)), "200 列の表示上限（800）の中なので通る")

        // 比べる側: 同じ c=500 は、80 列の端末なら通らない（上限 320）
        let (rig2, s2) = try await fixture()
        let link2 = rig2.links.made[0]
        var shown2 = Data()
        s2.onScreenBytes = { shown2 += $0 }
        s2.terminalGrid = { (80, 24, (8, 16)) }
        s2.viewSize(cols: 80, rows: 24)
        try await deliver(rig2, link2, screenOpened(5))
        try await deliver(rig2, link2, screenData(5, kittyDisplay(columns: 500)))
        XCTAssertFalse(shown2.contains(Data("c=500".utf8)), "80 列では上限を超えて通らない")
    }

    /// 元の大きさのまま置く画像（鯉の絵）は、端末に聞いた今のマスの大きさで数える。聞けなければ通さない
    func testNaturalSizeImagesUseTheCurrentCellPixels() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        var shown = Data(), cell = (width: 0.0, height: 0.0)
        s.onScreenBytes = { shown += $0 }
        s.terminalGrid = { (1, 24, cell) }   // 1列なので、表示は4列まで
        s.viewSize(cols: 80, rows: 24)
        try await deliver(rig, link, screenOpened(5))
        func pixels(_ width: Int) -> Data { Data("\u{1B}_Ga=t,t=d,f=24,s=\(width),v=1,i=1,m=0;\(String(repeating: "A", count: width * 4))\u{1B}\\".utf8) }
        let image = pixels(32), place = Data("\u{1B}_Ga=p,i=1,p=1,c=0,r=0;\u{1B}\\".utf8)
        try await deliver(rig, link, screenData(5, image + place))
        XCTAssertEqual(shown, image)
        cell = (8.9, 16)
        try await deliver(rig, link, screenData(5, place))
        XCTAssertEqual(shown, image + place)
        try await deliver(rig, link, screenData(5, pixels(33) + place))
        XCTAssertEqual(shown, image + place + pixels(33), "端数は切り捨てた大きさで割る（5列になる）")
    }

    // MARK: 入力の送り方

    /// 空の Data は、0 バイトの1通を送って .sent
    func testEmptyInputSendsOneEmptyMessage() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        XCTAssertEqual(s.input(Data()), .sent)
        XCTAssertEqual(acceptedInputs(link), [Data()])
    }

    /// 64 KB ちょうどは1通、1バイト多いと2通（1通目 65,536・2通目 1）。どちらもつなぐと元の並び
    func testInputLimitIsExactAt64KB() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let exact = Data(repeating: 0x61, count: 65_536)
        XCTAssertEqual(s.input(exact), .sent)
        XCTAssertEqual(acceptedInputs(link).map(\.count), [65_536])
        let (rig2, s2) = try await fixture()
        let link2 = rig2.links.made[0]
        try await openScreen(rig2, s2, link2)
        let over = Data(repeating: 0x61, count: 65_537)
        XCTAssertEqual(s2.input(over), .sent)
        XCTAssertEqual(acceptedInputs(link2).map(\.count), [65_536, 1])
        XCTAssertEqual(acceptedInputs(link2).reduce(Data(), +), over)
    }

    /// 分けた入力の途中から積めない: 送ろうとした通は2、受け付けた通は1、戻り値は .sent
    func testSplitInputStopsWhenRefusedMidway() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        link.setAcceptsOnly(next: 1)
        let data = Data(repeating: 0x61, count: 65_537)
        XCTAssertEqual(s.input(data), .sent)
        XCTAssertEqual(attempts(link, "screen_input"), 2, "送ろうとした通は2")
        XCTAssertEqual(acceptedInputs(link).count, 1, "受け付けた通は1")
    }

    /// 分けた入力の最初から積めない: 送ろうとした通は1（続きを試みない）、受け付けた通は0、戻り値は .failed
    func testSplitInputFailsWhenRefusedFromStart() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        link.setAccepts(false)
        XCTAssertEqual(s.input(Data(repeating: 0x61, count: 65_537)), .failed)
        XCTAssertEqual(attempts(link, "screen_input"), 1, "続きは試みない")
        XCTAssertEqual(acceptedInputs(link).count, 0)
    }

    /// 送り先の番号 beat: 送るたびに、その時の beat を入れる（7 のあと → 7。つなぎ直した後は 0）
    func testBeatIsStampedAndResetsAfterReconnect() async throws {
        let (rig, s) = try await fixture()
        let a = rig.links.made[0]
        try await openScreen(rig, s, a)
        a.emit(.message(cmsg("beat", ["n": .int(7)])))
        try await rig.until { rig.cm.sources["A"]?.beat == 7 }
        XCTAssertEqual(s.input(Data("x".utf8)), .sent)
        XCTAssertEqual(a.accepted.last?.int("beat"), 7)
        let old = try XCTUnwrap(s.currentTarget())

        // 切れた時は、入力は操作できない扱い（.failed）・送り先も無効
        a.finish(LinkClose(kind: .timeout))
        try await rig.until { rig.events.contains(.transportLost(source: "A")) }
        s.sweep(.transportLost(source: "A"))
        XCTAssertEqual(s.input(Data("y".utf8)), .failed)
        XCTAssertNil(s.currentTarget())

        // つなぎ直す（2秒後）→ 操作できる → 画面を開き直す → beat は 0
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .seconds(2))
        try await rig.until { rig.links.made.count == 2 }
        try await makeOperable(rig, "A", rig.links.made[1])
        XCTAssertEqual(s.input(Data("z".utf8)), .failed, "画面がまだ無い")
        s.reopen()
        let b = rig.links.made[1]
        try await deliver(rig, b, screenOpened(6))
        XCTAssertEqual(s.input(Data("w".utf8)), .sent)
        XCTAssertEqual(b.accepted.last?.int("beat"), 0)
        XCTAssertFalse(s.isCurrent(old), "切れる前に取った送り先は、つなぎ直した後は通用しない")
    }

    // MARK: 端末の返事（terminal_reply）

    /// 許されない応答だけを terminalReply → false で 0通。許された応答は、terminal_reply が true の時だけ送る
    func testTerminalReplyNeedsAllowanceAndAllowedForm() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        try await deliver(rig, link, screenOpened(5))   // terminal_reply なし
        XCTAssertFalse(s.terminalReply(Data("\u{1B}[6;20;10t".utf8)), "許されていない時は送らない")
        XCTAssertEqual(acceptedCount(link, "screen_reply"), 0)

        let (rig2, s2) = try await fixture()
        let link2 = rig2.links.made[0]
        s2.viewSize(cols: 80, rows: 24)
        try await deliver(rig2, link2, cmsg("screen_opened", ["screen": .int(5), "terminal_reply": .bool(true)]))
        XCTAssertFalse(s2.terminalReply(Data("\u{1B}[5n".utf8)), "許されない応答だけ → false")
        XCTAssertEqual(acceptedCount(link2, "screen_reply"), 0)
        XCTAssertTrue(s2.terminalReply(Data("\u{1B}[6;20;10t".utf8)))
        XCTAssertEqual(acceptedCount(link2, "screen_reply"), 1)
    }

    /// cellSizeChanged は ESC [ 6 ; 高さ ; 幅 t を screen_reply で送る（terminal_reply が無いと送らない）
    func testCellSizeChangedSendsReplyOnlyWhenAllowed() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        try await deliver(rig, link, cmsg("screen_opened", ["screen": .int(5), "terminal_reply": .bool(true)]))
        s.cellSizeChanged(width: 10, height: 20)
        let reply = link.accepted.first { $0.string("type") == "screen_reply" }
        XCTAssertEqual(B64.stdDecode(reply?.string("data") ?? "") ?? Data(), Data("\u{1B}[6;20;10t".utf8))
        XCTAssertEqual(reply?.int("screen"), 5)
    }

    /// 応答が許されていない時の cellSizeChanged は、何も送らない
    func testCellSizeChangedSendsNothingWithoutAllowance() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        s.cellSizeChanged(width: 10, height: 20)
        XCTAssertEqual(acceptedCount(link, "screen_reply"), 0)
    }

    /// 同じ大きさの知らせでは、待ちを始め直さない（今の大きさが替わった時だけ、200ms を始め直す）
    func testSameSizeAgainDoesNotRestartWait() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        try await deliver(rig, link, screenOpened(5))
        s.viewSize(cols: 100, rows: 30)
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .milliseconds(100))
        s.viewSize(cols: 100, rows: 30)
        rig.clock.advance(by: .milliseconds(100))
        try await rig.until { self.resizes(link).count == 1 }
        XCTAssertEqual(resizes(link).first?.int("cols"), 100)
    }

    /// 大きさを送る待ちは、ちょうど 200ms（199ms では送らず、200ms で送る）
    func testResizeWaitIsExactlyTwoHundredMilliseconds() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        try await deliver(rig, link, screenOpened(5))
        s.viewSize(cols: 100, rows: 30)
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .milliseconds(199))
        await rig.clock.settle()
        XCTAssertEqual(resizes(link).count, 0, "199ms では送らない")
        rig.clock.advance(by: .milliseconds(1))
        try await rig.until { self.resizes(link).count == 1 }
    }

    /// 切る所が文字の途中（4バイトの文字の3つ目の続きのバイト）なら、文字の手前まで戻す。3バイトの続きが並ぶ場合
    func testSplitBacksUpToStartOfFourByteCharacter() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let data = Data("x".utf8) + Data(String(repeating: "\u{1F600}", count: 20_000).utf8)   // 1 + 80,000 バイト
        XCTAssertEqual(s.input(data), .sent)
        let parts = acceptedInputs(link)
        XCTAssertEqual(parts.first?.count, 65_533, "65,536 の手前の、4バイトの文字の始まり")
        XCTAssertTrue(parts.allSatisfy { String(data: $0, encoding: .utf8) != nil }, "どの通も単独で正しい UTF-8")
        XCTAssertEqual(parts.reduce(Data(), +), data)
    }

    /// 待っている間に見えなくなったら、待ちをやめる。見えるようになった時から、200ms を数え直す
    func testHidingCancelsTheResizeWait() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        s.viewSize(cols: 100, rows: 30)
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .milliseconds(100))
        s.setVisible(false)
        try await rig.clock.untilWaiting(0)
        s.setVisible(true)
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .milliseconds(199))
        await rig.clock.settle()
        XCTAssertEqual(resizes(link).count, 0)
        rig.clock.advance(by: .milliseconds(1))
        try await rig.until { self.resizes(link).count == 1 }
    }

    /// 200ms は、待ちを張った時から数える（待ちの Task が走り出す前に時刻が進んでも、その分を足さない）
    func testResizeWaitCountsFromTheTimeItWasArmed() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        s.viewSize(cols: 100, rows: 30)
        rig.clock.advance(by: .milliseconds(200))   // まだ、どの Task も走っていない
        try await rig.until { self.resizes(link).count == 1 }
        XCTAssertEqual(resizes(link).count, 1)
    }

    // MARK: (キ) PC が並べ直すのを待つ

    /// PC の、ペインの範囲の知らせを届ける。rows は画面の行数、height はペインの高さ（0 なら、何か重なっていて範囲が無い）
    private func drew(_ rig: Rig, _ link: FakeLink, _ s: ScreenSession, cols: Int, rows: Int, height: Int) async throws {
        let panes = height == 0 ? "" : #"{"id":1,"x":0,"y":0,"w":\#(cols),"h":\#(height)}"#
        let id = try XCTUnwrap(s.screenId)
        try await deliver(rig, link, screenData(Int64(id), signal(#"{"kind":"panes","cols":\#(cols),"rows":\#(rows),"panes":[\#(panes)]}"#)))
    }

    /// (キ) 新しい大きさを送ってから、PC がその大きさで並べ直した知らせが来るまで、pending。並べ直す前の知らせ（大きさだけ新しい・大きさが前のまま・範囲が無い）では終わらない
    func testRedrawIsPendingUntilThePCMovesThePanes() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        s.viewSize(cols: 100, rows: 20)
        try await advance200(rig)
        try await rig.until { self.resizes(link).count == 1 }
        XCTAssertEqual(s.redraw, .unknown, "範囲を1度も知らせない PC は、待たない")
        try await drew(rig, link, s, cols: 100, rows: 20, height: 20)
        XCTAssertEqual(s.redraw, .done)
        let count = s.resizeCount
        s.viewSize(cols: 100, rows: 30)
        XCTAssertEqual(s.redraw, .done, "まだ送っていない間は、PC は前の並びのまま")
        XCTAssertEqual(s.resizeCount, count)
        try await advance200(rig)
        try await rig.until { self.resizes(link).count == 2 }
        XCTAssertEqual(s.redraw, .pending)
        XCTAssertEqual(s.resizeCount, count + 1)
        for (rows, height) in [(20, 19), (30, 20), (30, 0)] {
            try await drew(rig, link, s, cols: 100, rows: rows, height: height)
            XCTAssertEqual(s.redraw, .pending, "\(rows)行・高さ \(height)")
        }
        try await drew(rig, link, s, cols: 100, rows: 30, height: 30)
        XCTAssertEqual(s.redraw, .done, "並べ直した")
    }

    /// (キ) 並べ直した知らせが来なければ、1秒で待つのをやめる。後から来れば、分かる。画面を閉じたら、忘れる
    func testRedrawGivesUpAfterASecond() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await drew(rig, link, s, cols: 80, rows: 20, height: 20)
        s.viewSize(cols: 80, rows: 30)
        try await advance200(rig)
        try await rig.until { self.resizes(link).count == 1 }
        rig.clock.advance(by: .milliseconds(999))
        XCTAssertEqual(s.redraw, .pending)
        rig.clock.advance(by: .milliseconds(1))
        XCTAssertEqual(s.redraw, .unknown)
        try await drew(rig, link, s, cols: 80, rows: 30, height: 30)
        XCTAssertEqual(s.redraw, .done)
        s.viewSize(cols: 80, rows: 20)
        try await advance200(rig)
        try await rig.until { self.resizes(link).count == 2 }
        XCTAssertEqual(s.redraw, .pending)
        try await deliver(rig, link, screenClosed(Int64(try XCTUnwrap(s.screenId))))
        XCTAssertEqual(s.redraw, .done)
    }
}
