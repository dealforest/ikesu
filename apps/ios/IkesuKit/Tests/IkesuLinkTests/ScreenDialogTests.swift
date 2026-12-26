import XCTest
import IkesuProtocol
import IkesuCore
import IkesuLink

/// ダイアログ・閉じる操作（B1）・進めている最中（B8）・input の戻り値の試験（偽の接続・偽の時計）
@MainActor
final class ScreenDialogTests: ScreenNativeTestCase {

    // MARK: ダイアログの答え

    /// 入力欄のあるダイアログ: 改行の続きは空白1つ、ESC などの制御文字は除く。Ctrl+U・文字・Enter を1通で送る
    func testDialogAnswerSanitizesText() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(input: ""))
        s.confirmDialog(text: "a\n\r\nb\u{1B}c")
        XCTAssertEqual(acceptedInputs(link), [Data([0x15]) + Data("a bc".utf8) + Data([0x0D])], "改行の続きは空白1つ、ESC は除く")
        XCTAssertTrue(s.progressing)
        XCTAssertNil(s.dialog)
        XCTAssertNil(s.nativeShownID, "答えたら、シートが閉じる（番号は nil）")
    }

    /// 入力欄の無いダイアログ: 決定は Enter だけ（Ctrl+U は送らない）
    func testDialogWithoutInputConfirmSendsEnterOnly() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON())
        s.confirmDialog(text: nil)
        XCTAssertEqual(acceptedInputs(link), [Self.keyEnter])
    }

    /// 入力欄のあるダイアログに、答えとして nil を渡すと、空の答え（今の input の中身は使わない）。出る通は、"" を渡した時と同じ
    func testNilAnswerSameAsEmptyAnswer() async throws {
        var sent: [[Data]] = []
        for text in [nil, ""] as [String?] {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            try await show(rig, link, dialogJSON(input: "typed-by-user"))
            s.confirmDialog(text: text)
            sent.append(acceptedInputs(link))
        }
        XCTAssertEqual(sent[0], sent[1])
        XCTAssertEqual(sent[0], [Data([0x15, 0x0D])], "Ctrl+U と Enter だけ（中身は空）")
    }

    /// 入力欄の無いダイアログの決定を2回: Enter はちょうど1通（2回目は、ダイアログが無いので何も送らない）
    func testConfirmTwiceSendsEnterOnce() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON())
        s.confirmDialog(text: nil)
        s.confirmDialog(text: nil)
        XCTAssertEqual(acceptedInputs(link), [Self.keyEnter])
    }

    /// 取り消しを2回: Esc はちょうど1通
    func testCancelTwiceSendsEscOnce() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON())
        s.cancelDialog()
        s.cancelDialog()
        XCTAssertEqual(acceptedInputs(link), [Self.keyEsc])
    }

    /// 決定の後に取り消しても、Esc は送らない（ダイアログは答えて消えている）
    func testCancelAfterConfirmSendsNothing() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON())
        s.confirmDialog(text: nil)
        s.cancelDialog()
        XCTAssertEqual(acceptedInputs(link), [Self.keyEnter])
    }

    /// no_buttons のダイアログでは、決定も取り消しも何も送らない
    func testNoButtonsDialogSendsNothing() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(input: "", noButtons: true))
        s.confirmDialog(text: "x")
        s.cancelDialog()
        XCTAssertEqual(acceptedInputs(link), [])
        XCTAssertFalse(s.progressing)
    }

    /// 合図が消えた後（ダイアログが無い）の決定・取り消しは何も送らない
    func testDialogGoneThenConfirmAndCancelSendNothing() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(input: ""))
        try await showNone(rig, link)
        XCTAssertNil(s.dialog)
        s.confirmDialog(text: "a")
        s.cancelDialog()
        XCTAssertEqual(acceptedInputs(link), [])
    }

    /// continue_only のダイアログ: 取り消しは何も送らない。決定の文字が close なら、決定は Esc（Enter は送らない）
    func testContinueOnlyCancelNothingConfirmCloseSendsEsc() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(confirm: "close", continueOnly: true))
        s.cancelDialog()
        XCTAssertEqual(acceptedInputs(link), [], "continue_only は取り消せない")
        s.confirmDialog(text: nil)
        XCTAssertEqual(acceptedInputs(link), [Self.keyEsc], "閉じる操作は Esc を1回（Enter は送らない）")
    }

    /// 決定の文字が close・cancel のダイアログの決定は、Esc を1回だけ送る（Enter は送らない）
    func testConfirmCloseOrCancelTextSendsEsc() async throws {
        for word in ["close", "cancel"] {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            try await show(rig, link, dialogJSON(confirm: word))
            s.confirmDialog(text: nil)
            XCTAssertEqual(acceptedInputs(link), [Self.keyEsc], "決定の文字が \(word)")
        }
    }

    /// 決定の文字が delete・rename のダイアログの決定は、今までどおり Enter
    func testConfirmDeleteOrRenameSendsEnter() async throws {
        for word in ["delete", "rename"] {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            try await show(rig, link, dialogJSON(confirm: word))
            s.confirmDialog(text: nil)
            XCTAssertEqual(acceptedInputs(link), [Self.keyEnter], "決定の文字が \(word)")
        }
    }

    /// ダイアログの取り消しで、Esc を1回送る（cancel の文字が空・普通の文字）
    func testCancelDialogSendsEsc() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(cancel: "no"))
        s.cancelDialog()
        XCTAssertEqual(acceptedInputs(link), [Self.keyEsc])
        XCTAssertTrue(s.progressing)
    }

    // MARK: 閉じる操作（B1 dismissMenu と B8 の閉じる）

    /// メニューを選ばずに閉じる: Esc を1回送る。もう一度呼んでも増えない。閉じた後は入力が .held
    func testDismissMenuSendsEscOnce() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.dismissMenu()
        XCTAssertEqual(acceptedInputs(link), [Self.keyEsc])
        s.dismissMenu()
        XCTAssertEqual(acceptedInputs(link), [Self.keyEsc], "もう一度呼んでも増えない")
        XCTAssertNil(s.menu)
        XCTAssertNil(s.nativeShownID)
        XCTAssertTrue(s.progressing)
        XCTAssertEqual(s.input(Data("x".utf8)), .held)
    }

    /// メニューの無い時（選んだ後・合図の消えた後・片付けの後・PC の選び替えの後）は、Esc を送らない
    func testDismissMenuSendsNothingWhenNoMenu() async throws {
        // 選んだ後
        do {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
            s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
            let before = acceptedInputs(link).count
            s.dismissMenu()
            XCTAssertEqual(acceptedInputs(link).count, before, "選んだ後は Esc を送らない")
        }
        // 合図が消えた後
        do {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
            try await showNone(rig, link)
            s.dismissMenu()
            XCTAssertEqual(acceptedInputs(link), [])
        }
        // 片付け（①）の後
        do {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
            s.sweep(.transportLost(source: "A"))
            s.dismissMenu()
            XCTAssertEqual(acceptedInputs(link), [])
        }
        // PC を選び替えた後
        do {
            let (rig, s) = try await fixture(["A", "B"])
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
            s.select(source: "B")
            s.dismissMenu()
            XCTAssertEqual(acceptedInputs(link), [])
        }
    }

    /// 表示できなくなって戻り、大きさを知らせ直した後も、メニューを閉じると Esc を1回送る
    func testDismissMenuAfterDisplayRoundTripSendsEsc() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.setDisplayable(false)
        s.setDisplayable(true)
        s.viewSize(cols: 80, rows: 24)
        s.dismissMenu()
        XCTAssertEqual(acceptedInputs(link), [Self.keyEsc])
    }

    /// メニューの無い状態で閉じる操作を、送り先が無い時にしても、何も変えない（メニューが出たまま）
    func testChooseAndDismissKeepMenuWhenNothingWritten() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        let items = try XCTUnwrap(s.menu?.items)
        link.setAccepts(false)
        s.chooseMenu(item: items[2])
        XCTAssertFalse(s.progressing, "1通も積めなかったので、進めている最中にしない")
        XCTAssertEqual(s.menu?.items, items, "メニューはそのまま")
        s.dismissMenu()
        XCTAssertFalse(s.progressing)
        XCTAssertEqual(s.menu?.items, items, "閉じる操作も積めなければ、そのまま")
        XCTAssertEqual(s.nativeShownID != nil, true)
    }

    /// ダイアログで1通も積めなかった時: 決定・取り消しは、ダイアログも進めている最中もそのまま
    func testConfirmAndCancelKeepDialogWhenNothingWritten() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(input: ""))
        link.setAccepts(false)
        s.confirmDialog(text: "a")
        XCTAssertNotNil(s.dialog)
        XCTAssertFalse(s.progressing)
        s.cancelDialog()
        XCTAssertNotNil(s.dialog)
        XCTAssertFalse(s.progressing)
    }

    /// 送り先が無い（表示できない）間の chooseMenu は何もしない（メニューは残り、戻った後に選べる）
    func testChooseMenuWhileNotDisplayableIsNoop() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.setDisplayable(false)
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        XCTAssertFalse(s.progressing)
        XCTAssertNotNil(s.menu, "メニューは出たまま")
        XCTAssertEqual(acceptedInputs(link), [])
        s.setDisplayable(true)
        s.viewSize(cols: 80, rows: 24)
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        XCTAssertEqual(acceptedInputs(link), [Self.keyDown], "戻った後は、そのまま選べる")
    }

    // MARK: 閉じる操作の後の合図（B8）

    /// 閉じる操作（Esc）の後、同じ問いのダイアログ・違うダイアログ・一覧は、画面に出さない。空の合図で終わる
    func testClosingDialogIgnoresLaterSignalsUntilNone() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(title: "prune merged workspaces", detail: "調査中", confirm: "close", continueOnly: true))
        s.confirmDialog(text: nil)
        XCTAssertEqual(acceptedInputs(link), [Self.keyEsc], "Esc が1通で、Enter は 0通")
        try await show(rig, link, dialogJSON(title: "prune merged workspaces", detail: "review", confirm: "review deletion"))
        XCTAssertNil(s.dialog, "遅れて届いた別の問いは出さない")
        XCTAssertTrue(s.progressing)
        s.confirmDialog(text: nil)
        XCTAssertEqual(acceptedInputs(link), [Self.keyEsc], "その間の決定は 0通")
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        XCTAssertNil(s.menu)
        XCTAssertTrue(s.progressing)
        try await showNone(rig, link)
        XCTAssertFalse(s.progressing, "空の合図で終わる")
        XCTAssertEqual(acceptedInputs(link), [Self.keyEsc])
    }

    /// 取り消しの文字が cancel・空の取り消し（閉じる操作）の後、違うダイアログは出ない。空の合図で終わる
    func testClosingCancelTextAndEmptyCancelHideNextDialog() async throws {
        for word in ["cancel", ""] {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            try await show(rig, link, dialogJSON(title: "x", cancel: word))
            s.cancelDialog()
            XCTAssertEqual(acceptedInputs(link), [Self.keyEsc])
            try await show(rig, link, dialogJSON(title: "other"))
            XCTAssertNil(s.dialog, "取り消しの文字 \(word): 違うダイアログは出ない")
            try await showNone(rig, link)
            XCTAssertFalse(s.progressing)
        }
    }

    /// 取り消しの文字が back の取り消しは閉じる操作でない: 前の問い（違うダイアログ）は出る
    func testBackCancelShowsPreviousQuestion() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(title: "x", cancel: "back"))
        s.cancelDialog()
        XCTAssertEqual(acceptedInputs(link), [Self.keyEsc])
        try await show(rig, link, dialogJSON(title: "other"))
        XCTAssertEqual(s.dialog?.title, "other", "back の後の違うダイアログは出る")
        XCTAssertFalse(s.progressing)
    }

    /// 閉じる操作の後、同じ問いの合図は、取り消し（back 以外）でも待つ（空の合図まで）
    func testBackCancelWaitsForSameQuestion() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(title: "same", cancel: "back"))
        s.cancelDialog()
        try await show(rig, link, dialogJSON(title: "same", cancel: "back"))
        XCTAssertNil(s.dialog, "同じ問いは出さない（待つ）")
        XCTAssertTrue(s.progressing)
    }

    // MARK: 進めている最中の、同じ問いの扱い（B8）

    /// 入力欄のあるダイアログに答えた後、打ち込みの途中の合図（a・ab・abc）は出さず、待つ。空の合図で終わる
    func testTypingEchoesAreHeldUntilNone() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(title: "q", detail: "d", input: ""))
        s.confirmDialog(text: "abc")
        XCTAssertEqual(acceptedInputs(link).count, 1)
        for typed in ["a", "ab", "abc"] {
            try await show(rig, link, dialogJSON(title: "q", detail: "d", input: typed))
            XCTAssertNil(s.dialog, "打ち込みの途中（\(typed)）は出さない")
            XCTAssertTrue(s.progressing)
            XCTAssertEqual(acceptedInputs(link).count, 1, "その間の決定は 0通")
        }
        try await showNone(rig, link)
        XCTAssertFalse(s.progressing)
    }

    /// lines だけが違う合図は、同じ問い（待つ）。detail が違う合図は、新しい問い（出す）
    func testLinesOnlyWaitsDetailChangeShows() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(title: "q", detail: "d", input: ""))
        s.confirmDialog(text: "abc")
        try await show(rig, link, dialogJSON(title: "q", detail: "d", lines: ["調査の結果"], input: "abc"))
        XCTAssertNil(s.dialog, "lines だけの違いは待つ")
        XCTAssertTrue(s.progressing)
        try await show(rig, link, dialogJSON(title: "q", detail: "名前が空です", input: "abc"))
        XCTAssertNotNil(s.dialog, "detail が違えば、新しい問い")
        XCTAssertFalse(s.progressing)
    }

    /// 確認の文字（confirm）だけが違う合図は、新しい問い（出す）
    func testConfirmWordChangeShows() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(title: "q", detail: "d", input: ""))
        s.confirmDialog(text: "abc")
        try await show(rig, link, dialogJSON(title: "q", detail: "d", input: "abc", confirm: "ok2"))
        XCTAssertNotNil(s.dialog)
        XCTAssertFalse(s.progressing)
    }

    /// 入力欄の無いダイアログを決めた後の同じ問いは、待つ。detail だけが短くなった時も待つ。confirm が違えば出る（Enter は全部で1通）
    func testNoInputDialogDetailOnlyChangeWaitsThenConfirmChangeShows() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(title: "prune", detail: "review deletion of many workspaces", confirm: "delete"))
        s.confirmDialog(text: nil)
        XCTAssertEqual(acceptedInputs(link), [Self.keyEnter])
        try await show(rig, link, dialogJSON(title: "prune", detail: "review deletion", confirm: "delete"))
        XCTAssertNil(s.dialog, "入力欄が無い物の detail は、幅で切り詰められる = 同じ問い")
        XCTAssertTrue(s.progressing)
        try await show(rig, link, dialogJSON(title: "prune", detail: "review deletion", confirm: "confirm delete"))
        XCTAssertNotNil(s.dialog, "本当の削除の確認は出る")
        XCTAssertEqual(acceptedInputs(link), [Self.keyEnter], "Enter は全部で1通")
    }

    /// 入力欄の無いダイアログの取り消し（back）の後も、同じ問いは待つ
    func testNoInputCancelBackWaitsForSameQuestion() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(title: "q", cancel: "back"))
        s.cancelDialog()
        try await show(rig, link, dialogJSON(title: "q", detail: "changed", cancel: "back"))
        XCTAssertNil(s.dialog)
        XCTAssertTrue(s.progressing)
    }

    /// 時計を始め直すのは、自分が送った物で進んだ時だけ: 取り消しの後の lines だけの合図では始め直さない（取り消しから3秒）
    func testCancelClockNotRestartedByLinesOnlyUpdates() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        var timeouts = 0
        s.onProgressTimedOut = { timeouts += 1 }
        try await show(rig, link, dialogJSON(title: "q", lines: ["0"]))
        s.cancelDialog()
        try await tick(rig, .seconds(2))
        try await show(rig, link, dialogJSON(title: "q", lines: ["1"]))
        try await tick(rig, .seconds(1))
        try await rig.until { timeouts == 1 }
        XCTAssertEqual(acceptedCount(link, "screen_open"), 2)
    }

    /// 時計を始め直すのは、入力欄の文字が替わった時だけ（lines だけを2秒ごとに替えても、最後に文字が替わってから3秒で開き直し）
    func testTypingClockRestartsOnlyWhenInputChanges() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        var timeouts = 0
        s.onProgressTimedOut = { timeouts += 1 }
        try await show(rig, link, dialogJSON(title: "q", detail: "d", input: ""))
        s.confirmDialog(text: "abc")
        try await tick(rig, .seconds(2))
        try await show(rig, link, dialogJSON(title: "q", detail: "d", input: "a"))
        try await tick(rig, .seconds(2))
        try await show(rig, link, dialogJSON(title: "q", detail: "d", input: "ab"))
        try await tick(rig, .seconds(2))
        try await show(rig, link, dialogJSON(title: "q", detail: "d", input: "abc"))
        XCTAssertEqual(timeouts, 0, "打ち込みで、ずっと諦めない")
        try await tick(rig, .seconds(2))
        try await show(rig, link, dialogJSON(title: "q", detail: "d", lines: ["x"], input: "abc"))
        XCTAssertEqual(timeouts, 0)
        try await tick(rig, .seconds(1))
        try await rig.until { timeouts == 1 }
        XCTAssertEqual(acceptedCount(link, "screen_open"), 2)
    }

    /// 全文と同じ合図の後、何も来ない → 3秒で開き直し（答えた文字は覚えない）
    func testNoSignalAfterFullAnswerReopensAtThreeSeconds() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        var timeouts = 0
        s.onProgressTimedOut = { timeouts += 1 }
        try await show(rig, link, dialogJSON(title: "q", detail: "d", input: ""))
        s.confirmDialog(text: "abc")
        try await show(rig, link, dialogJSON(title: "q", detail: "d", input: "abc"))
        XCTAssertEqual(timeouts, 0)
        try await tick(rig, .seconds(3))
        try await rig.until { timeouts == 1 }
        XCTAssertEqual(acceptedCount(link, "screen_close"), 1)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 2)
    }

    // MARK: 諦めた時（3通り）

    /// 諦めた時: 進めている最中が下り、メニュー・ダイアログは無く、閉じて開き直し、知らせが1回、Esc は 0通。
    /// 3通り（一覧の途中・ダイアログの答え・同じ空の答えの2回目）で、同じ結果
    func testGiveUpSameResultThreeWays() async throws {
        // (ア) メニューで選んでいる途中（合図を入れない）
        do {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 0))
            var timeouts = 0
            s.onProgressTimedOut = { timeouts += 1 }
            s.chooseMenu(item: try XCTUnwrap(s.menu?.items[3]))
            try await tick(rig, .seconds(3))
            try await rig.until { timeouts == 1 }
            assertGaveUp(rig, s, link, "menu")
        }
        // (イ) 入力欄のあるダイアログに build と答えた（合図を入れない）
        do {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            try await show(rig, link, dialogJSON(title: "q", detail: "d", input: ""))
            var timeouts = 0
            s.onProgressTimedOut = { timeouts += 1 }
            s.confirmDialog(text: "build")
            try await tick(rig, .seconds(3))
            try await rig.until { timeouts == 1 }
            assertGaveUp(rig, s, link, "dialog")
        }
        // (ウ) 同じ空の答えを2回（2回目の前に detail だけが違う合図 = もう一度出る）
        do {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            var timeouts = 0
            s.onProgressTimedOut = { timeouts += 1 }
            try await show(rig, link, dialogJSON(title: "q", detail: "d1", input: ""))
            s.confirmDialog(text: "")
            try await show(rig, link, dialogJSON(title: "q", detail: "d2", input: ""))
            XCTAssertNotNil(s.dialog, "detail だけが違うと、もう一度出る")
            s.confirmDialog(text: "")
            XCTAssertEqual(acceptedInputs(link).count, 2)
            try await tick(rig, .seconds(3))
            try await rig.until { timeouts == 1 }
            assertGaveUp(rig, s, link, "dialog2")
        }
    }

    /// 諦めた後の遅れた合図（前の画面の番号 5）は何も送らない。新しい画面（番号 6）を採用すると、入力は送れる
    func testLateSignalFromOldScreenSendsNothingAfterGiveUp() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        var timeouts = 0
        s.onProgressTimedOut = { timeouts += 1 }
        try await tick(rig, .seconds(3))
        try await rig.until { timeouts == 1 }
        let keysBefore = attempted(link, "screen_input").count
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 1), n: 5)
        XCTAssertEqual(attempted(link, "screen_input").count, keysBefore, "前の画面の番号の合図には何も送らない")
        try await deliver(rig, link, screenOpened(6))
        XCTAssertEqual(s.input(Data("x".utf8)), .sent, "新しい画面へ送れる")
        XCTAssertEqual(attempted(link, "screen_input").count, keysBefore + 1)
    }

    /// 端末が見えていない間に諦める: 閉じるが、開き直しは見えるようになってから（screen_open は 1通のまま）
    func testGiveUpWhileHiddenReopensOnlyWhenVisible() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        var timeouts = 0
        s.onProgressTimedOut = { timeouts += 1 }
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        s.setVisible(false)
        try await tick(rig, .seconds(3))
        try await rig.until { timeouts == 1 }
        XCTAssertEqual(acceptedCount(link, "screen_close"), 1)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1, "見えていない間は開かない")
        s.setVisible(true)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 2, "見えるようになったら、1つ開く")
    }

    /// 諦めた時、保存を確かめていないファイルがあれば、onFilesUnconfirmed が1回
    func testGiveUpWithUnconfirmedFileNotifiesOnce() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let t = try XCTUnwrap(s.currentTarget())
        XCTAssertTrue(s.sendFile(name: "f", data: Data("x".utf8), target: t))
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        var notes = 0
        s.onFilesUnconfirmed = { notes += 1 }
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        try await tick(rig, .seconds(3))
        try await rig.until { notes == 1 }
        XCTAssertEqual(s.unconfirmedFiles, 0)
    }

    /// 最後のキーの後も、合図まで止める: 途中の一覧を1つだけ進めた所で Enter を入れても .held。合図が来て、目当ての行で Enter 1通。
    /// その後も、panes の合図で止まり、空の合図で .sent
    func testHeldUntilNoneAfterEnter() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[3]))
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 1))
        XCTAssertEqual(s.input(Self.keyEnter), .held, "途中で Enter を入れない")
        XCTAssertEqual(acceptedInputs(link), [Self.keyDown, Self.keyDown], "矢印だけ（Enter は送らない）")
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 2))
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 3))
        XCTAssertEqual(acceptedInputs(link).last, Self.keyEnter, "目当ての行で Enter")
        XCTAssertTrue(s.progressing)
        XCTAssertEqual(s.input(Data("x".utf8)), .held)
        try await show(rig, link, json(["kind": "panes", "cols": 80, "rows": 24, "panes": []]))
        XCTAssertTrue(s.progressing, "panes では終わらない")
        XCTAssertEqual(s.input(Data("x".utf8)), .held)
        try await showNone(rig, link)
        XCTAssertFalse(s.progressing)
        XCTAssertEqual(s.input(Data("x".utf8)), .sent)
    }

    /// 最後の操作（閉じる・答え）の後に、合図が来ない → 3秒で開き直し（画面を閉じ、知らせは1回、Esc と Enter は増えない）
    func testNoSignalAfterLastKeyGivesUp() async throws {
        // メニューの Enter
        do {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
            var timeouts = 0
            s.onProgressTimedOut = { timeouts += 1 }
            s.chooseMenu(item: try XCTUnwrap(s.menu?.items[1]))
            try await show(rig, link, menuJSON(Self.rowsABC, sel: 1))
            XCTAssertEqual(acceptedInputs(link).last, Self.keyEnter)
            try await tick(rig, .milliseconds(2900))
            XCTAssertEqual(timeouts, 0)
            XCTAssertEqual(s.input(Data("x".utf8)), .held, "まだ待つ")
            XCTAssertEqual(acceptedCount(link, "screen_input"), 2, "矢印1つと Enter 1つだけ")
            try await tick(rig, .milliseconds(100))
            try await rig.until { timeouts == 1 }
            XCTAssertEqual(acceptedCount(link, "screen_open"), 2)
        }
        // dismissMenu の Esc
        do {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
            var timeouts = 0
            s.onProgressTimedOut = { timeouts += 1 }
            s.dismissMenu()
            try await tick(rig, .seconds(3))
            try await rig.until { timeouts == 1 }
            XCTAssertEqual(acceptedInputs(link), [Self.keyEsc])
            XCTAssertEqual(acceptedCount(link, "screen_open"), 2)
        }
    }

    /// 最後の Enter の後の E24: 表示できなくなって戻り、空の合図は、開き直さずに下ろす
    func testDisplayRoundTripAfterLastEnterThenNoneDropsWithoutReopen() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[1]))
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 1))
        XCTAssertEqual(acceptedInputs(link).last, Self.keyEnter)
        s.setDisplayable(false)
        s.setDisplayable(true)
        s.viewSize(cols: 80, rows: 24)
        try await showNone(rig, link)
        XCTAssertFalse(s.progressing, "開き直さない")
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1)
    }

    // MARK: 表示できない間（E24）の、メニュー・ダイアログ・進めている最中

    /// ダイアログが出ている間に表示できなくなっても、画面は閉じず、ダイアログは残る。戻った後に答えられる
    func testDialogSurvivesDisplayLossAndAnswersAfterReturn() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(input: ""))
        s.setDisplayable(false)
        XCTAssertEqual(acceptedCount(link, "screen_close"), 0)
        XCTAssertNotNil(s.dialog)
        s.confirmDialog(text: "a")
        XCTAssertEqual(acceptedInputs(link), [], "表示できない間は答えを送らない")
        XCTAssertNotNil(s.dialog)
        XCTAssertFalse(s.progressing)
        s.setDisplayable(true)
        s.viewSize(cols: 80, rows: 24)
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .milliseconds(200))
        try await rig.until { self.acceptedCount(link, "screen_resize") == 1 }
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1, "開き直さない（大きさを知らせただけ）")
        s.confirmDialog(text: "a")
        XCTAssertEqual(acceptedInputs(link), [Data([0x15]) + Data("a".utf8) + Data([0x0D])])
    }

    /// 進めている最中に表示できなくなり戻る → 1秒の合図（送り先が古い）では何も送らず、chooseMenu から3秒で諦める
    func testProgressSurvivesDisplayLossAndGivesUpAtThree() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 0))
        var timeouts = 0
        s.onProgressTimedOut = { timeouts += 1 }
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[3]))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown])
        s.setDisplayable(false)
        XCTAssertEqual(acceptedCount(link, "screen_close"), 0)
        s.setDisplayable(true)
        s.viewSize(cols: 80, rows: 24)
        try await rig.clock.untilWaiting(2)
        rig.clock.advance(by: .milliseconds(200))
        try await rig.until { self.acceptedCount(link, "screen_resize") == 1 }
        try await tick(rig, .seconds(1))
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 1))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown], "矢印・Enter は 0通")
        XCTAssertEqual(s.input(Data("x".utf8)), .held)
        try await tick(rig, .seconds(2))
        try await rig.until { timeouts == 1 }
        XCTAssertEqual(acceptedCount(link, "screen_close"), 1)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 2)
    }

    /// 表示できない間の .held と .failed の違い: 進めている最中・メニュー・ダイアログは .held、何も無ければ .failed
    func testInputHeldWhileDisplayLostWithMenuButFailedWithNothing() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.setDisplayable(false)
        XCTAssertEqual(s.input(Data("x".utf8)), .held, "メニューが出ていれば、送り先が無くても .held")
        XCTAssertEqual(s.sendFile(name: "f", data: Data("x".utf8), target: SendTarget(source: "A", generation: 1, screenId: 5, openToken: 0)), false)
        s.setDisplayable(true)
        s.viewSize(cols: 80, rows: 24)
        try await showNone(rig, link)
        s.setDisplayable(false)
        XCTAssertEqual(s.input(Data("x".utf8)), .failed, "何も出ていなければ .failed")
    }

    /// 表示できない時に、進めている最中（メニューで Enter を送った後）の入力は .held
    func testInputHeldWhileProgressingEvenIfDisplayLost() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        s.setDisplayable(false)
        XCTAssertEqual(s.input(Data("x".utf8)), .held)
    }

    /// acceptsUserInput は、メニュー・ダイアログ・進めている最中のどれかで false。表示できない間も、それだけで決まる
    func testAcceptsUserInputFollowsMenuDialogAndProgress() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        XCTAssertTrue(s.acceptsUserInput)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        XCTAssertFalse(s.acceptsUserInput)
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        XCTAssertFalse(s.acceptsUserInput)
        try await showNone(rig, link)
        XCTAssertTrue(s.acceptsUserInput)
        s.setDisplayable(false)
        XCTAssertTrue(s.acceptsUserInput, "表示できない間も、メニュー・ダイアログが無ければ true")
        s.setDisplayable(true)
        try await show(rig, link, dialogJSON(input: ""))
        XCTAssertFalse(s.acceptsUserInput)
    }

    // MARK: ファイルと判定（B8）

    /// メニュー・ダイアログ・進めている最中のどれかの間は、ファイルは送らず、持たない（false）。空の合図の後は送れる
    func testSendFileBlockedWhileMenuDialogOrProgressing() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let t = try XCTUnwrap(s.currentTarget())
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        XCTAssertFalse(s.sendFile(name: "m", data: Data("x".utf8), target: t), "メニューの間は送らない")
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        XCTAssertFalse(s.sendFile(name: "p", data: Data("x".utf8), target: t), "進めている最中は送らない")
        XCTAssertEqual(s.input(Data("x".utf8)), .held)
        try await showNone(rig, link)
        try await show(rig, link, dialogJSON(input: ""))
        XCTAssertFalse(s.sendFile(name: "d", data: Data("x".utf8), target: t), "ダイアログの間は送らない")
        XCTAssertEqual(acceptedCount(link, "screen_file"), 0)
        XCTAssertEqual(s.unconfirmedFiles, 0)
        XCTAssertNil(s.fileProgress)
        try await showNone(rig, link)
        XCTAssertEqual(s.input(Data("x".utf8)), .sent)
        XCTAssertTrue(s.sendFile(name: "ok", data: Data("x".utf8), target: t), "空の合図の後は送れる")
        XCTAssertEqual(acceptedCount(link, "screen_file"), 1)
    }

    // MARK: 分けた入力・答えの長さ（B8・64 KB）

    /// 分けた入力の途中から積めなくても、戻り値は .sent。送ろうとした通は2、受け付けた通は1
    func testSplitInputPartlyAcceptedIsSent() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        link.setAcceptsOnly(next: 1)
        let data = Data(repeating: 0x61, count: 70_000)
        XCTAssertEqual(s.input(data), .sent)
        XCTAssertEqual(attemptedInputs(link).count, 2, "送ろうとした通は2")
        XCTAssertEqual(acceptedInputs(link).count, 1, "受け付けた通は1")
    }

    /// 1通も積めなかった分けた入力は、続きを試みず、.failed
    func testSplitInputNothingAcceptedIsFailed() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        link.setAccepts(false)
        let data = Data(repeating: 0x61, count: 70_000)
        XCTAssertEqual(s.input(data), .failed)
        XCTAssertEqual(attemptedInputs(link).count, 1, "続きは試みない")
        XCTAssertEqual(acceptedInputs(link).count, 0)
    }

    /// 答えが 65,536 バイトちょうどは1通。1バイト多いと2通に分かれ、どちらも 65,536 以下で、つなぐと元の並び
    func testDialogAnswerSixtyFourKilobytesBoundary() async throws {
        do {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            try await show(rig, link, dialogJSON(input: ""))
            s.confirmDialog(text: String(repeating: "a", count: 65_534))
            XCTAssertEqual(acceptedInputs(link).map(\.count), [65_536])
        }
        do {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            try await show(rig, link, dialogJSON(input: ""))
            s.confirmDialog(text: String(repeating: "a", count: 65_535))
            let parts = acceptedInputs(link)
            XCTAssertEqual(parts.map(\.count), [65_536, 1])
            XCTAssertEqual(parts.reduce(Data(), +), Data([0x15]) + Data(repeating: 0x61, count: 65_535) + Data([0x0D]))
        }
    }

    /// input に 65,537 バイト → 2通（1通目 65,536）
    func testInputSixtyFiveKilobytesPlusOneSplitsInTwo() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        XCTAssertEqual(s.input(Data(repeating: 0x61, count: 65_537)), .sent)
        XCTAssertEqual(acceptedInputs(link).map(\.count), [65_536, 1])
    }

    /// 答えの文字の途中（分ける長さ）で断られ、続きを送らない → 3秒を待たず、input の替わった合図で始め直さない → 3秒で開き直し
    func testDialogAnswerRefusedMidwayGivesUpWithoutRestart() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        var timeouts = 0
        s.onProgressTimedOut = { timeouts += 1 }
        try await show(rig, link, dialogJSON(input: ""))
        link.setAcceptsOnly(next: 1)
        s.confirmDialog(text: String(repeating: "a", count: 70_000))
        XCTAssertEqual(attemptedInputs(link).count, 2)
        XCTAssertEqual(acceptedInputs(link).count, 1)
        link.setAcceptsOnly(next: nil)
        try await tick(rig, .seconds(1))
        try await show(rig, link, dialogJSON(input: "aaaa"))
        XCTAssertEqual(timeouts, 0)
        try await tick(rig, .seconds(2))
        try await rig.until { timeouts == 1 }
        XCTAssertEqual(acceptedCount(link, "screen_open"), 2)
    }

    /// 答えの途中で断られた後に、空の合図 → 3秒を待たず下ろす。開き直さない
    func testDialogAnswerRefusedThenNoneDropsWithoutReopen() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(input: ""))
        link.setAcceptsOnly(next: 1)
        s.confirmDialog(text: String(repeating: "a", count: 70_000))
        link.setAcceptsOnly(next: nil)
        try await showNone(rig, link)
        XCTAssertFalse(s.progressing)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1)
    }

    // MARK: 進めている最中の E24 と、ダイアログの E24

    /// ダイアログの答えの後に表示できなくなり、戻る（送り先が変わる）。その後の入力は .held。3秒で開き直しが1回
    func testDialogProgressDisplayRoundTripGivesUpOnce() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        var timeouts = 0
        s.onProgressTimedOut = { timeouts += 1 }
        try await show(rig, link, dialogJSON(input: ""))
        s.confirmDialog(text: "")
        s.setDisplayable(false)
        s.setDisplayable(true)
        s.viewSize(cols: 80, rows: 24)
        try await rig.clock.untilWaiting(2)
        rig.clock.advance(by: .milliseconds(200))
        try await rig.until { self.acceptedCount(link, "screen_resize") == 1 }
        XCTAssertEqual(s.input(Data("x".utf8)), .held)
        try await tick(rig, .seconds(3))
        try await rig.until { timeouts == 1 }
        XCTAssertEqual(acceptedCount(link, "screen_open"), 2, "開き直しは1回")
        XCTAssertEqual(acceptedCount(link, "screen_input"), 1, "前の画面への答えは送らない")
    }

    // MARK: 端末の応答（terminalReply）と進めている最中

    /// 許されない応答（OSC 52 のクリップボード）は残らず、送らずに false。許された応答（端末の状態 0n）は送って true
    func testTerminalReplyFilteredAndSent() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openReply(rig, s, link)
        XCTAssertFalse(s.terminalReply(Data("\u{1B}]52;c;aGk=\u{07}".utf8)), "クリップボードの応答は許されない")
        XCTAssertEqual(acceptedCount(link, "screen_reply"), 0, "0通")
        XCTAssertTrue(s.terminalReply(Data("\u{1B}[0n".utf8)))
        XCTAssertEqual(acceptedCount(link, "screen_reply"), 1)
    }

    /// 進めている最中も、端末の応答は送る（入力の判定では止めない）。表示できない間は送らない
    func testTerminalReplySentWhileProgressing() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openReply(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        XCTAssertTrue(s.progressing)
        XCTAssertTrue(s.terminalReply(Data("\u{1B}[0n".utf8)), "進めている最中も送る")
        XCTAssertEqual(acceptedCount(link, "screen_reply"), 1)
        XCTAssertEqual(acceptedInputs(link), [Self.keyDown], "応答は入力欄の物ではない")
        s.setDisplayable(false)
        XCTAssertFalse(s.terminalReply(Data("\u{1B}[0n".utf8)), "表示できない間は送らない")
        XCTAssertEqual(acceptedCount(link, "screen_reply"), 1)
    }

    /// 閉じる操作（決定の文字が cancel）の後も、遅れた違う問いは出さず、空の合図で終わる（close と同じ）
    func testClosingCancelWordAlsoHidesLaterDialogs() async throws {
        for word in ["close", "cancel"] {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            try await show(rig, link, dialogJSON(title: "prune", detail: "調査中", confirm: word, continueOnly: true))
            s.confirmDialog(text: nil)
            XCTAssertEqual(acceptedInputs(link), [Self.keyEsc], word)
            try await show(rig, link, dialogJSON(title: "prune", detail: "review", confirm: "review deletion"))
            XCTAssertNil(s.dialog, word)
            XCTAssertTrue(s.progressing, word)
            try await showNone(rig, link)
            XCTAssertFalse(s.progressing, word)
        }
    }

    // MARK: 閉じる操作の時の、送る物と時計（B8 の閉じる操作）

    /// 閉じる操作（取り消し）の後に、打ち込みの文字が変わっても時計は始め直さない（3秒で開き直す）
    func testClosingCancelDoesNotRestartOnLinesOnly() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        var timeouts = 0
        s.onProgressTimedOut = { timeouts += 1 }
        try await show(rig, link, dialogJSON(title: "q", input: "", cancel: "cancel"))
        s.cancelDialog()
        try await tick(rig, .seconds(2))
        try await show(rig, link, dialogJSON(title: "q", input: "x", cancel: "cancel"))
        XCTAssertEqual(timeouts, 0, "取り消しの後の合図で、時計は始め直さない（2秒の時点）")
        try await tick(rig, .seconds(1))
        try await rig.until { timeouts == 1 }
        XCTAssertEqual(timeouts, 1, "取り消しから3秒で、1回だけ")
    }
}

