import XCTest
import IkesuProtocol
import IkesuCore
import IkesuLink

/// ファイルの試験（偽の接続・偽の時計）: 開く応答待ちで預かる・1件まで・送る列に積めない・保存の知らせの数（unconfirmedFiles）・
/// 返事の対応が分からない印（fileRepliesUnclear）・fileProgress・預かった物を手放す所（onHeldFileDropped）。
@MainActor
final class ScreenFileTests: ScreenSessionTestCase {

    private func gen(_ rig: Rig, _ id: String) -> Int { rig.cm.sources[id]?.generation ?? -1 }
    private func files(_ link: FakeLink) -> [JSONValue] { link.accepted.filter { $0.string("type") == "screen_file" } }
    private func attempts(_ link: FakeLink, _ type: String) -> Int {
        link.calls.filter { c in
            if case .send(let j) = c { return j.string("type") == type }
            return false
        }.count
    }
    private func savedMessage(_ n: Int64, _ path: String) -> JSONValue {
        cmsg("screen_file_saved", ["screen": .int(n), "path": .string(path)])
    }

    // MARK: 預かる（開く応答待ち）

    /// 開く応答待ちの間の1件は、画面が開いた時に1通（名前つき）。2件目は false で預からない
    func testHeldFileSentOnceAfterOpenedWithName() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        let t = try XCTUnwrap(s.currentTarget())
        XCTAssertTrue(s.sendFile(name: "one.txt", data: Data("1".utf8), target: t))
        XCTAssertEqual(s.fileProgress, .waitingOpen(name: "one.txt"))
        XCTAssertFalse(s.sendFile(name: "two.txt", data: Data("2".utf8), target: t), "預かるのは1件まで")
        try await deliver(rig, link, screenOpened(5))
        XCTAssertEqual(files(link).map { $0.string("name") }, ["one.txt"])
        XCTAssertEqual(files(link).first?.int("screen"), 5)
        XCTAssertEqual(s.unconfirmedFiles, 1)
        XCTAssertEqual(s.fileProgress, .sending(name: "one.txt"))
    }

    /// 細部 23: 開いた直後は、大きさが先・預かったファイルが後
    func testResizeComesBeforeHeldFileOnOpened() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        let t = try XCTUnwrap(s.currentTarget())
        XCTAssertTrue(s.sendFile(name: "f", data: Data("f".utf8), target: t))
        s.viewSize(cols: 100, rows: 30)
        try await deliver(rig, link, screenOpened(5))
        let order = link.accepted.map { $0.string("type") }.filter { $0.hasPrefix("screen_") && $0 != "screen_open" }
        XCTAssertEqual(order, ["screen_resize", "screen_file"])
    }

    /// 開いた後に送る列に積めなかった: 1回試みて受け付けられず、数は 0、預かった物は手放す（1回）。画面は開いている
    func testHeldFileRefusedOnOpenedIsDroppedOnce() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        let t = try XCTUnwrap(s.currentTarget())
        XCTAssertTrue(s.sendFile(name: "f", data: Data("f".utf8), target: t))
        var dropped = 0
        s.onHeldFileDropped = { dropped += 1 }
        link.setAccepts(false)
        try await deliver(rig, link, screenOpened(5))
        XCTAssertEqual(attempts(link, "screen_file"), 1, "1回試みた")
        XCTAssertEqual(files(link).count, 0)
        XCTAssertEqual(s.unconfirmedFiles, 0)
        XCTAssertEqual(dropped, 1)
        XCTAssertNil(s.fileProgress)
        XCTAssertEqual(s.screenId, 5, "画面は開いている")
    }

    /// 細部 23 の続き・送る直前の判定: 応答の後の合図で、ダイアログ（メニュー）が出ていれば、ファイルは送らず手放す
    func testHeldFileIsNotSentWhenSignalArrivedBeforeOpened() async throws {
        for signalJSON in [Self.dialogInput, Self.menu3] {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            s.viewSize(cols: 80, rows: 24)
            let t = try XCTUnwrap(s.currentTarget())
            XCTAssertTrue(s.sendFile(name: "f", data: Data("f".utf8), target: t))
            var dropped = 0
            s.onHeldFileDropped = { dropped += 1 }
            try await deliver(rig, link, cmsg("screen_data", ["screen": .int(5), "data": .string(B64.stdEncode(signal(signalJSON)))]))
            try await deliver(rig, link, screenOpened(5))
            XCTAssertEqual(attempts(link, "screen_file"), 0, "送る直前の判定で、送らない")
            XCTAssertEqual(dropped, 1)
            XCTAssertNil(s.fileProgress)
            XCTAssertEqual(s.unconfirmedFiles, 0)
        }
    }

    /// 合図が無ければ、今までどおり1通（上の判定は合図があった時だけ）
    func testHeldFileSentWhenNoSignalArrivedBeforeOpened() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        let t = try XCTUnwrap(s.currentTarget())
        XCTAssertTrue(s.sendFile(name: "f", data: Data("f".utf8), target: t))
        try await deliver(rig, link, cmsg("screen_data", ["screen": .int(5), "data": .string(B64.stdEncode(Data("plain".utf8)))]))
        try await deliver(rig, link, screenOpened(5))
        XCTAssertEqual(files(link).count, 1)
    }

    /// 預けた後に、送り先の番号が進むきっかけ・手放すきっかけで、預かった物は手放し（1回）、fileProgress は nil
    func testHeldFileDroppedAndProgressClearedByEachReason() async throws {
        func check(_ name: String, _ act: (Rig, ScreenSession) throws -> Void) async throws {
            let (rig, s) = try await fixture()
            s.viewSize(cols: 80, rows: 24)
            let t = try XCTUnwrap(s.currentTarget())
            XCTAssertTrue(s.sendFile(name: "f", data: Data("f".utf8), target: t), name)
            var dropped = 0
            s.onHeldFileDropped = { dropped += 1 }
            try act(rig, s)
            XCTAssertEqual(dropped, 1, name)
            XCTAssertNil(s.fileProgress, name)
        }
        try await check("openFailed（.failed）") { rig, s in
            XCTAssertEqual(s.openFailed(source: "A", generation: gen(rig, "A")), .failed)
        }
        try await check("印なしで先に閉じた番号と同じ screen_opened") { rig, s in
            XCTAssertNil(s.handle(message: screenClosed(5), source: "A", generation: gen(rig, "A")))
            XCTAssertEqual(s.handle(message: screenOpened(5), source: "A", generation: gen(rig, "A")), .closedNeedsManualReopen)
        }
        try await check("表示できない大きさ（E24）") { _, s in s.setDisplayable(false) }
        try await check("端末の付け替え") { _, s in s.terminalReplaced() }
    }

    /// 手放すのは、送り先が変わる前（select の中で、見ている PC を替える前に onHeldFileDropped）
    func testHeldFileDroppedBeforeSourceChanges() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        s.viewSize(cols: 80, rows: 24)
        let t = try XCTUnwrap(s.currentTarget())
        XCTAssertTrue(s.sendFile(name: "f", data: Data("f".utf8), target: t))
        traceCallbacks(rig, s)
        s.select(source: "B")
        XCTAssertEqual(callbacks(rig), ["S:heldDropped(A)", "S:reset(B)"], "手放す時は、まだ見ている PC は A")
    }

    /// 選び替えた先の PC が開く応答待ちの間は、預かれる（送り先は新しい PC の物）
    func testFileHeldWhileNewlySelectedPCIsOpening() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        s.viewSize(cols: 80, rows: 24)
        s.select(source: "B")
        let t = try XCTUnwrap(s.currentTarget())
        XCTAssertTrue(s.sendFile(name: "f", data: Data("f".utf8), target: t), "B は開く応答待ち（預かれる）")
        XCTAssertEqual(s.fileProgress, .waitingOpen(name: "f"))
    }

    /// 預かったファイルが、表示できない間に手放される（戻っても出ない）。ほかの PC の片付けでは手放さない
    func testHeldFileSurvivesOtherPCSweepsButNotCurrentOnes() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        let t = try XCTUnwrap(s.currentTarget())
        XCTAssertTrue(s.sendFile(name: "f", data: Data("f".utf8), target: t))
        s.sweep(.machine(source: "B", reason: .operateExpired))
        s.sweep(.transportLost(source: "B"))
        XCTAssertEqual(s.openFailed(source: "B", generation: gen(rig, "B")), .notOpening)
        XCTAssertEqual(s.fileProgress, .waitingOpen(name: "f"), "今見ていない PC の片付けでは、預かった物は残る")
        try await deliver(rig, link, screenOpened(5))
        XCTAssertEqual(files(link).count, 1)
    }

    /// 今見ている PC の ① ②・③ と、失敗の応答（.failed）で手放す。今見ていない PC の失敗（.discarded）では手放さない
    func testHeldFileDroppedByCurrentSweepsOnly() async throws {
        func held(_ rig: Rig, _ s: ScreenSession) throws {
            s.viewSize(cols: 80, rows: 24)
            let t = try XCTUnwrap(s.currentTarget())
            XCTAssertTrue(s.sendFile(name: "f", data: Data("f".utf8), target: t))
        }
        let (rig1, s1) = try await fixture(["A", "B"])
        try held(rig1, s1)
        s1.sweep(.transportLost(source: "A"))
        XCTAssertNil(s1.fileProgress, "① で手放す")

        let (rig2, s2) = try await fixture(["A", "B"])
        try held(rig2, s2)
        s2.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertNil(s2.fileProgress, "② で手放す")

        let (rig3, s3) = try await fixture(["A", "B"])
        try held(rig3, s3)
        s3.sweep(.all)
        XCTAssertNil(s3.fileProgress, "③ で手放す")

        // 失敗で捨てる印（discarded）: A → B → A の後に取った物は、次の画面へ
        let (rig4, s4) = try await fixture(["A", "B"])
        let link4 = rig4.links.made[0]
        s4.viewSize(cols: 80, rows: 24)
        s4.select(source: "B")
        s4.select(source: "A")
        let t = try XCTUnwrap(s4.currentTarget())
        XCTAssertTrue(s4.sendFile(name: "f", data: Data("f".utf8), target: t))
        XCTAssertEqual(s4.openFailed(source: "A", generation: gen(rig4, "A")), .discarded)
        XCTAssertNotNil(s4.fileProgress, "捨てる印の応答では、預かった物を手放さない")
        try await deliver(rig4, link4, screenOpened(5))
        XCTAssertEqual(files(link4).count, 1)
    }

    /// 2件目の false の後も、先に預けた1件の名前が出る（2件目は預からない・手放すも無い）
    func testSecondFileRefusedKeepsFirstName() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        let t = try XCTUnwrap(s.currentTarget())
        XCTAssertTrue(s.sendFile(name: "first", data: Data("1".utf8), target: t))
        var dropped = 0
        s.onHeldFileDropped = { dropped += 1 }
        XCTAssertFalse(s.sendFile(name: "second", data: Data("2".utf8), target: t))
        XCTAssertEqual(dropped, 0)
        XCTAssertEqual(s.fileProgress, .waitingOpen(name: "first"))
        try await deliver(rig, link, screenOpened(5))
        XCTAssertEqual(files(link).map { $0.string("name") }, ["first"])
    }

    // MARK: 大きさの上限（20 MB ちょうどは通り、1バイト多いと false）

    // MARK: 保存の知らせの数（unconfirmedFiles）

    /// (ア) 積めなかった（send が false）→ sendFile は false、数は 0、片付けても onFilesUnconfirmed は呼ばれない
    func testRefusedFileIsNotCountedAndSweepDoesNotNotify() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let t = try XCTUnwrap(s.currentTarget())
        var notes = 0
        s.onFilesUnconfirmed = { notes += 1 }
        link.setAccepts(false)
        XCTAssertFalse(s.sendFile(name: "f", data: Data("f".utf8), target: t))
        XCTAssertEqual(s.unconfirmedFiles, 0)
        s.sweep(.transportLost(source: "A"))
        XCTAssertEqual(notes, 0)
    }

    /// (イ) 積めた後に切れた（今の PC の ①）→ onFilesUnconfirmed は1回、数は 0。2つ送って切れても1回
    func testSentFilesThenTransportLostNotifiesOnce() async throws {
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

    /// (ウ) 保存の知らせの後に切れた → 呼ばれず、onFileSaved は1回
    func testSavedThenTransportLostDoesNotNotify() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let t = try XCTUnwrap(s.currentTarget())
        var notes = 0
        var saved: [String] = []
        s.onFilesUnconfirmed = { notes += 1 }
        s.onFileSaved = { saved.append($0) }
        XCTAssertTrue(s.sendFile(name: "a", data: Data("a".utf8), target: t))
        XCTAssertNil(s.handle(message: savedMessage(5, "/tmp/a"), source: "A", generation: gen(rig, "A")))
        XCTAssertEqual(saved, ["/tmp/a"])
        s.sweep(.transportLost(source: "A"))
        XCTAssertEqual(notes, 0)
        XCTAssertEqual(saved.count, 1)
    }

    /// (ウ) の続き: screen_closed・別の PC への select・sweep(.all) で、それぞれ1回
    func testUnconfirmedNotifiedOnceByClosedSelectAndAll() async throws {
        // screen_closed（5秒以内 = 手動の印）
        let (rig1, s1) = try await fixture(["A", "B"])
        try await openScreen(rig1, s1, rig1.links.made[0])
        var notes1 = 0
        s1.onFilesUnconfirmed = { notes1 += 1 }
        XCTAssertTrue(s1.sendFile(name: "a", data: Data("a".utf8), target: try XCTUnwrap(s1.currentTarget())))
        XCTAssertNotNil(s1.handle(message: screenClosed(5), source: "A", generation: gen(rig1, "A")))
        XCTAssertEqual(notes1, 1)
        XCTAssertEqual(s1.unconfirmedFiles, 0)

        // 別の PC への select
        let (rig2, s2) = try await fixture(["A", "B"])
        try await openScreen(rig2, s2, rig2.links.made[0])
        var notes2 = 0
        s2.onFilesUnconfirmed = { notes2 += 1 }
        XCTAssertTrue(s2.sendFile(name: "a", data: Data("a".utf8), target: try XCTUnwrap(s2.currentTarget())))
        s2.select(source: "B")
        XCTAssertEqual(notes2, 1)
        XCTAssertEqual(s2.unconfirmedFiles, 0)

        // sweep(.all)
        let (rig3, s3) = try await fixture()
        try await openScreen(rig3, s3, rig3.links.made[0])
        var notes3 = 0
        s3.onFilesUnconfirmed = { notes3 += 1 }
        XCTAssertTrue(s3.sendFile(name: "a", data: Data("a".utf8), target: try XCTUnwrap(s3.currentTarget())))
        s3.sweep(.all)
        XCTAssertEqual(notes3, 1)
        XCTAssertEqual(s3.unconfirmedFiles, 0)
    }

    /// 今見ていない PC の片付けでは、数も知らせも変えない
    func testOtherPCSweepLeavesCountAlone() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        try await openScreen(rig, s, rig.links.made[0])
        var notes = 0
        s.onFilesUnconfirmed = { notes += 1 }
        XCTAssertTrue(s.sendFile(name: "a", data: Data("a".utf8), target: try XCTUnwrap(s.currentTarget())))
        s.sweep(.machine(source: "B", reason: .operateExpired))
        s.sweep(.transportLost(source: "B"))
        XCTAssertEqual(s.unconfirmedFiles, 1)
        XCTAssertEqual(notes, 0)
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
        XCTAssertNil(s.handle(message: savedMessage(5, "/tmp/a"), source: "A", generation: gen(rig, "A")))
        XCTAssertEqual(saved, ["/tmp/a"])
        XCTAssertEqual(s.unconfirmedFiles, 1)
        s.fileSaveFailed(source: "A")
        XCTAssertEqual(s.unconfirmedFiles, 0)
        XCTAssertEqual(saved, ["/tmp/a"], "保存の失敗では onFileSaved を呼ばない")
        XCTAssertNil(s.fileProgress)
    }

    /// 数は 0 より下がらない。0 のまま、保存の知らせ・失敗は何も変えない（別の PC の失敗も）
    func testCountNeverGoesBelowZero() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        try await openScreen(rig, s, rig.links.made[0])
        s.fileSaveFailed(source: "A")
        XCTAssertNil(s.handle(message: savedMessage(5, "/tmp/x"), source: "A", generation: gen(rig, "A")))
        XCTAssertEqual(s.unconfirmedFiles, 0)
        XCTAssertNil(s.fileProgress)
        s.fileSaveFailed(source: "B")
        XCTAssertEqual(s.unconfirmedFiles, 0)
    }

    // MARK: 返事の対応が分からない（fileReplyUnclear・fileRepliesUnclear）

    /// 2つ送って呼ぶ → true、数 0、印が立つ。onFilesUnconfirmed は呼ばない。別の PC では false で何も変わらない
    func testUnclearReplyResetsCountAndSetsFlagWithoutNotify() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        try await openScreen(rig, s, rig.links.made[0])
        let t = try XCTUnwrap(s.currentTarget())
        var notes = 0
        s.onFilesUnconfirmed = { notes += 1 }
        XCTAssertTrue(s.sendFile(name: "a", data: Data("a".utf8), target: t))
        XCTAssertTrue(s.sendFile(name: "b", data: Data("b".utf8), target: t))
        XCTAssertFalse(s.fileReplyUnclear(source: "B"), "別の PC では何も変えない")
        XCTAssertEqual(s.unconfirmedFiles, 2)
        XCTAssertTrue(s.fileReplyUnclear(source: "A"))
        XCTAssertEqual(s.unconfirmedFiles, 0)
        XCTAssertTrue(s.fileRepliesUnclear)
        XCTAssertNil(s.fileProgress)
        XCTAssertEqual(notes, 0)
    }

    /// 数が 0 の時は false（印も立たない）
    func testUnclearReplyWithZeroCountIsFalse() async throws {
        let (rig, s) = try await fixture()
        try await openScreen(rig, s, rig.links.made[0])
        XCTAssertFalse(s.fileReplyUnclear(source: "A"))
        XCTAssertFalse(s.fileRepliesUnclear)
    }

    /// 5手（攻める役 12回目の 7）: 送る → 印 → 送る（数 1）→ 遅れた保存の知らせ → 数は 1 のまま、onFileSaved は1回、fileProgress は nil → 切れる → onFilesUnconfirmed は1回、印が下りる
    func testFiveStepsUnclearThenLateSaveThenTransportLost() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let t = try XCTUnwrap(s.currentTarget())
        var notes = 0
        var saved: [String] = []
        s.onFilesUnconfirmed = { notes += 1 }
        s.onFileSaved = { saved.append($0) }
        XCTAssertTrue(s.sendFile(name: "F1", data: Data("1".utf8), target: t))
        XCTAssertTrue(s.fileReplyUnclear(source: "A"))
        XCTAssertTrue(s.sendFile(name: "F2", data: Data("2".utf8), target: t))
        XCTAssertEqual(s.unconfirmedFiles, 1)
        XCTAssertEqual(s.fileProgress, .sending(name: "F2"), "印の間も、送った物は .sending")
        XCTAssertNil(s.handle(message: savedMessage(5, "/tmp/f1"), source: "A", generation: gen(rig, "A")))
        XCTAssertEqual(s.unconfirmedFiles, 1, "印の間は、保存の知らせで数を減らさない")
        XCTAssertEqual(saved, ["/tmp/f1"])
        XCTAssertNil(s.fileProgress)
        s.sweep(.transportLost(source: "A"))
        XCTAssertEqual(notes, 1)
        XCTAssertEqual(s.unconfirmedFiles, 0)
        XCTAssertFalse(s.fileRepliesUnclear, "画面の番号が消える時に印が下りる")
        XCTAssertEqual(files(link).count, 2)
    }

    /// 5手の4手目を保存の失敗に替える → 数は 1 のまま、onFileSaved は0回、片付けで1回
    func testFiveStepsWithFailureInsteadOfSave() async throws {
        let (rig, s) = try await fixture()
        try await openScreen(rig, s, rig.links.made[0])
        let t = try XCTUnwrap(s.currentTarget())
        var notes = 0
        var saved: [String] = []
        s.onFilesUnconfirmed = { notes += 1 }
        s.onFileSaved = { saved.append($0) }
        XCTAssertTrue(s.sendFile(name: "F1", data: Data("1".utf8), target: t))
        XCTAssertTrue(s.fileReplyUnclear(source: "A"))
        XCTAssertTrue(s.sendFile(name: "F2", data: Data("2".utf8), target: t))
        s.fileSaveFailed(source: "A")
        XCTAssertEqual(s.unconfirmedFiles, 1)
        XCTAssertEqual(saved, [])
        s.sweep(.transportLost(source: "A"))
        XCTAssertEqual(notes, 1)
        XCTAssertEqual(saved, [])
    }

    /// 印の後に何も送らずに片付く → 0回。印の間にもう一度 fileReplyUnclear → 数 0 のまま（印は立ったまま）
    func testUnclearThenSweepWithNothingPendingNotifiesNothing() async throws {
        let (rig, s) = try await fixture()
        try await openScreen(rig, s, rig.links.made[0])
        let t = try XCTUnwrap(s.currentTarget())
        var notes = 0
        s.onFilesUnconfirmed = { notes += 1 }
        XCTAssertTrue(s.sendFile(name: "F1", data: Data("1".utf8), target: t))
        XCTAssertTrue(s.fileReplyUnclear(source: "A"))
        XCTAssertTrue(s.fileRepliesUnclear)
        XCTAssertFalse(s.fileReplyUnclear(source: "A"), "数が 0 のままの2回目は false")
        XCTAssertTrue(s.fileRepliesUnclear)
        s.sweep(.transportLost(source: "A"))
        XCTAssertEqual(notes, 0)
        XCTAssertFalse(s.fileRepliesUnclear)
    }

    /// 片付いて開き直した画面では、保存の知らせで数が減る（印は下りている）
    func testAfterUnclearAndReopenSavesCountAgain() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let t = try XCTUnwrap(s.currentTarget())
        XCTAssertTrue(s.sendFile(name: "F1", data: Data("1".utf8), target: t))
        XCTAssertTrue(s.fileReplyUnclear(source: "A"))
        s.sweep(.transportLost(source: "A"))
        s.reopen()
        try await deliver(rig, link, screenOpened(6))
        let t2 = try XCTUnwrap(s.currentTarget())
        XCTAssertTrue(s.sendFile(name: "F2", data: Data("2".utf8), target: t2))
        XCTAssertEqual(s.unconfirmedFiles, 1)
        XCTAssertNil(s.handle(message: savedMessage(6, "/tmp/f2"), source: "A", generation: gen(rig, "A")))
        XCTAssertEqual(s.unconfirmedFiles, 0)
        XCTAssertNil(s.fileProgress)
    }

    // MARK: fileProgress の移り変わり

    /// waitingOpen → sending → nil（保存の知らせ）。数が 0 の時の fileSaveFailed は 0 のまま。別の PC の失敗は変えない
    func testFileProgressTransitions() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        let link = rig.links.made[0]
        s.viewSize(cols: 80, rows: 24)
        let t = try XCTUnwrap(s.currentTarget())
        XCTAssertTrue(s.sendFile(name: "f", data: Data("f".utf8), target: t))
        XCTAssertEqual(s.fileProgress, .waitingOpen(name: "f"))
        s.fileSaveFailed(source: "A")
        XCTAssertEqual(s.fileProgress, .waitingOpen(name: "f"), "画面が無いので、保存の失敗は数えない")
        try await deliver(rig, link, screenOpened(5))
        XCTAssertEqual(s.fileProgress, .sending(name: "f"))
        s.fileSaveFailed(source: "B")
        XCTAssertEqual(s.fileProgress, .sending(name: "f"), "別の PC の失敗では変わらない")
        s.fileSaveFailed(source: "A")
        XCTAssertNil(s.fileProgress)
        XCTAssertEqual(s.unconfirmedFiles, 0)
        s.fileSaveFailed(source: "A")
        XCTAssertEqual(s.unconfirmedFiles, 0, "0 のときに呼んでも 0 のまま")
    }

    /// 開く応答待ちで預かった → 合図で送らない（上の試験）・送れない（上の試験）。ここでは、送った後で、送った物が無い時の .sending を見ない
    func testFileProgressClearedWhenSweptAfterSending() async throws {
        let (rig, s) = try await fixture()
        try await openScreen(rig, s, rig.links.made[0])
        let t = try XCTUnwrap(s.currentTarget())
        XCTAssertTrue(s.sendFile(name: "f", data: Data("f".utf8), target: t))
        XCTAssertEqual(s.fileProgress, .sending(name: "f"))
        s.sweep(.transportLost(source: "A"))
        XCTAssertNil(s.fileProgress)
    }

    /// 保存の知らせは、今の画面の番号と同じ時だけ数える（同じ PC でも、別の番号の知らせは数えず、帯も出ない）
    func testSavedForOtherNumberOfSameSourceIsIgnored() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)   // 番号 5
        let t = try XCTUnwrap(s.currentTarget())
        var saved: [String] = []
        s.onFileSaved = { saved.append($0) }
        XCTAssertTrue(s.sendFile(name: "a", data: Data("a".utf8), target: t))
        XCTAssertNil(s.handle(message: savedMessage(6, "/tmp/x"), source: "A", generation: gen(rig, "A")))
        XCTAssertEqual(saved, [])
        XCTAssertEqual(s.unconfirmedFiles, 1)
        XCTAssertNil(s.handle(message: savedMessage(5, "/tmp/a"), source: "A", generation: gen(rig, "A")))
        XCTAssertEqual(saved, ["/tmp/a"])
        XCTAssertEqual(s.unconfirmedFiles, 0)
    }
}
