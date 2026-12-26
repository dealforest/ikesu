import XCTest
import IkesuProtocol
import IkesuCore
import IkesuLink

/// 片付け（sweep ①②③）・閉じる文の取り方（closingMessage）・照合の細部（組に合わない通・壊れた data・番号の上限）の試験（偽の接続・偽の時計）。
/// ①②③ の違い: ① は画面の番号と応答待ちを捨て、onReset を呼ばない。② は同じに加えて（今見ている PC なら）onReset を1回。③ は全部。
@MainActor
final class ScreenSweepTests: ScreenSessionTestCase {

    private func gen(_ rig: Rig, _ id: String) -> Int { rig.cm.sources[id]?.generation ?? -1 }
    private func feed(_ s: ScreenSession, _ rig: Rig, _ src: String, _ m: JSONValue) -> ScreenSession.Notice? {
        s.handle(message: m, source: src, generation: gen(rig, src))
    }
    private func panesSignal() -> Data {
        signal(#"{"kind":"panes","cols":80,"rows":24,"panes":[{"x":0,"y":0,"w":40,"h":24}],"space":"main"}"#)
    }

    // MARK: ① 切れた（今の PC）

    /// ① は画面の番号・応答待ち・合図・大きさを送る予定を捨てる。onReset は呼ばない。最後の画面（hasLastScreen）と panes は残す
    func testTransportLostKeepsLastScreenAndPanesWithoutReset() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await deliver(rig, link, screenData(5, Data("x".utf8)))
        try await deliver(rig, link, screenData(5, panesSignal()))
        XCTAssertNotNil(s.panes)
        var resets = 0
        s.onReset = { resets += 1 }
        s.sweep(.transportLost(source: "A"))
        XCTAssertNil(s.screenId)
        XCTAssertEqual(resets, 0, "① では onReset を呼ばない")
        XCTAssertTrue(s.hasLastScreen)
        XCTAssertNotNil(s.panes, "① では panes を残す")
        XCTAssertEqual(s.source, "A", "送り先（今見ている PC）は変えない")
    }