extension ScreenDialogTests {
    /// 諦めた後の、共通の結果: 進めている最中が下り、メニュー・ダイアログは無い。閉じて（screen_close 1）開き直し（screen_open が2つ目）。Esc は送らない
    func assertGaveUp(_ rig: Rig, _ s: ScreenSession, _ link: FakeLink, _ name: String) {
        XCTAssertFalse(s.progressing, name)
        XCTAssertNil(s.menu, name)
        XCTAssertNil(s.dialog, name)
        XCTAssertEqual(acceptedCount(link, "screen_close"), 1, name)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 2, name)
        XCTAssertFalse(attemptedInputs(link).contains(Self.keyEsc), "\(name): Esc は送らない")
    }

    /// 送り先が古くなった後の input（渡した target）は、画面の番号が残っていても送らず .failed
    func testStaleTargetInputFailsWhileScreenStillOpen() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let t = try XCTUnwrap(s.currentTarget())
        s.setDisplayable(false)
        s.setDisplayable(true)
        s.viewSize(cols: 80, rows: 24)
        XCTAssertEqual(s.input(Data("x".utf8), target: t), .failed, "送り先の番号が進んだ")
        XCTAssertEqual(attemptedInputs(link), [], "何も送らない")
        XCTAssertEqual(s.input(Data("y".utf8)), .sent, "今の送り先なら送れる")
    }

    /// 許されていない（terminal_reply の無い）画面では、許された形の応答も送らない
    func testTerminalReplyNotAllowedWithoutFlag() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        XCTAssertFalse(s.terminalReply(Data("\u{1B}[0n".utf8)))
        XCTAssertEqual(attemptedInputs(link), [])
        XCTAssertEqual(acceptedCount(link, "screen_reply"), 0)
    }

    /// 進めている最中を Enter などで終えた（合図で下りた）後は、3秒の時計が残らない
    func testProgressClockLeavesNoTimerWhenEnded() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        try await rig.clock.untilWaiting(1)
        XCTAssertEqual(rig.clock.waiting, 1, "進めている最中の時計が1つ")
        try await showNone(rig, link)
        try await rig.clock.untilWaiting(0)   // 取り消されていなければ、上限で失敗する
        XCTAssertEqual(rig.clock.waiting, 0, "下りた後に時計が残らない")
        XCTAssertFalse(s.progressing)
    }

    /// 分けた入力の途中で断られたら、その後の通は試みない（3通に分かれる入力で、2通目を断る → 試みたのは2通）
    func testSplitInputStopsAfterFirstRefusal() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        link.setAcceptsOnly(next: 1)
        XCTAssertEqual(s.input(Data(repeating: 0x61, count: 150_000)), .sent)
        XCTAssertEqual(attemptedInputs(link).count, 2, "3通目は試みない")
        XCTAssertEqual(acceptedInputs(link).map(\.count), [65_536])
    }

    /// 4バイトの文字が切れ目をまたぐ時、手前へ戻るのは最大3バイト（頭の1バイト + 4バイトの文字の列で、戻り3バイトの所で切る）
    func testChunkBacksUpToCharacterStartWithThreeContinuationBytes() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let text = "a" + String(repeating: "\u{1F600}", count: 17_000)
        let data = Data(text.utf8)
        XCTAssertEqual(data.count, 68_001)
        XCTAssertEqual(s.input(data), .sent)
        let parts = acceptedInputs(link)
        XCTAssertEqual(parts.map(\.count), [65_533, 2_468], "文字の先頭（65,533）で切る")
        XCTAssertNotNil(String(data: parts[0], encoding: .utf8))
        XCTAssertEqual(parts[0] + parts[1], data)
    }

    /// ダイアログに答えた後に一覧が来たら、進めている最中は終わる（3秒たっても、画面を閉じて開き直さない）
    func testMenuAfterADialogAnswerEndsProgress() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(input: ""))
        s.confirmDialog(text: "x")
        XCTAssertTrue(s.progressing)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        XCTAssertFalse(s.progressing)
        await rig.clock.settle()
        rig.clock.advance(by: .seconds(3))
        await rig.clock.settle()
        XCTAssertEqual(acceptedCount(link, "screen_close"), 0)
        XCTAssertEqual(s.menu?.items.count, 3, "一覧は出たまま")
    }

    /// 3秒は、送った時から数える（待ちの Task が走り出す前に時刻が進んでも、その分を足さない）
    func testProgressWaitCountsFromTheTimeItWasArmed() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(input: ""))
        s.confirmDialog(text: "x")
        rig.clock.advance(by: .seconds(3))   // まだ、どの Task も走っていない
        try await rig.until { !s.progressing }
        XCTAssertEqual(acceptedCount(link, "screen_close"), 1)
    }
}
