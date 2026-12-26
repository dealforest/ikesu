import XCTest
import IkesuProtocol
import IkesuCore
import IkesuLink

/// 画面の番号・開く応答待ち・送り先・合図・預かったファイルの試験（偽の接続・偽の時計）。
/// 待ちは `rig.until`（上限5秒）か `rig.clock.untilWaiting`（上限2秒）で作る。決まった時間の sleep は書かない。
@MainActor
final class ScreenSessionTests: ScreenSessionTestCase {

    // MARK: 開く・大きさ

    /// 大きさが分かって、操作できれば、画面を開く要求が1つ出る（大きさは列・行の順）
    func testOpensWhenSizeKnown() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        XCTAssertEqual(acceptedCount(link, "screen_open"), 0, "大きさが分からないうちは開かない")
        s.viewSize(cols: 80, rows: 24)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1)
        let open = link.accepted.first { $0.string("type") == "screen_open" }
        XCTAssertEqual(open?.int("cols"), 80)
        XCTAssertEqual(open?.int("rows"), 24)
        XCTAssertTrue(s.isOpening(source: "A"))
    }

    /// 見えていない間に開き、大きさが変わったら、見えるようになった時に1回だけ送る（200ms の待ちの後）
    func testResizeWaitsForVisibleThenSendsOnce() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        s.setVisible(false)
        s.viewSize(cols: 100, rows: 30)
        XCTAssertEqual(acceptedCount(link, "screen_resize"), 0, "見えていない間は送らない")
        s.setVisible(true)
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .milliseconds(200))
        try await rig.until { self.acceptedCount(link, "screen_resize") == 1 }
        let r = link.accepted.first { $0.string("type") == "screen_resize" }
        XCTAssertEqual(r?.int("cols"), 100)
        XCTAssertEqual(r?.int("rows"), 30)
    }

    /// 同じ大きさなら、見えるようにし直しても何も送らない（待ちも始まらない）
    func testSameSizeSendsNothingOnVisibleAgain() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        s.setVisible(false)
        s.setVisible(true)
        rig.clock.advance(by: .milliseconds(500))
        XCTAssertEqual(acceptedCount(link, "screen_resize"), 0)
    }

    /// 大きさは 20〜300 列、10〜200 行に丸める（ちょうどと1超えの両方）
    func testSizeIsClampedAtBothEnds() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 19, rows: 9)
        let open = link.accepted.first { $0.string("type") == "screen_open" }
        XCTAssertEqual(open?.int("cols"), 20)
        XCTAssertEqual(open?.int("rows"), 10)
        _ = rig
    }

    // MARK: 画面のデータと照合

    /// 画面の番号が一致する screen_data は、守りを通して端末へ流れ、hasLastScreen が true になる
    func testScreenDataReachesTerminal() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        var shown: [Data] = []
        s.onScreenBytes = { shown.append($0) }
        try await deliver(rig, link, screenData(5, Data("hi".utf8)))
        XCTAssertEqual(shown, [Data("hi".utf8)])
        XCTAssertTrue(s.hasLastScreen)
    }

    /// 開く応答より先に届いた screen_data は、応答の後に、届いた順で流れる。流す前に onReset を呼ぶ
    func testDataBeforeOpenedIsReplayedAfterReset() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        var order: [String] = []
        s.onReset = { order.append("reset") }
        s.onScreenBytes = { order.append("bytes:" + String(decoding: $0, as: UTF8.self)) }
        s.viewSize(cols: 80, rows: 24)
        try await deliver(rig, link, screenData(5, Data("a".utf8)))
        XCTAssertEqual(order, [], "応答の前は流さない")
        try await deliver(rig, link, screenData(5, Data("b".utf8)))
        try await deliver(rig, link, screenOpened(5))
        XCTAssertEqual(order, ["reset", "bytes:a", "bytes:b"])
    }

    /// 先に届いた画面の番号が違う screen_data は、開いた番号のものだけ流れる（ほかの番号は流れない）
    func testOtherScreenNumbersAreNotReplayed() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        var shown: [String] = []
        s.onScreenBytes = { shown.append(String(decoding: $0, as: UTF8.self)) }
        s.viewSize(cols: 80, rows: 24)
        try await deliver(rig, link, screenData(4, Data("x".utf8)))
        try await deliver(rig, link, screenData(5, Data("y".utf8)))
        try await deliver(rig, link, screenOpened(5))
        XCTAssertEqual(shown, ["y"])
    }

    /// 応答待ちの間の screen_closed（番号 7）の後の screen_opened（番号 7）は採用せず、手動で開く印を立てる。screen_close は返さない
    func testClosedBeforeOpenedNeedsManualReopen() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        XCTAssertNil(s.handle(message: screenClosed(7), source: "A", generation: 1))
        let n = s.handle(message: screenOpened(7), source: "A", generation: 1)
        XCTAssertEqual(n, .closedNeedsManualReopen)
        XCTAssertTrue(s.manualReopenRequired)
        XCTAssertNil(s.screenId)
        XCTAssertEqual(acceptedCount(link, "screen_close"), 0, "閉じた番号には screen_close を返さない")
        s.setVisible(false)
        s.setVisible(true)
        s.viewSize(cols: 40, rows: 12)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1, "自動では開かない（開いた要求は1つだけ）")
    }

    /// 開いてから5秒を過ぎて PC が画面を閉じた: 自動で開き直す（closedReopening）
    func testClosedAfterFiveSecondsReopens() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        rig.clock.advance(by: .seconds(6))
        let n = s.handle(message: screenClosed(5), source: "A", generation: 1)
        XCTAssertEqual(n, .closedReopening)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 2, "開き直しの要求がちょうど1つ")
        XCTAssertFalse(s.manualReopenRequired)
    }

    /// 開いてすぐ（5秒以内）閉じた: 開き直さず、手動で開く印を立てる。reopen() で1つ出る
    func testClosedWithinFiveSecondsNeedsManualReopen() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        rig.clock.advance(by: .seconds(5))
        let n = s.handle(message: screenClosed(5), source: "A", generation: 1)
        XCTAssertEqual(n, .closedNeedsManualReopen, "ちょうど5秒は『5秒以内』")
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1)
        s.reopen()
        XCTAssertEqual(acceptedCount(link, "screen_open"), 2)
        XCTAssertFalse(s.manualReopenRequired)
    }

    /// 応答待ちを失敗で解く（印なし）: .failed。手動で開く印が立つ。2回目は .notOpening
    func testOpenFailedWithoutDiscardNeedsManualReopen() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        XCTAssertEqual(s.openFailed(source: "A", generation: 1), .failed)
        XCTAssertFalse(s.isOpening(source: "A"))
        XCTAssertTrue(s.manualReopenRequired)
        XCTAssertEqual(s.openFailed(source: "A", generation: 1), .notOpening)
        s.setVisible(false)
        s.setVisible(true)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1, "自動では開き直さない")
        _ = rig
    }

    /// 応答を待つ間に PC を替えた（捨てる印つき）→ 失敗の応答は .discarded。新しく開く要求が1つ出る
    func testDiscardedOpenFailureReopensOnce() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        let linkA = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        s.select(source: "B")
        s.select(source: "A")
        XCTAssertEqual(s.openFailed(source: "A", generation: 1), .discarded)
        XCTAssertEqual(acceptedCount(linkA, "screen_open"), 2, "開き直しの要求が1つ（最初の1つと合わせて2つ）")
        XCTAssertFalse(s.manualReopenRequired)
    }

    /// PC の選び替えの後、前に取った送り先は無効。戻ってきても、番号が進んでいれば無効のまま
    func testTargetInvalidAfterSwitchingPC() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        let linkA = rig.links.made[0]
        try await openScreen(rig, s, linkA)
        let t = try XCTUnwrap(s.currentTarget())
        XCTAssertTrue(s.isCurrent(t))
        s.select(source: "B")
        XCTAssertFalse(s.isCurrent(t))
        XCTAssertEqual(s.input(Data("x".utf8), target: t), .failed)
        XCTAssertEqual(acceptedCount(linkA, "screen_input"), 0)
    }

    /// 送り先の番号が進むきっかけ（端末が別の実体に替わった）の後、前の送り先は無効
    func testTargetInvalidAfterTerminalReplaced() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let t = try XCTUnwrap(s.currentTarget())
        s.terminalReplaced()
        XCTAssertFalse(s.isCurrent(t))
        XCTAssertEqual(acceptedCount(link, "screen_close"), 1)
        XCTAssertNil(s.screenId)
        XCTAssertFalse(s.hasLastScreen)
    }

    // MARK: 入力

    /// 画面の番号があれば、入力は screen_input で送られ、.sent を返す
    func testInputSendsScreenInput() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        XCTAssertEqual(s.input(Data("ls".utf8)), .sent)
        XCTAssertEqual(acceptedInputs(link), [Data("ls".utf8)])
    }

    /// 画面が無い時の入力は .failed（判定が通っても、送り先が無い）
    func testInputFailedWithoutScreen() async throws {
        let (_, s) = try await fixture()
        XCTAssertEqual(s.input(Data("ls".utf8)), .failed)
    }

    /// 64 KB（65,536 バイト）で分ける。3バイトの文字 65,538 バイトは、1通目が 65,535 バイト（文字の切れ目）、2通目が 3 バイト
    func testInputSplitsAtUTF8Boundary() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let text = String(repeating: "あ", count: 65_538 / 3)
        let data = Data(text.utf8)
        XCTAssertEqual(data.count, 65_538)
        XCTAssertEqual(s.input(data), .sent)
        let parts = acceptedInputs(link)
        XCTAssertEqual(parts.map(\.count), [65_535, 3])
        XCTAssertEqual(parts[0] + parts[1], data)
        XCTAssertNotNil(String(data: parts[0], encoding: .utf8), "1通目も単独で正しい UTF-8")
    }

    /// 続きのバイト（0x80）だけの列は、文字の切れ目が無いので、そのまま 65,536 で切る
    func testInputSplitsContinuationOnlyAtLimit() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let data = Data(repeating: 0x80, count: 65_537)
        XCTAssertEqual(s.input(data), .sent)
        XCTAssertEqual(acceptedInputs(link).map(\.count), [65_536, 1])
    }

    /// 空の Data は、0 バイトの1通を送って .sent
    func testEmptyInputSendsOneEmptyMessage() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        XCTAssertEqual(s.input(Data()), .sent)
        XCTAssertEqual(acceptedInputs(link), [Data()])
    }

    // MARK: 合図（メニュー・ダイアログ）

    /// メニューの合図を受けると、menu が出る。進めている最中は、合図が来るまで入力を止める（.held）
    func testMenuSignalShowsMenuAndHoldsInput() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await deliver(rig, link, cmsg("screen_data", ["screen": .int(5), "data": .string(B64.stdEncode(signal(Self.menu3)))]))
        XCTAssertEqual(s.menu?.items.count, 3)
        XCTAssertEqual(s.input(Data("x".utf8)), .held)
        XCTAssertNotNil(s.nativeShownID)
    }

    /// 目当ての行へ、矢印を1つずつ送り、着いたら Enter を送る。合図が届くたびに次へ進む
    func testChooseMenuArrowsThenEnter() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await deliver(rig, link, cmsg("screen_data", ["screen": .int(5), "data": .string(B64.stdEncode(signal(Self.menu3)))]))
        let target = try XCTUnwrap(s.menu?.items[2])
        s.chooseMenu(item: target)
        XCTAssertEqual(acceptedInputs(link).last, Data("\u{1B}[B".utf8), "1つ目の矢印")
        XCTAssertTrue(s.progressing)
        XCTAssertNil(s.menu, "進めている最中は、メニューを出さない")
        try await deliver(rig, link, cmsg("screen_data", ["screen": .int(5), "data": .string(B64.stdEncode(signal(Self.menu3.replacingOccurrences(of: "\"sel\":0", with: "\"sel\":1"))))]))
        XCTAssertEqual(acceptedInputs(link).last, Data("\u{1B}[B".utf8), "2つ目の矢印")
        try await deliver(rig, link, cmsg("screen_data", ["screen": .int(5), "data": .string(B64.stdEncode(signal(Self.menu3.replacingOccurrences(of: "\"sel\":0", with: "\"sel\":2"))))]))
        XCTAssertEqual(acceptedInputs(link).last, Data([13]), "目当ての行で Enter")
        XCTAssertEqual(acceptedInputs(link).count, 3, "送ったのは矢印2つと Enter 1つ")
    }

    /// 進めている最中に3秒進まなければ、画面を閉じて開き直し、onProgressTimedOut を1回呼ぶ
    func testProgressTimesOutAndReopens() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await deliver(rig, link, cmsg("screen_data", ["screen": .int(5), "data": .string(B64.stdEncode(signal(Self.menu3)))]))
        var timeouts = 0
        s.onProgressTimedOut = { timeouts += 1 }
        let target = try XCTUnwrap(s.menu?.items[1])
        s.chooseMenu(item: target)
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: .seconds(3))
        try await rig.until { timeouts == 1 }
        XCTAssertEqual(acceptedCount(link, "screen_close"), 1)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 2)
        XCTAssertFalse(s.progressing)
        XCTAssertEqual(timeouts, 1)
    }

    /// 入力欄のあるダイアログ: 答えは Ctrl+U・文字（改行は空白1つ）・Enter の順で送る。制御文字は除く
    func testDialogAnswerWithInput() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await deliver(rig, link, cmsg("screen_data", ["screen": .int(5), "data": .string(B64.stdEncode(signal(Self.dialogInput)))]))
        XCTAssertNotNil(s.dialog)
        s.confirmDialog(text: "a\nb\u{1B}c")
        XCTAssertEqual(acceptedInputs(link).last, Data([0x15]) + Data("a bc".utf8) + Data([0x0D]))
        XCTAssertNil(s.dialog, "答えたら、シートが閉じる")
        XCTAssertTrue(s.progressing)
    }

    /// 入力欄の無いダイアログの決定は Enter だけ（Ctrl+U を送らない）
    func testDialogConfirmWithoutInputSendsEnterOnly() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await deliver(rig, link, cmsg("screen_data", ["screen": .int(5), "data": .string(B64.stdEncode(signal(Self.dialogNoInput)))]))
        s.confirmDialog(text: nil)
        XCTAssertEqual(acceptedInputs(link), [Data([0x0D])])
    }

    /// 取り消しは Esc を1回
    func testCancelDialogSendsEscOnce() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await deliver(rig, link, cmsg("screen_data", ["screen": .int(5), "data": .string(B64.stdEncode(signal(Self.dialogNoInput)))]))
        s.cancelDialog()
        s.cancelDialog()
        XCTAssertEqual(acceptedInputs(link), [Data([0x1B])])
    }

    /// メニューを閉じた（選ばずに）: Esc を1回送り、進めている最中になる
    func testDismissMenuSendsEsc() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await deliver(rig, link, cmsg("screen_data", ["screen": .int(5), "data": .string(B64.stdEncode(signal(Self.menu3)))]))
        s.dismissMenu()
        s.dismissMenu()
        XCTAssertEqual(acceptedInputs(link), [Data([0x1B])])
        XCTAssertTrue(s.progressing)
    }

    /// 空の合図（none）で、進めている最中が終わる（何も出さない）
    func testNoneSignalEndsProgressWithoutShowing() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await deliver(rig, link, cmsg("screen_data", ["screen": .int(5), "data": .string(B64.stdEncode(signal(Self.menu3)))]))
        s.dismissMenu()
        try await deliver(rig, link, cmsg("screen_data", ["screen": .int(5), "data": .string(B64.stdEncode(signal(#"{"kind":"none"}"#)))]))
        XCTAssertFalse(s.progressing)
        XCTAssertNil(s.menu)
        XCTAssertNil(s.dialog)
    }

    // MARK: ファイル

    /// 開く応答待ちの間に預かったファイルは、画面が開いた時に1通送る（1件まで。2件目は false）
    func testHeldFileSentAfterOpened() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        let t = try XCTUnwrap(s.currentTarget())
        XCTAssertTrue(s.sendFile(name: "one.txt", data: Data("1".utf8), target: t))
        XCTAssertEqual(s.fileProgress, .waitingOpen(name: "one.txt"))
        XCTAssertFalse(s.sendFile(name: "two.txt", data: Data("2".utf8), target: t), "預かるのは1件まで")
        try await deliver(rig, link, screenOpened(5))
        let files = link.accepted.filter { $0.string("type") == "screen_file" }
        XCTAssertEqual(files.map { $0.string("name") }, ["one.txt"])
        XCTAssertEqual(s.unconfirmedFiles, 1)
        XCTAssertEqual(s.fileProgress, .sending(name: "one.txt"))
    }

    /// 送る上限: 20 MB ちょうどは通り、1 バイト多いと false（何も送らない）
    func testFileSizeLimitIsExact() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let t = try XCTUnwrap(s.currentTarget())
        XCTAssertFalse(s.sendFile(name: "big", data: Data(count: Attachment.maxBytes + 1), target: t))
        XCTAssertEqual(acceptedCount(link, "screen_file"), 0)
        XCTAssertTrue(s.sendFile(name: "ok", data: Data(count: Attachment.maxBytes), target: t))
        XCTAssertEqual(acceptedCount(link, "screen_file"), 1)
    }

    /// 送った後に切れたら、保存の知らせを待っていた数は 0 に戻り、onFilesUnconfirmed は1回だけ
    func testUnconfirmedFilesNotifiedOnceOnTransportLost() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let t = try XCTUnwrap(s.currentTarget())
        var notes = 0
        s.onFilesUnconfirmed = { notes += 1 }
        XCTAssertTrue(s.sendFile(name: "a", data: Data("a".utf8), target: t))
        XCTAssertTrue(s.sendFile(name: "b", data: Data("b".utf8), target: t))
        XCTAssertEqual(s.unconfirmedFiles, 2)
        s.sweep(.transportLost(source: "A"))
        XCTAssertEqual(notes, 1)
        XCTAssertEqual(s.unconfirmedFiles, 0)
        s.sweep(.all)
        XCTAssertEqual(notes, 1, "0 のままの片付けでは、もう知らせない")
    }

    /// 保存の知らせ（screen_file_saved）で数が減り、onFileSaved を呼ぶ。保存の失敗（fileSaveFailed）は数を減らすが onFileSaved は呼ばない
    func testSavedAndSaveFailedAdjustCount() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let t = try XCTUnwrap(s.currentTarget())
        var saved: [String] = []
        s.onFileSaved = { saved.append($0) }
        XCTAssertTrue(s.sendFile(name: "a", data: Data("a".utf8), target: t))
        XCTAssertTrue(s.sendFile(name: "b", data: Data("b".utf8), target: t))
        XCTAssertNil(s.handle(message: cmsg("screen_file_saved", ["screen": .int(5), "path": .string("/tmp/a")]), source: "A", generation: 1))
        XCTAssertEqual(saved, ["/tmp/a"])
        XCTAssertEqual(s.unconfirmedFiles, 1)
        s.fileSaveFailed(source: "A")
        XCTAssertEqual(s.unconfirmedFiles, 0)
        XCTAssertEqual(saved, ["/tmp/a"], "保存の失敗では onFileSaved を呼ばない")
        XCTAssertNil(s.fileProgress)
    }

    /// 返事の対応が分からない（stale beat など）: 数は 0 になり、印が立つ。onFilesUnconfirmed は呼ばない。遅れた保存の知らせで数を減らさない
    func testUnclearReplyDoesNotCountLateSaves() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let t = try XCTUnwrap(s.currentTarget())
        var notes = 0
        s.onFilesUnconfirmed = { notes += 1 }
        XCTAssertTrue(s.sendFile(name: "a", data: Data("a".utf8), target: t))
        XCTAssertTrue(s.fileReplyUnclear(source: "A"))
        XCTAssertEqual(s.unconfirmedFiles, 0)
        XCTAssertTrue(s.fileRepliesUnclear)
        XCTAssertEqual(notes, 0)
        XCTAssertNil(s.handle(message: cmsg("screen_file_saved", ["screen": .int(5), "path": .string("/tmp/a")]), source: "A", generation: 1))
        XCTAssertEqual(s.unconfirmedFiles, 0)
        s.sweep(.transportLost(source: "A"))
        XCTAssertFalse(s.fileRepliesUnclear, "画面の番号が消えた時に印が下りる")
        XCTAssertEqual(notes, 0)
    }

    // MARK: 片付け・照合の細部

    /// ② の片付けは、今見ている PC なら onReset を1回呼び、画面の番号を消す。送り先は無効になる
    func testMachineSweepResetsOnceForCurrentPC() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        var resets = 0
        s.onReset = { resets += 1 }
        s.sweep(.machine(source: "B", reason: .operateExpired))
        XCTAssertEqual(resets, 0, "今見ていない PC では触らない")
        XCTAssertEqual(s.screenId, 5)
        s.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertEqual(resets, 1)
        XCTAssertNil(s.screenId)
        XCTAssertFalse(s.hasLastScreen)
    }

    /// 端末に出し切れない量が溜まったら、画面を閉じて端末を作り直し、利用者が押すまで開かない。その通の合図も見ない
    func testOutputOverflowClosesTheScreenUntilReopened() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        XCTAssertEqual(s.handle(message: screenOpened(5), source: "A", generation: 1), .opened)
        var overflowed = false, resets = 0
        s.outputOverflowed = { overflowed }
        s.onReset = { resets += 1; overflowed = false }
        XCTAssertNil(s.handle(message: screenData(5, Data("a".utf8)), source: "A", generation: 1))
        overflowed = true
        XCTAssertEqual(s.handle(message: screenData(5, Data("b".utf8) + signal(Self.menu3)), source: "A", generation: 1), .outputOverflow)
        XCTAssertNil(s.screenId)
        XCTAssertNil(s.menu)
        XCTAssertFalse(s.hasLastScreen)
        XCTAssertEqual(resets, 1)
        XCTAssertTrue(s.manualReopenRequired)
        XCTAssertEqual(acceptedCount(link, "screen_close"), 1)
        let opens = acceptedCount(link, "screen_open")
        XCTAssertNil(s.handle(message: screenData(5, Data("c".utf8)), source: "A", generation: 1), "閉じた画面の残りは流さない")
        s.reopen()
        XCTAssertEqual(acceptedCount(link, "screen_open"), opens + 1)
    }

    /// 1通で続けて通すのは 2 MB まで（本物の bridge は 40 KB ずつ）。超えたら、溢れた時と同じ
    func testOversizedScreenDataClosesTheScreen() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        var shown = 0
        s.onScreenBytes = { shown += $0.count }
        let most = Data(repeating: 0x61, count: 2 * 1024 * 1024)
        XCTAssertNil(s.handle(message: screenData(5, most), source: "A", generation: 1))
        XCTAssertEqual(shown, most.count)
        let long = String(repeating: "?", count: 2_796_208)   // 4 文字多い。base64 でもないので、復号してから見ると、壊れた通として捨ててしまう
        XCTAssertNil(s.handle(message: cmsg("screen_data", ["screen": .int(6), "data": .string(long)]), source: "A", generation: 1), "今の画面の物でなければ、見ない")
        XCTAssertEqual(s.screenId, 5)
        XCTAssertEqual(s.handle(message: screenData(5, most + [0x61]), source: "A", generation: 1), .outputOverflow)
        XCTAssertEqual(shown, most.count)
        XCTAssertNil(s.screenId)
        XCTAssertTrue(s.manualReopenRequired)
        // 長さだけで断る。開く前の分も同じ
        s.reopen()
        XCTAssertEqual(s.handle(message: screenOpened(6), source: "A", generation: 1), .opened)
        XCTAssertEqual(s.handle(message: cmsg("screen_data", ["screen": .int(6), "data": .string(long)]), source: "A", generation: 1), .outputOverflow)
        s.reopen()
        XCTAssertNil(s.handle(message: screenData(7, most), source: "A", generation: 1), "開く前は、合計で 2 MB まで取っておく")
        XCTAssertEqual(s.handle(message: cmsg("screen_data", ["screen": .int(7), "data": .string("????")]), source: "A", generation: 1), .openDataOverflow, "残りが無ければ、短い通も復号しない")
    }

    /// 作り直した端末は、大きさをその場で知らせることがある（待たせていた文字の大きさが入って、表示できる広さに戻った時）。その知らせで、もう1つ開かない
    func testSizeReportedWhileRebuildingDoesNotOpenAgain() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.onReset = { [unowned s] in
            s.setDisplayable(true)
            s.viewSize(cols: 40, rows: 20)
        }
        // 開く返事を待っている間に、狭くなった
        s.viewSize(cols: 80, rows: 24)
        s.setDisplayable(false)
        XCTAssertEqual(s.handle(message: screenOpened(5), source: "A", generation: 1), .opened)
        XCTAssertEqual(s.screenId, 5)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1)
        XCTAssertEqual(link.accepted.last?.string("type"), "screen_resize")
        XCTAssertEqual(link.accepted.last?.int("cols"), 40, "新しい大きさは、開いた画面へ送る")
        // 溢れて閉じる時
        s.setDisplayable(false)
        s.outputOverflowed = { true }
        XCTAssertEqual(s.handle(message: screenData(5, Data("a".utf8)), source: "A", generation: 1), .outputOverflow)
        XCTAssertNil(s.screenId)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1, "利用者が押すまで開かない")
        s.reopen()
        XCTAssertEqual(acceptedCount(link, "screen_open"), 2)
    }

    /// 作り直しの中で端末が PC に答える時は、新しい画面の許可に従う（前の画面の許可を使わない）
    func testReplyWhileRebuildingFollowsTheNewScreen() async throws {
        for allowed in [false, true] {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            func opened(_ n: Int64, _ allowed: Bool) -> JSONValue { cmsg("screen_opened", ["screen": .int(n), "terminal_reply": .bool(allowed)]) }
            s.viewSize(cols: 80, rows: 24)
            XCTAssertEqual(s.handle(message: opened(5, !allowed), source: "A", generation: 1), .opened)
            s.onReset = { [unowned s] in s.cellSizeChanged(width: 9, height: 18) }
            rig.clock.advance(by: .seconds(6))
            XCTAssertEqual(s.handle(message: screenClosed(5), source: "A", generation: 1), .closedReopening)
            XCTAssertEqual(s.handle(message: opened(6, allowed), source: "A", generation: 1), .opened)
            XCTAssertEqual(acceptedCount(link, "screen_reply"), allowed ? 1 : 0)
        }
    }

    /// 狭すぎて PC に大きさを知らせない間も、届いた画像は、今の端末の列数で判定する
    func testImageLimitsFollowTheTerminalWhileTooSmall() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        var shown = Data(), cols = 40
        s.terminalGrid = { (cols, 24, (8, 16)) }
        s.onScreenBytes = { shown += $0 }
        try await openScreen(rig, s, link)
        let wide = Data("\u{1B}_Ga=p,i=1,p=1,c=100,r=1;\u{1B}\\".utf8)
        try await deliver(rig, link, screenData(5, wide))
        XCTAssertEqual(shown, wide)
        cols = 20
        s.setDisplayable(false)
        try await deliver(rig, link, screenData(5, wide))
        XCTAssertEqual(shown, wide, "20 列の上限（80）を超えるので通らない")
    }

    /// 2 MB を超える先の届いた画面データは、開く要求を失敗にする（取っておいたデータは流さず、screen_opened には screen_close を返す）
    func testEarlyDataOverflowFailsOpenRequest() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        var shown = 0
        s.onScreenBytes = { shown += $0.count }
        let half = Data(count: 1024 * 1024)
        XCTAssertEqual(s.handle(message: screenData(5, half), source: "A", generation: 1), nil)
        let over = s.handle(message: screenData(5, Data(count: 1024 * 1024 + 1)), source: "A", generation: 1)
        XCTAssertEqual(over, .openDataOverflow)
        XCTAssertTrue(s.manualReopenRequired)
        XCTAssertTrue(s.isOpening(source: "A"), "応答は解かない（次の screen_open が重ならない）")
        XCTAssertNil(s.handle(message: screenOpened(5), source: "A", generation: 1))
        XCTAssertEqual(acceptedCount(link, "screen_close"), 1)
        XCTAssertEqual(shown, 0)
        XCTAssertNil(s.screenId)
    }

    /// 世代の違う通は捨てる（処理しない・返らない）
    func testMessageFromOtherGenerationIsIgnored() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        XCTAssertNil(s.handle(message: screenClosed(5), source: "A", generation: 99))
        XCTAssertEqual(s.screenId, 5)
    }

    /// 画面を開いた PC の応答を、ほかの PC の番号 1 で混同しない（A の番号 1 は B の端末へ流れない）
    func testSameNumberOnDifferentPCsIsNotMixed() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        let linkA = rig.links.made[0]
        try await openScreen(rig, s, linkA, n: 1)
        var shown = 0
        s.onScreenBytes = { shown += $0.count }
        s.select(source: "B")
        XCTAssertNil(s.handle(message: screenData(1, Data("x".utf8)), source: "A", generation: 1), "今見ていない PC の番号 1 は捨てる")
        XCTAssertEqual(shown, 0)
        XCTAssertNil(s.screenId)
    }
}