    /// ① は、その PC の応答待ちを捨てる。後から来た応答は、新しい要求ではないので screen_close だけを返す
    func testTransportLostDropsPendingOpenSoLateReplyOnlyCloses() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        XCTAssertTrue(s.isOpening(source: "A"))
        s.sweep(.transportLost(source: "A"))
        XCTAssertFalse(s.isOpening(source: "A"))
        XCTAssertNil(feed(s, rig, "A", screenOpened(5)))
        XCTAssertNil(s.screenId)
        XCTAssertEqual(acceptedCount(link, "screen_close"), 1)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1, "次のきっかけまで、新しい要求は出さない")
    }

    /// ① の後は、つなぎ直して reopen() で開く（画面の番号は無い・大きさは残る）
    func testTransportLostThenReopenOpensWithKnownSize() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        s.sweep(.transportLost(source: "A"))
        s.reopen()
        XCTAssertEqual(acceptedCount(link, "screen_open"), 2)
        XCTAssertEqual(link.accepted.last?.int("cols"), 80)
        XCTAssertEqual(link.accepted.last?.int("rows"), 24)
    }

    // MARK: ② 鍵（今見ている PC と、今見ていない PC）

    /// ② の今見ている PC: onReset を1回。画面の番号・hasLastScreen・panes を消す。合図も消える
    func testMachineSweepCurrentResetsOnceAndClearsLastScreen() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await deliver(rig, link, screenData(5, Data("x".utf8)))
        try await deliver(rig, link, screenData(5, panesSignal()))
        var resets = 0
        s.onReset = { resets += 1 }
        s.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertEqual(resets, 1)
        XCTAssertNil(s.screenId)
        XCTAssertFalse(s.hasLastScreen)
        XCTAssertNil(s.panes)
        XCTAssertNil(s.menu)
        XCTAssertNil(s.dialog)
        XCTAssertEqual(s.source, "A")
    }

    /// ② の今見ていない PC: 表示中の端末と画面の番号は変えない。その PC の応答待ちだけ消える。onReset は呼ばない
    func testMachineSweepOtherPCKeepsScreenAndOnlyClearsItsPending() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        let linkA = rig.links.made[0]
        let linkB = rig.links.made[1]
        s.viewSize(cols: 80, rows: 24)
        XCTAssertTrue(s.isOpening(source: "A"))
        s.select(source: "B")
        try await deliver(rig, linkB, screenOpened(5))
        var resets = 0
        s.onReset = { resets += 1 }
        XCTAssertTrue(s.isOpening(source: "A"), "A は捨てる印つきの応答待ち")
        s.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertFalse(s.isOpening(source: "A"))
        XCTAssertEqual(resets, 0)
        XCTAssertEqual(s.screenId, 5)
        XCTAssertEqual(s.source, "B")
        s.select(source: "A")
        XCTAssertEqual(acceptedCount(linkA, "screen_open"), 2, "A へ戻ると、1つ出る（消えていなければ出ない）")
        XCTAssertEqual(acceptedCount(linkB, "screen_close"), 1, "B の画面は、A へ替えた時に閉じる")
    }

    /// 鍵（② の今見ていない PC）で、A が応答待ちでも、A の応答は来ない扱い。B の番号は変わらない（上の試験の続き）
    func testMachineSweepOfPendingOtherPCMakesLateReplyCloseOnly() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        let linkA = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        s.select(source: "B")
        s.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertNil(feed(s, rig, "A", screenOpened(5)))
        XCTAssertEqual(acceptedCount(linkA, "screen_close"), 1)
        XCTAssertEqual(acceptedCount(linkA, "screen_open"), 1)
    }

    /// ② の今見ている PC で応答待ちを捨てた後、遅れた応答は採用しない（onReset は1回だけ）
    func testMachineSweepCurrentWhileOpeningDropsEarlyDataAndPending() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        XCTAssertNil(feed(s, rig, "A", screenData(5, Data("early".utf8))))
        var shown = 0
        var resets = 0
        s.onScreenBytes = { shown += $0.count }
        s.onReset = { resets += 1 }
        s.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertEqual(resets, 1)
        XCTAssertNil(feed(s, rig, "A", screenOpened(5)))
        XCTAssertEqual(shown, 0, "取っておいたデータは捨てた")
        XCTAssertEqual(acceptedCount(link, "screen_close"), 1)
        XCTAssertNil(s.screenId)
    }

    // MARK: ③ 全部

    /// ③: 全部の応答待ち（今見ていない PC のも）を捨て、onReset を1回。画面は閉じる（screen_close は返さない）。合図・panes も消す
    func testAllSweepClearsEverythingAndResetsOnce() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        let linkB = rig.links.made[1]
        s.viewSize(cols: 80, rows: 24)
        s.select(source: "B")
        XCTAssertTrue(s.isOpening(source: "B"))
        XCTAssertTrue(s.isOpening(source: "A"), "A の応答は、捨てる印つきで待っている")
        var resets = 0
        s.onReset = { resets += 1 }
        s.sweep(.all)
        XCTAssertEqual(resets, 1)
        XCTAssertFalse(s.isOpening(source: "B"))
        XCTAssertFalse(s.isOpening(source: "A"), "③ は、今見ていない PC の応答待ちも消す")
        XCTAssertNil(s.screenId)
        XCTAssertFalse(s.hasLastScreen)
        XCTAssertNil(s.panes)
        XCTAssertEqual(s.source, "B")
        XCTAssertEqual(acceptedCount(linkB, "screen_close"), 0)
    }

    /// ③ を、見ている PC が無い時に呼ぶ（細部 20）: onReset を呼ぶ
    func testAllSweepWithoutSourceStillResets() async throws {
        let (_, s) = try await fixture()
        s.select(source: nil)
        var resets = 0
        s.onReset = { resets += 1 }
        s.sweep(.all)
        XCTAssertEqual(resets, 1)
    }

    /// 片付けの後、menu・dialog・panes は nil（① の中の合図と ③ の中の panes）。① の後の panes は残す（上の試験）
    func testSweepsClearSignalsAfterMenuAndDialogShow() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await deliver(rig, link, cmsg("screen_data", ["screen": .int(5), "data": .string(B64.stdEncode(signal(Self.menu3)))]))
        XCTAssertNotNil(s.menu)
        s.sweep(.transportLost(source: "A"))
        XCTAssertNil(s.menu, "① でも、合図は消す")
    }

    // MARK: 手動で開く印は、片付けでは下りない

    /// ①②③ のどれでも、手動で開く印は立ったまま。reopen() で下りる
    func testManualFlagSurvivesEverySweep() async throws {
        for scope in [SweepScope.transportLost(source: "A"), .machine(source: "A", reason: .operateExpired), .all] {
            let (rig, s) = try await fixture()
            s.viewSize(cols: 80, rows: 24)
            XCTAssertEqual(s.openFailed(source: "A", generation: gen(rig, "A")), .failed)
            XCTAssertTrue(s.manualReopenRequired)
            s.sweep(scope)
            XCTAssertTrue(s.manualReopenRequired, "\(scope)")
            XCTAssertEqual(acceptedCount(rig.links.made[0], "screen_open"), 1, "\(scope)")
            s.reopen()
            XCTAssertFalse(s.manualReopenRequired)
        }
    }

    /// 印が立った後の ① → つなぎ直し（operate_ok に当たる reopen()）で下りる。ほかの PC の片付けでは下りない
    func testManualFlagLoweredOnlyAfterReconnectReopen() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        s.viewSize(cols: 80, rows: 24)
        XCTAssertEqual(s.openFailed(source: "A", generation: gen(rig, "A")), .failed)
        s.sweep(.machine(source: "B", reason: .operateExpired))
        XCTAssertTrue(s.manualReopenRequired, "今見ていない PC の片付けでは下りない")
        s.sweep(.transportLost(source: "A"))
        XCTAssertTrue(s.manualReopenRequired)
        s.reopen()
        XCTAssertFalse(s.manualReopenRequired)
    }

    // MARK: 別の PC の片付けで、今の送り先は無効にならない

    /// A の画面が開いていて target を取った後、B の ② ①・B の openFailed（.notOpening）を呼んでも、target は通用し、input が通る
    func testTargetOfCurrentPCSurvivesOtherPCSweeps() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        let linkA = rig.links.made[0]
        try await openScreen(rig, s, linkA)
        let t = try XCTUnwrap(s.currentTarget())
        s.sweep(.machine(source: "B", reason: .operateExpired))
        s.sweep(.transportLost(source: "B"))
        XCTAssertEqual(s.openFailed(source: "B", generation: gen(rig, "B")), .notOpening)
        XCTAssertTrue(s.isCurrent(t))
        XCTAssertEqual(s.input(Data("k".utf8), target: t), .sent)
        XCTAssertEqual(acceptedInputs(linkA), [Data("k".utf8)])
    }

    /// A が開く応答待ちでファイルを持っている間に、B の ② を呼んでも、A の応答の後にファイルが1回出る
    func testPendingFileOfCurrentPCSurvivesOtherPCMachineSweep() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        let linkA = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        let t = try XCTUnwrap(s.currentTarget())
        XCTAssertTrue(s.sendFile(name: "p", data: Data("p".utf8), target: t))
        s.sweep(.machine(source: "B", reason: .operateExpired))
        try await deliver(rig, linkA, screenOpened(5))
        XCTAssertEqual(acceptedCount(linkA, "screen_file"), 1)
    }

    // MARK: 閉じる文（closingMessage）

    /// closingMessage は、画面があれば screen_close の内容を返し、状態は変えない。片付けの後は nil
    func testClosingMessageReturnsCloseBeforeSweepAndNilAfter() async throws {
        let (rig, s) = try await fixture()
        try await openScreen(rig, s, rig.links.made[0])
        let c = try XCTUnwrap(s.closingMessage())
        XCTAssertEqual(c.source, "A")
        XCTAssertEqual(c.message.int("screen"), 5)
        XCTAssertEqual(c.message.string("type"), "screen_close")
        XCTAssertEqual(s.screenId, 5, "状態は変えない")
        s.sweep(.all)
        XCTAssertNil(s.closingMessage())
    }

    /// 画面が無い時の closingMessage は nil（応答待ちでも）
    func testClosingMessageNilWhileOpening() async throws {
        let (rig, s) = try await fixture()
        s.viewSize(cols: 80, rows: 24)
        XCTAssertNil(s.closingMessage())
        _ = rig
    }

    // MARK: 照合の細部（組に合わない通・形の悪い通）

    /// 細部 21: 世代が違う・screen が無い・知らない type の通は、処理せず nil を返す（画面の番号も変わらない）
    func testStaleGenerationAndMissingScreenAreIgnored() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        var shown = 0
        s.onScreenBytes = { shown += $0.count }
        XCTAssertNil(s.handle(message: screenData(5, Data("x".utf8)), source: "A", generation: gen(rig, "A") + 99))
        XCTAssertNil(s.handle(message: cmsg("screen_data", ["data": .string(B64.stdEncode(Data("x".utf8)))]), source: "A", generation: gen(rig, "A")))
        XCTAssertNil(s.handle(message: cmsg("unknown_thing", ["screen": .int(5)]), source: "A", generation: gen(rig, "A")))
        XCTAssertNil(s.handle(message: cmsg("screen_closed", ["screen": .null]), source: "A", generation: gen(rig, "A")))
        XCTAssertEqual(shown, 0)
        XCTAssertEqual(s.screenId, 5)
        XCTAssertEqual(acceptedCount(link, "screen_close"), 0)
    }

    /// 細部 22: base64 が壊れた、または data が無い screen_data は捨てる（流さず、画面の番号も変わらない）
    func testBrokenBase64ScreenDataIsDropped() async throws {
        let (rig, s) = try await fixture()
        try await openScreen(rig, s, rig.links.made[0])
        var shown = 0
        s.onScreenBytes = { shown += $0.count }
        XCTAssertNil(s.handle(message: cmsg("screen_data", ["screen": .int(5), "data": .string("!!!not base64")]), source: "A", generation: gen(rig, "A")))
        XCTAssertNil(s.handle(message: cmsg("screen_data", ["screen": .int(5)]), source: "A", generation: gen(rig, "A")))
        XCTAssertEqual(shown, 0)
        XCTAssertEqual(s.screenId, 5)
    }

    /// 細部 25: 先に閉じた番号は4つまで（古い物から捨てる）。5つ目で最初の番号 1 は覚えていない（採用できる）
    func testEarlyClosedKeepsOnlyFour() async throws {
        let (rig, s) = try await fixture()
        s.viewSize(cols: 80, rows: 24)
        for n in Int64(1)...5 { XCTAssertNil(feed(s, rig, "A", screenClosed(n))) }
        XCTAssertEqual(feed(s, rig, "A", screenOpened(5)), .closedNeedsManualReopen, "5 は覚えている（4つの中）")
        XCTAssertTrue(s.manualReopenRequired, "採用しないので、手動の印")
        let (rig2, s2) = try await fixture()
        s2.viewSize(cols: 80, rows: 24)
        for n in Int64(1)...5 { XCTAssertNil(feed(s2, rig2, "A", screenClosed(n))) }
        XCTAssertEqual(feed(s2, rig2, "A", screenOpened(2)), .closedNeedsManualReopen, "2 も4つの中（覚えるのは4つ）")
    }

    /// 細部 25 の続き: 最初に閉じた番号 1 は捨てられた。応答 1 は採用する
    func testEarlyClosedOldestIsForgotten() async throws {
        let (rig, s) = try await fixture()
        s.viewSize(cols: 80, rows: 24)
        for n in Int64(1)...5 { XCTAssertNil(feed(s, rig, "A", screenClosed(n))) }
        XCTAssertEqual(feed(s, rig, "A", screenOpened(1)), .opened, "1 は4つから落ちた")
        XCTAssertEqual(s.screenId, 1)
    }

    /// 細部 1: 先に届いたデータの上限は、base64 を戻した後のバイトで数える（ちょうど 2 MB は通り、1 バイト超えると失敗）
    func testEarlyLimitCountsDecodedBytes() async throws {
        let (rig, s) = try await fixture()
        s.viewSize(cols: 80, rows: 24)
        let almost = Data(repeating: 0x61, count: 2 * 1024 * 1024 - 1)
        XCTAssertNil(feed(s, rig, "A", screenData(5, almost)))
        XCTAssertNil(feed(s, rig, "A", screenData(5, Data("a".utf8))), "ちょうど 2 MB は通る")
        XCTAssertFalse(s.manualReopenRequired)
        XCTAssertEqual(feed(s, rig, "A", screenData(5, Data("a".utf8))), .openDataOverflow, "1 バイト超えると失敗")
        XCTAssertTrue(s.manualReopenRequired)
    }

    /// つなぎ直しで、前の画面の途中の OSC を持ち越さない（次の画面の出力は、そのまま流れる。終わりの印を待ち続けない）
    func testUnfinishedOSCDoesNotCarryAcrossReconnect() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        var shown = Data()
        var resets = 0
        s.onScreenBytes = { shown += $0 }
        s.onReset = { resets += 1 }
        try await deliver(rig, link, screenData(5, Data("\u{1B}]0;abc".utf8)))
        s.sweep(.transportLost(source: "A"))
        XCTAssertEqual(resets, 0, "① の直後（応答の前）は onReset を呼ばない")
        s.reopen()
        try await deliver(rig, link, screenOpened(6))
        XCTAssertEqual(resets, 1)
        shown = Data()
        try await deliver(rig, link, screenData(6, Data("ok".utf8)))
        XCTAssertEqual(String(decoding: shown, as: UTF8.self), "ok")
    }

    /// つなぎ直しで、前の画面の途中の Kitty の転送を持ち越さない（次の画面の出力は、そのまま流れる）
    func testUnfinishedKittyTransferDoesNotCarryAcrossReconnect() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        var shown = Data()
        s.onScreenBytes = { shown += $0 }
        try await deliver(rig, link, screenData(5, Data("\u{1B}_Ga=T,f=100;AAAA".utf8)))
        s.sweep(.transportLost(source: "A"))
        s.reopen()
        try await deliver(rig, link, screenOpened(6))
        shown = Data()
        try await deliver(rig, link, screenData(6, Data("ok".utf8)))
        XCTAssertEqual(String(decoding: shown, as: UTF8.self), "ok")
    }

    /// つなぎ直しで、前の画面の途中の合図（半分だけ届いた OSC 7767）を次の画面へ持ち越さない。
    /// 持ち越すと、前後の半分がつながって、メニューの合図になってしまう。対照として、全部そろった合図は次の画面で出る
    func testHalfSignalDoesNotJoinAcrossReconnect() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let whole = signal(Self.menu3)
        let half = whole.count / 2
        try await deliver(rig, link, screenData(5, Data(whole.prefix(half))))
        XCTAssertNil(s.menu)
        s.sweep(.transportLost(source: "A"))
        s.reopen()
        try await deliver(rig, link, screenOpened(6))
        try await deliver(rig, link, screenData(6, Data(whole.suffix(from: half))))
        XCTAssertNil(s.menu, "前の画面の半分と、次の画面の残りをつなげない")
        try await deliver(rig, link, screenData(6, whole))
        XCTAssertNotNil(s.menu, "対照: 全部そろった合図は、次の画面で出る")
    }
}
