import XCTest
import ImageIO
import UniformTypeIdentifiers
import IkesuProtocol
import IkesuCore
import IkesuLink
@testable import IkesuFeatures

// 判断待ちのパネルと詳細のモデルの試験。偽の接続から流し、AppModel・AnswerTracker・ConnectionManager・MediaFetcher は本物を使う。

/// 判断待ちの1件（一覧の payload の1項目）。allow_text は既定で true（コメント・添付の試験のため）
private func decision(_ id: String, options: [String] = ["o1", "o2", "o3"], multi: Bool = false, allowText: Bool = true,
                      media: [JSONValue] = [], extra: [String: JSONValue] = [:]) -> JSONValue {
    var o: [String: JSONValue] = [
        "id": .string(id), "title": .string("題 \(id)"), "notify": .bool(true),
        "options": .array(options.map { .object(["id": .string($0), "label": .string("L\($0)")]) }),
        "allow_text": .bool(allowText), "multi_select": .bool(multi), "media_items": .array(media),
        "location": .string("場所 \(id)"), "kind": .string("agent_prompt"),
    ]
    o.merge(extra) { $1 }
    return .object(o)
}

private func snapshot(_ items: [JSONValue]) -> JSONValue { jmsg("snapshot", ["decisions": .array(items)]) }

private func mediaItem(_ key: String, name: String = "a.png", kind: String = "image") -> JSONValue {
    .object(["key": .string(key), "name": .string(name), "kind": .string(kind)])
}

/// 送られた answer（種類 answer）の通。送った順
@MainActor private func answers(_ link: FakeLink) -> [JSONValue] { link.sent.filter { $0.string("type") == "answer" } }
/// 覆いを外す（前面にいて、収録していない）。覆いの裏の知らせを試すとき以外は、見える状態で始める（CoordinatorTests も使う）
@MainActor func uncovered(_ app: AppModel) async {
    app.lifecycle.sceneAttached(capture: .inactive)
    await app.lifecycle.phaseChanged(.active)
}
@MainActor private func count(_ link: FakeLink, _ type: String) -> Int { link.sent.filter { $0.string("type") == type }.count }
@MainActor private func lastSequence(_ link: FakeLink) -> String { answers(link).last?.string("sequence") ?? "" }

/// PC A（操作できる）に判断待ちを入れ、パネルを作る。decisions の id は、A~<id> になる
@MainActor private func panelFixture(_ items: [JSONValue], pc: String = "A") async throws -> (AppModel, World, FakeLink, DecisionsPanelModel) {
    let (app, w) = startedApp()
    let link = try await addOperable(app, w, machineOf(pc))
    link.emit(.message(snapshot(items)))
    try await waitLine(#line) { app.store.items.count == items.count }
    let panel = DecisionsPanelModel(app: app)
    return (app, w, link, panel)
}

/// 観察用の「詳細を離れた」の受け手（DetailObserving。VoiceModel の代わり）
@MainActor private final class DetailSpy: DetailObserving {
    var left: [String] = []
    var closed: [String] = []
    func detailLeft(decisionId: String) { left.append(decisionId) }
    func commentClosed(decisionId: String) { closed.append(decisionId) }
}

/// パネルが開いた時に、一覧を差し替える観察者（ベルの試験用）
@MainActor private final class ShowReplacesList: DecisionsObserving {
    var onShow: (() -> Void)?
    func decisionsOrAnswersChanged(result: AnswerEvent?) {}
    func panelShownChanged(_ shown: Bool) { if shown { onShow?() } }
}

/// 条件を待つ（AppModelTests の waitFor と同じ。失敗した行を報告する）
@MainActor private func waitLine(_ line: Int, _ cond: () -> Bool) async throws {
    do { try await waitFor(cond) } catch {
        XCTFail("待ちが成り立たない（この試験の行 \(line)）")
        throw error
    }
}

/// 押し止める読み込み（写真・カメラの読み込みの代わり）。release で、返す中身を決めて返す
@MainActor private final class HeldLoad {
    private(set) var started = 0
    private var waiter: CheckedContinuation<Data?, Never>?
    private var pending: Data??
    func load() async -> Data? {
        started += 1
        if let value = pending { pending = nil; return value }
        return await withCheckedContinuation { waiter = $0 }
    }
    /// 読み込みが呼ばれているか（呼ばれていれば、続けて release できる）
    var isWaiting: Bool { waiter != nil }
    func release(_ data: Data?) {
        if let w = waiter { waiter = nil; w.resume(returning: data) } else { pending = .some(data) }
    }
}

/// 小さい PNG（ImageIO で作る。描き直さない試験の材料）
private func pngData(_ seed: Int = 0) -> Data {   // seed で色を変える（同じ大きさでも中身が違う PNG）
    let width = 2, height = 2
    let space = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(CGColor(red: 1, green: CGFloat(seed) / 10, blue: 0, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = ctx.makeImage()!
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    precondition(CGImageDestinationFinalize(dest))
    return out as Data
}

/// REF/fixtures/heic-opaque-o6.b64 の中身（不透明の小さい HEIC。試験のファイルに持つ）
private let heicOpaqueBase64 = "AAAAJGZ0eXBoZWljAAAAAG1pZjFNaVBybWlhZk1pSEJoZWljAAABw21ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAHBpY3QAAAAAAAAAAAAAAAAAAAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAAADnBpdG0AAAAAAAEAAAA4aWluZgAAAAAAAgAAABVpbmZlAgAAAAABAABodmMxAAAAABVpbmZlAgAAAQACAABFeGlmAAAAABppcmVmAAAAAAAAAA5jZHNjAAIAAQABAAAA5mlwcnAAAADFaXBjbwAAABNjb2xybmNseAACAAIABoAAAAAMY2xsaQDLAEAAAAAUaXNwZQAAAAAAAAAIAAAABAAAAAlpcm90AwAAABBwaXhpAAAAAAMICAgAAABxaHZjQwEDcAAAALAAAAAAAB7wAPz9+PgAAAsDoAABABdAAQwB//8DcAAAAwCwAAADAAADAB5wJKEAAQAjQgEBA3AAAAMAsAAAAwAAAwAeoBQgQcCbD+Ie5FlU3AgIGAKiAAEACUQBwGFyyERTZAAAABlpcG1hAAAAAAAAAAEAAQaBAgMFhoQAAAAsaWxvYwAAAABEAAACAAEAAAABAAACGwAAAHYAAgAAAAEAAAH3AAAAJAAAAAFtZGF0AAAAAAAAAKoAAAAGRXhpZgAATU0AKgAAAAgAAQESAAMAAAABAAYAAAAAAAAAAAByKAGvo1caYVOqOWwJgZJjGzcuqZ8aito9arvvwxgn5//rG5dJLKTt0+7Vv2EoB162Kj1ZFT3/3kAqD5hV1cwr3tCtd9hswyxiWXYhoo112Fpb/e/DV0acozrfKrYvv8hzbH+bOkf9nvwXcY5ON+7aP1+M"

private func heicOpaque() -> Data { Data(base64Encoded: heicOpaqueBase64)! }

/// 名前付きの詳細（一覧から開いた）
@MainActor private func openDetail(_ panel: DecisionsPanelModel, _ id: String) throws -> DecisionDetailModel {
    panel.open(id: id)
    return try XCTUnwrap(panel.detail)
}

/// 「回答する」を押す（U0 の c）。送る中身が無い下書きは PC へ送る前に止まるので、空の時だけ選択肢 o1 を入れる（中身のある下書きは変えない）。空のまま押す試験は、d.answer(voiceBusy: false) を直に呼ぶ
@MainActor private func answerWithDefault(_ d: DecisionDetailModel) {
    if d.draft.isBlank { d.draft = Draft(options: ["o1"]) }
    d.answer(voiceBusy: false)
}

@MainActor final class DecisionsPanelModelTests: XCTestCase {
    // MARK: 一覧（rows・count・未接続の一覧）

    @MainActor func testRowsHeadingIsNumberedAndUsesRawTitleAndBody() async throws {
        let (app, w, _, panel) = try await panelFixture([
            decision("d1", extra: ["raw_title": .string("生の題"), "raw_body": .string("本文の1行目\n2行目")]),
            decision("d2"),
        ])
        _ = w
        let rows = panel.rows
        XCTAssertEqual(rows.map(\.id), ["A~d1", "A~d2"])
        XCTAssertEqual(rows[0].heading, "1. " + DecisionPresentation.decisionHeading(title: "生の題", body: "本文の1行目\n2行目", kind: "agent_prompt"))
        XCTAssertEqual(rows[1].heading, "2. " + DecisionPresentation.decisionHeading(title: "", body: "", kind: "agent_prompt"))
        XCTAssertEqual(rows[0].place, "PC A｜場所 d1", "DecisionStore が、PC 名を前に付けた場所")
        XCTAssertEqual(panel.count, 2)
        _ = app
    }

    @MainActor func testRowQuestionLabelIsKeptAndBlankOrLockedIsNil() async throws {
        let (app, _, link, panel) = try await panelFixture([
            decision("q1", extra: ["question_label": .string("補足の文")]),
            decision("q2", extra: ["question_label": .string(" \u{3000}\n\t ")]),
            decision("q3", extra: ["question_label": .string("鍵の行の補足")]),
        ])
        var rows = panel.rows
        XCTAssertEqual(rows[0].questionLabel, "補足の文")
        XCTAssertNil(rows[1].questionLabel, "空白だけ（全角の空白を含む）は nil")
        XCTAssertEqual(rows[2].questionLabel, "鍵の行の補足")
        // 鍵がかかると、見出しだけになり、補足は nil
        app.connections.lock(source: "A", reason: .operateExpired)
        try await waitLine(#line) { app.store.items.allSatisfy(\.headingOnly) }
        rows = panel.rows
        XCTAssertTrue(rows.allSatisfy(\.locked))
        XCTAssertTrue(rows.allSatisfy { $0.questionLabel == nil }, "鍵のかかった行の補足は nil")
        _ = link
    }

    @MainActor func testRowLockedIsTheSameAsConnectionsIsLocked() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("x1")])
        XCTAssertEqual(panel.rows.map(\.locked), app.store.items.map { app.connections.isLocked($0) })
        XCTAssertEqual(panel.rows.map(\.locked), [false], "操作できて本文がある行は、鍵がかかっていない")
    }

    /// 0件の文は、つながりの状態で4通りに分かれる（0台は今の文）。「つながっていない」は disconnectedNote と同じ判定
    @MainActor func testEmptyNoteWithNoMachinesIsTheOldSentence() async throws {
        let (app, _) = startedApp()
        let panel = DecisionsPanelModel(app: app)
        XCTAssertEqual(panel.emptyNote, "判断待ちはありません")
    }

    @MainActor func testEmptyNoteWhenEveryMachineIsConnected() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        let panel = DecisionsPanelModel(app: app)
        XCTAssertEqual(panel.emptyNote, "判断待ちはありません")
    }

    @MainActor func testEmptyNoteWhenNoMachineIsConnected() async throws {
        let (app, _) = startedApp()
        try app.addMachine(machineOf("A"))
        let panel = DecisionsPanelModel(app: app)
        XCTAssertEqual(panel.emptyNote, "まだ判断待ちを確認できません")
    }

    @MainActor func testEmptyNoteWhenSomeMachinesAreNotConnected() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))
        try app.addMachine(machineOf("B"))
        try await waitLine(#line) { w.links.made.count == 2 }
        let panel = DecisionsPanelModel(app: app)
        XCTAssertEqual(panel.emptyNote, "接続済みの PC に\n判断待ちはありません", "一部だけつながっていない時の文は、切れ目を決めて置く")
        XCTAssertEqual(panel.disconnectedNote, "未接続: PC B", "同じ判定で、未接続の名前は変わらない")
    }

    /// 行は、PC の作成時刻と「書きかけ」の印を持つ（U6 の 4）。鍵のかかった行には、印を出さない
    @MainActor func testRowCarriesCreatedTimeAndDraftNote() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("x1")])
        app.store.applyNotice(source: "A", machineName: "PC A", message: try JSONValue(parsing: Data(
            "{\"type\":\"notice\",\"decisions\":[{\"id\":\"x1\",\"title\":\"題\",\"notify\":true,\"created_unix_ms\":1000}]}".utf8)))
        XCTAssertEqual(panel.rows.first?.createdMs, 1_000)
        XCTAssertNil(panel.rows.first?.note, "下書きが無ければ印は無い")
        app.answers.setDraft(Draft(options: ["o1"]), for: "A~x1")
        XCTAssertEqual(panel.rows.first?.note, "書きかけ")
    }

    /// 鍵をかけた PC の下書き（印・写真）は消え、認証し直しても戻らない。同じ元の id の別の PC は、そのまま残る
    @MainActor func testLockedPCDraftNoteAndPhotosAreGoneButSameIdOnAnotherPCStays() async throws {
        let (app, w, linkA, panel) = try await panelFixture([decision("d1")])
        let linkB = try await addOperable(app, w, machineOf("B"))
        linkB.emit(.message(snapshot([decision("d1")])))
        try await waitLine(#line) { app.store.items.count == 2 }
        let png = Data([1, 2, 3])
        app.answers.setDraft(Draft(options: ["o1"], images: [png]), for: "A~d1")
        app.answers.setDraft(Draft(options: ["o1"], images: [png]), for: "B~d1")
        let bIds = app.answers.draft(for: "B~d1").imageIds
        XCTAssertEqual(panel.rows.first { $0.id == "A~d1" }?.note, "書きかけ", "前提: A に印がある")
        XCTAssertEqual(panel.rows.first { $0.id == "B~d1" }?.note, "書きかけ", "前提: B に印がある")
        linkA.emit(.message(jmsg("operate_expired")))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertNil(panel.rows.first { $0.id == "A~d1" }?.note, "鍵の後、A の印は無い")
        XCTAssertFalse(app.answers.hasUnsentDraft(for: "A~d1"))
        XCTAssertTrue(app.answers.draft(for: "A~d1").imageIds.isEmpty, "鍵の後、A の写真は残らない")
        XCTAssertEqual(app.answers.draft(for: "B~d1").imageIds, bIds, "B の写真の id は初めと同じ")
        XCTAssertEqual(panel.rows.first { $0.id == "B~d1" }?.note, "書きかけ")
        let signed = w.key.signing.calls
        app.unlockTapped()
        try await waitLine(#line) { w.key.signing.calls == signed + 1 && count(linkA, "operate") >= 1 }
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .awaitingOperateOK }
        linkA.emit(.message(jmsg("operate_ok")))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .operable }
        linkA.emit(.message(snapshot([decision("d1")])))   // 鍵の行は、一覧の知らせで鍵が外れる（operate_ok だけでは鍵の行のまま）
        try await waitLine(#line) { panel.rows.first { $0.id == "A~d1" }?.locked == false }
        XCTAssertFalse(app.answers.hasUnsentDraft(for: "A~d1"), "認証し直して鍵が外れた後も、A の印は残らない")
        XCTAssertNil(panel.rows.first { $0.id == "A~d1" }?.note, "認証し直して鍵が外れた後も、A の印は出ない")
        XCTAssertTrue(app.answers.draft(for: "A~d1").imageIds.isEmpty, "認証し直して鍵が外れた後も、A の写真は残らない")
        XCTAssertEqual(app.answers.draft(for: "B~d1").imageIds, bIds)
    }

    /// 鍵の行の見出しは、本文の先頭を使わない（題が空でも、詳細と同じ「エージェントの質問」）
    @MainActor func testLockedRowHeadingNeverUsesTheBody() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("x1", extra: [
            "locked": .bool(true), "raw_title": .string(""), "raw_body": .string("本文の秘密"), "title": .string(""),
        ])])
        XCTAssertEqual(panel.rows.first?.heading, "1. エージェントの質問", "鍵の行は、題が空なら本文でなく種類の名前")
        XCTAssertFalse(panel.rows.first?.heading.contains("本文の秘密") ?? true)
    }

    @MainActor func testLockedRowHasNoDraftNoteEvenWithADraft() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("x1", extra: ["locked": .bool(true)])])
        app.answers.setDraft(Draft(options: ["o1"]), for: "A~x1")
        XCTAssertEqual(panel.rows.first?.locked, true)
        XCTAssertNil(panel.rows.first?.note, "鍵の行は、下書きがあっても印を出さない（式の最初で止める）")
    }

    @MainActor func testDisconnectedNoteNamesOnlyUnconnectedMachinesInListOrder() async throws {
        let (app, w) = startedApp()
        _ = try await addHandshaken(app, w, machineOf("A"))   // 握手まで。見出しだけの状態（つながっている）
        try app.addMachine(machineOf("B"))                    // つながっていない（握手の前）
        try await waitLine(#line) { w.links.made.count == 2 }
        let panel = DecisionsPanelModel(app: app)
        XCTAssertEqual(panel.disconnectedNote, "未接続: PC B")
        // 両方つながる → nil（B を握手まで進める）
        let linkB = w.links.made[1]
        linkB.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitLine(#line) { app.connections.sources["B"]?.auth == .headingsOnly || app.connections.sources["B"]?.auth == .awaitingOperateOK }
        XCTAssertNil(panel.disconnectedNote)
    }

    @MainActor func testRowsTenThousandItemsWithinOneSecond() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        _ = link
        let items = (0..<10_000).map { decision("n\($0)", extra: ["raw_title": .string(String(repeating: "題", count: 200))]) }
        app.store.applySnapshot(source: "A", machineName: "PC A", message: snapshot(items))
        XCTAssertEqual(app.store.items.count, 10_000)
        let panel = DecisionsPanelModel(app: app)
        let start = cpuNow()
        let rows = panel.rows
        let elapsed = cpuNow() - start
        XCTAssertEqual(rows.count, 10_000)
        XCTAssertEqual(panel.count, 10_000)
        XCTAssertLessThan(elapsed, .seconds(1), "1万件の一覧を1回作るのは1秒以内")
    }

    // MARK: 開く・閉じる・戻る・設定

    @MainActor func testOpenUnknownIdChangesNothing() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1"), decision("d2")])
        panel.open(id: "A~d1")
        let first = try XCTUnwrap(panel.detail)
        panel.open(id: "A~nope")
        XCTAssertTrue(panel.detail === first, "一覧に無い id では、前の詳細はそのまま")
        let fresh = DecisionsPanelModel(app: panel.app)
        fresh.open(id: "A~nope")
        XCTAssertNil(fresh.detail, "前の詳細が無ければ、開かない")
    }

    @MainActor func testOpenSameIdKeepsTheSameDetail() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        panel.open(id: "A~d1")
        let first = try XCTUnwrap(panel.detail)
        panel.open(id: "A~d1")
        XCTAssertTrue(panel.detail === first, "同じ id をもう一度開いても、詳細を作り直さない")
    }

    /// 狭い幅の「閉じた」は、閉じようとした詳細が今も出ている時だけ閉じる。替わった後の古い「閉じた」（前の詳細）では、今の詳細も片付けもしない
    @MainActor func testClosingAnOldDetailLeavesTheNewOneAndNotifiesNothing() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1"), decision("d2")])
        let spy = DetailSpy()
        app.register(detail: spy)
        panel.open(id: "A~d1")
        let old = try XCTUnwrap(panel.detail)
        panel.open(id: "A~d2")
        let new = try XCTUnwrap(panel.detail)
        let before = spy.left.count
        panel.closeDetail(old)
        XCTAssertTrue(panel.detail === new, "古い詳細の「閉じた」で、今の詳細が閉じた")
        XCTAssertEqual(spy.left.count, before, "古い詳細の「閉じた」で、片付けの通知が出た")
        panel.closeDetail(new)
        XCTAssertNil(panel.detail)
        XCTAssertEqual(spy.left.count, before + 1, "今の詳細を閉じた時は、片付けが1回")
    }

    /// (i) パネルを開いた時に、もう詳細が入っている: 詳細が出たまま、戻る（closeDetail(_:)）で一覧へ戻り、片付けは1回。2回目の「戻る」では何もしない
    @MainActor func testPanelShownWithDetailAlreadyOpenCloseReturnsToListOnce() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1")])
        let spy = DetailSpy()
        app.register(detail: spy)
        panel.open(id: "A~d1")
        app.setDecisionsShown(true)
        let shown = try XCTUnwrap(panel.detail, "パネルを開いても、先に入れた詳細が残る")
        XCTAssertEqual(shown.decisionId, "A~d1")
        panel.closeDetail(shown)
        XCTAssertNil(panel.detail, "戻ったのに詳細が残る")
        XCTAssertEqual(spy.left, ["A~d1"], "片付けが1回ではない")
        panel.closeDetail(shown)
        XCTAssertEqual(spy.left.count, 1, "もう一度の戻るで片付けが増えた")
    }

    /// (ii) 詳細を A から B に直に替えた後（一覧へ戻らずに open(id: B)）: 古い A の「戻る」では B が残る。B の「戻る」で B が閉じ、片付けは B の1回。
    /// 途中でやめた払い（戻る操作を呼ばない）では B が残る
    @MainActor func testDirectReplaceThenStaleCloseKeepsBAndStandardBackClosesB() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1"), decision("d2")])
        let spy = DetailSpy()
        app.register(detail: spy)
        app.setDecisionsShown(true)
        panel.open(id: "A~d1")
        let a = try XCTUnwrap(panel.detail)
        panel.open(id: "A~d2")
        let b = try XCTUnwrap(panel.detail)
        XCTAssertEqual(spy.left, ["A~d1"], "A から B へ替えた時の片付けが1回ではない")
        // 古い A の閉包（前の詳細の「戻る」）: B は残り、片付けは増えない
        panel.closeDetail(a)
        XCTAssertTrue(panel.detail === b, "古い A の戻るで B が閉じた")
        XCTAssertEqual(spy.left.count, 1)
        // 途中でやめた払い（戻るを呼ばない）でも B は残る
        XCTAssertTrue(panel.detail === b)
        // B の戻る: B が閉じ、片付けは1回増える
        panel.closeDetail(b)
        XCTAssertNil(panel.detail)
        XCTAssertEqual(spy.left, ["A~d1", "A~d2"])
    }

    @MainActor func testDetailLeftIsCalledOncePerLeaveAndNotForSameIdOrSweepAll() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1"), decision("d2")])
        let spy = DetailSpy()
        app.register(detail: spy)
        // 一覧へ戻る（closeDetail）
        panel.open(id: "A~d1"); panel.closeDetail()
        XCTAssertEqual(spy.left, ["A~d1"])
        // 別の詳細へ替える
        panel.open(id: "A~d1"); panel.open(id: "A~d2")
        XCTAssertEqual(spy.left, ["A~d1", "A~d1"])
        // 同じ詳細をもう一度 open しても呼ばれない
        panel.open(id: "A~d2"); panel.open(id: "A~d2")
        XCTAssertEqual(spy.left.count, 2)
        // パネルを閉じる
        app.setDecisionsShown(true)
        panel.open(id: "A~d2")
        app.setDecisionsShown(false)
        XCTAssertEqual(spy.left, ["A~d1", "A~d1", "A~d2"])
        // 設定へ移る
        app.setDecisionsShown(true)
        panel.open(id: "A~d1")
        panel.openSettings()
        XCTAssertEqual(spy.left.last, "A~d1")
        XCTAssertEqual(spy.left.count, 4)
        // 片付け（全体）では呼ばれない
        panel.open(id: "A~d2")
        panel.sweep(.all)
        XCTAssertNil(panel.detail)
        XCTAssertEqual(spy.left.count, 4)
    }

    @MainActor func testBackTargetsDetailThenListThenPanelAndSettings() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1")])
        XCTAssertEqual(panel.back(), .nothing, "一覧では、呼ぶ側がパネルを閉じる")
        panel.open(id: "A~d1")
        XCTAssertEqual(panel.back(), .toList, "詳細では一覧へ")
        XCTAssertNotNil(panel.detail, "back() は状態を変えない")
        panel.closeDetail()
        XCTAssertEqual(panel.back(), .nothing)
        app.openSettings()
        XCTAssertEqual(panel.back(), .closeSettings)
    }

    @MainActor func testBackFromSettingsReturnsToPCScreenNotList() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1")])
        app.setDecisionsShown(true)
        panel.open(id: "A~d1")
        panel.openSettings()
        XCTAssertFalse(app.ui.showDecisions, "設定へ移ると、パネルは出ていない")
        XCTAssertTrue(app.ui.showSettings)
        app.closeSettings()
        XCTAssertFalse(app.ui.showDecisions, "設定を閉じた後も、一覧は出ない（PC の画面へ戻る）")
        XCTAssertNil(panel.detail)
    }

    @MainActor func testOpenSettingsClosesDetailAndMediaOfThatDetailOnce() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1", media: [mediaItem("m0")])])
        _ = w
        app.setDecisionsShown(true)
        let d = try openDetail(panel, "A~d1")
        try d.fetch(row: XCTUnwrap(d.mediaRows.first))
        try await waitLine(#line) { count(link, "media_fetch") == 1 }
        panel.openSettings()
        XCTAssertEqual(count(link, "media_cancel"), 1, "media_cancel が1通")
        XCTAssertFalse(app.ui.showDecisions)
        XCTAssertTrue(app.ui.showSettings)
        panel.closeDetail()
        XCTAssertEqual(count(link, "media_cancel"), 1, "閉じ直しでは増えない")
    }

    @MainActor func testPanelShownClosedClearsAnsweredHereAndDetailOpenDoesNothing() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1"), decision("d2")])
        app.setDecisionsShown(true)
        panel.open(id: "A~d1")
        panel.panelShownChanged(true)
        XCTAssertNotNil(panel.detail, "開いた時は、何もしない")
        panel.panelShownChanged(false)
        XCTAssertNil(panel.detail)
        XCTAssertFalse(panel.answeredHere)
    }

    // MARK: 閉じる判定（decisionsOrAnswersChanged）

    @MainActor func testUnsentDetailClosesWhenItLeavesTheList() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1", media: [mediaItem("m0")]), decision("d2")])
        app.setDecisionsShown(true)
        let d = try openDetail(panel, "A~d1")
        try d.fetch(row: XCTUnwrap(d.mediaRows.first))
        try await waitLine(#line) { count(link, "media_fetch") == 1 }
        link.emit(.message(snapshot([decision("d2")])))
        try await waitLine(#line) { app.store.items.count == 1 }
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertEqual(count(link, "media_cancel"), 1, "その詳細から始めた取得が止まる")
        XCTAssertEqual(app.media.state, .idle)
    }

    @MainActor func testSendingDetailStaysOpenUntilAnsweredAfterRemovalOrderOne() async throws {
        // (ア) answered の結果 → その判断待ちの無い snapshot
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        app.setDecisionsShown(true)
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        let seq = lastSequence(link)
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("answered")])))
        try await waitLine(#line) { app.ui.toast == "回答しました" }
        XCTAssertTrue(app.ui.showDecisions)
        XCTAssertTrue(panel.detail != nil, "1件が残っている間は、パネルも詳細も開いたまま")
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertFalse(app.ui.showDecisions, "最後の1件が消えたので、パネルが閉じる")
    }

    @MainActor func testSendingDetailStaysOpenWhenRemovedFirstOrderTwo() async throws {
        // (イ) 先に snapshot で消える（送った時の中身があるので開いたまま）→ answered
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        app.setDecisionsShown(true)
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        let seq = lastSequence(link)
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { app.store.items.isEmpty }
        await settle()
        XCTAssertNotNil(panel.detail, "送った時の中身があるので、開いたまま")
        XCTAssertTrue(app.ui.showDecisions)
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertFalse(app.ui.showDecisions)
        XCTAssertEqual(app.ui.toast, "回答しました")
    }

    @MainActor func testTwoDecisionsOneAnsweredKeepsPanelOpen() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1"), decision("d2")])
        app.setDecisionsShown(true)
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        link.emit(.message(snapshot([decision("d2")])))
        try await waitLine(#line) { app.store.items.count == 1 && panel.detail == nil }
        XCTAssertTrue(app.ui.showDecisions, "2件のうち1件に答えても、パネルは開いたまま")
    }

    @MainActor func testOtherDetailStaysWhenAnotherDecisionIsAnswered() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1"), decision("d2")])
        app.setDecisionsShown(true)
        _ = try openDetail(panel, "A~d1")
        let x = try XCTUnwrap(panel.detail)
        answerWithDefault(x)
        try await waitLine(#line) { count(link, "answer") == 1 }
        panel.closeDetail()
        panel.open(id: "A~d2")
        let y = try XCTUnwrap(panel.detail)
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { app.ui.toast == "回答しました" }
        XCTAssertTrue(panel.detail === y, "x の結果で、別の判断待ちの y の詳細は閉じない")
    }

    @MainActor func testAnsweredElsewhereDoesNotCloseThePanelEvenIfListEmpties() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        app.setDecisionsShown(true)
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered_elsewhere")])))
        try await waitLine(#line) { app.ui.toast == "ほかの窓口で回答されました" }
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { app.store.items.isEmpty }
        await settle()
        XCTAssertTrue(app.ui.showDecisions, "answeredHere が立っていないので、パネルは閉じない")
    }

    @MainActor func testManualCloseThenReopenResetsAnsweredHere() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1"), decision("d2")])
        app.setDecisionsShown(true)
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.answeredHere }
        app.setDecisionsShown(false)
        XCTAssertFalse(panel.answeredHere, "閉じた時に false に戻る")
        app.setDecisionsShown(true)
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { app.store.items.isEmpty }
        await settle()
        XCTAssertTrue(app.ui.showDecisions, "開き直した後に残りが消えても、閉じない")
    }

    @MainActor func testAnsweredHereNotClosedWhenSettingsVisible() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        app.setDecisionsShown(true)
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        app.ui.showSettings = true   // 設定が出ている（PanelClose.afterAnswer の settingsVisible）
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { app.ui.toast == "回答しました" }
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { app.store.items.isEmpty }
        await settle()
        XCTAssertTrue(app.ui.showDecisions, "設定が出ている間は、パネルを閉じない")
    }

    @MainActor func testAnsweredResultArrivingAfterCloseDoesNotCloseReopenedPanel() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1"), decision("d2")])
        app.setDecisionsShown(true)
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        let seq = lastSequence(link)
        app.setDecisionsShown(false)   // 結果の前にパネルを閉じる
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("answered")])))
        try await waitLine(#line) { app.ui.toast == "回答しました" }
        app.setDecisionsShown(true)
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { app.store.items.isEmpty }
        await settle()
        XCTAssertTrue(app.ui.showDecisions, "閉じた後に届いた結果では、answeredHere は立たない")
    }

    // MARK: 片付け ①②③（このモデルの行）

    @MainActor func testSweepTransportLostChangesNothingHere() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1")])
        app.setDecisionsShown(true)
        panel.open(id: "A~d1")
        let before = (panel.detail.map(ObjectIdentifier.init), app.ui.showDecisions)
        panel.sweep(.transportLost(source: "A"))
        XCTAssertEqual(panel.detail.map(ObjectIdentifier.init), before.0, "① は詳細を閉じない")
        XCTAssertEqual(app.ui.showDecisions, before.1)
    }

    @MainActor func testSweepMachineClosesOnlyTheDetailOfThatMachine() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("A"))
        _ = try await addOperable(app, w, machineOf("B"))
        link.emit(.message(snapshot([decision("a1")])))
        try await waitLine(#line) { app.store.items.count == 1 }
        app.setDecisionsShown(true)
        let panel = DecisionsPanelModel(app: app)
        panel.open(id: "A~a1")
        panel.sweep(.machine(source: "B", reason: .operateExpired))
        XCTAssertNotNil(panel.detail, "ほかの PC の鍵では閉じない")
        XCTAssertTrue(app.ui.showDecisions)
        panel.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertNil(panel.detail, "その PC の詳細は閉じる")
        XCTAssertTrue(app.ui.showDecisions, "パネルは開いたまま")
    }

    @MainActor func testSweepAllClosesDetailAndKeepsPanel() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1")])
        app.setDecisionsShown(true)
        panel.open(id: "A~d1")
        panel.sweep(.all)
        XCTAssertNil(panel.detail)
        XCTAssertTrue(app.ui.showDecisions, "③ はパネルを閉じない")
        panel.sweep(.all)
        XCTAssertNil(panel.detail, "何も開いていない時は、何もしない")
    }

    @MainActor func testSweepIsRegisteredOnceAndReceivesTheAppSweep() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1")])
        panel.open(id: "A~d1")
        // AppModel の片付け（③）は、登録された LockSweeping に1回ずつ届く（panel は init で1回だけ登録）
        app.connections.lock(source: "A", reason: .operateExpired)
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertNil(panel.detail)
    }

    // MARK: 回答の状態ごとの操作（設計 6.7 の表）

    @MainActor func testStateIdleRowsAllowAnswer() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        XCTAssertEqual(d.status, .idle)
        XCTAssertTrue(d.canEdit)
        XCTAssertEqual(d.answerLabel, "回答する")
        XCTAssertTrue(d.canAnswer)
        XCTAssertTrue(d.canStartVoice)
        XCTAssertTrue(d.canLater)
    }

    @MainActor func testStateFailedRowsAllowAnswerAgain() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("failed"), "message": .string("回答が空です")])))
        try await waitLine(#line) { app.ui.toast == "回答が空です" }
        XCTAssertEqual(d.status, .failed("回答が空です"))
        XCTAssertTrue(d.canEdit)
        XCTAssertEqual(d.answerLabel, "回答する")
        XCTAssertTrue(d.canAnswer)
        XCTAssertTrue(d.canStartVoice)
        XCTAssertTrue(d.canLater)
    }

    /// PC が返した失敗の文は、鍵がかかると消え、詳細を開き直しても残らない（解除しても戻らない）
    @MainActor func testFailedTextIsGoneAfterLockAndReopen() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("failed"), "message": .string("PC だけが知る文")])))
        try await waitLine(#line) { d.status == .failed("PC だけが知る文") }
        link.emit(.message(jmsg("operate_expired")))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertEqual(d.status, .idle, "鍵をかけた後は、失敗の文をモデルに残さない")
        let again = try openDetail(panel, "A~d1")
        XCTAssertTrue(again.locked, "対照: 鍵がかかったまま開き直している")
        XCTAssertEqual(again.status, .idle)
        let signed = w.key.signing.calls
        app.unlockTapped()
        try await waitLine(#line) { w.key.signing.calls == signed + 1 && count(link, "operate") >= 1 }
        link.emit(.message(jmsg("operate_ok")))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .operable }
        XCTAssertEqual(try openDetail(panel, "A~d1").status, .idle, "解除しても、失敗の文は戻らない")
    }

    /// 回答済み（.answered）は、鍵がかかっても解除しても残る（もう一度押せない）
    @MainActor func testAnsweredSurvivesLockAndUnlock() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { d.status == .answered }
        link.emit(.message(jmsg("operate_expired")))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertEqual(d.status, .answered)
        let signed = w.key.signing.calls
        app.unlockTapped()
        try await waitLine(#line) { w.key.signing.calls == signed + 1 && count(link, "operate") >= 1 }
        link.emit(.message(jmsg("operate_ok")))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .operable }
        XCTAssertEqual(d.status, .answered)
        XCTAssertFalse(d.canAnswer)
    }

    @MainActor func testStateSendingRowsAllLockedExceptLater() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        XCTAssertEqual(d.status, .sending)
        XCTAssertFalse(d.canEdit)
        XCTAssertEqual(d.answerLabel, "送信中")
        XCTAssertFalse(d.canAnswer)
        XCTAssertFalse(d.canStartVoice)
        XCTAssertTrue(d.canLater, "送信中は、あとでが押せる")
    }

    @MainActor func testStateAwaitingReconnectRowsLikeSending() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        XCTAssertEqual(app.answers.awaitReconnect(source: "A"), 1)
        XCTAssertEqual(d.status, .awaitingReconnect)
        XCTAssertFalse(d.canEdit)
        XCTAssertEqual(d.answerLabel, "送信待ち")   // U3: 再接続待ちは「送信待ち」（結果待ちの「送信中」とは別）
        XCTAssertFalse(d.canAnswer)
        XCTAssertFalse(d.canStartVoice)
        XCTAssertTrue(d.canLater)
    }

    @MainActor func testStateUnknownRowsOfferCheckButNoEdit() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        let seq = lastSequence(link)
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown"), "message": .string("保存結果を確認できません")])))
        try await waitLine(#line) { d.status == .unknown(sequence: seq) }
        XCTAssertFalse(d.canEdit)
        XCTAssertEqual(d.answerLabel, "保存状態を確認")
        XCTAssertTrue(d.canAnswer)
        XCTAssertFalse(d.canStartVoice)
        XCTAssertTrue(d.canLater)
    }

    @MainActor func testStateAnsweredRowsAllLockedAndNoSecondAnswer() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { d.status == .answered }
        XCTAssertFalse(d.canEdit)
        XCTAssertEqual(d.answerLabel, "回答しました")
        XCTAssertFalse(d.canAnswer)
        XCTAssertFalse(d.canStartVoice)
        XCTAssertFalse(d.canLater)
        answerWithDefault(d)
        answerWithDefault(d)
        await settle()
        XCTAssertEqual(count(link, "answer"), 1, "もう一度押しても、2通目は出ない")
    }

    @MainActor func testSendingDraftChangesAreIgnored() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        let before = d.draft
        d.toggle(option: "o2")
        XCTAssertEqual(d.draft, before, "送信中は、選ぶ操作で下書きが変わらない")
        d.draft = Draft(options: ["o2"], text: "変えた")
        XCTAssertEqual(d.draft, before, "送信中は、下書きを直接替えても変わらない")
    }

    @MainActor func testLockedHeadingOnlyAllFiveFalseEvenWhenOperable() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1")])
        // つなぎ直す（閲覧のみで残った本文の d1 は、そのまま）
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        app.connections.connectDisconnected()
        try await waitLine(#line) { w.links.made.count == 2 }
        let link2 = w.links.made[1]
        link2.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        // 握手の後は、見出しだけ（headingsOnly）か、認証の operate 待ち（awaitingOperateOK）。どちらでも notice を受け付ける
        try await waitLine(#line) { [.headingsOnly, .awaitingOperateOK].contains(app.connections.sources["A"]?.auth) }
        // 見出しだけ（notice）で新しい判断待ちが届く（操作できる前の状態でだけ、notice を受け付ける）
        link2.emit(.message(jmsg("notice", ["decisions": .array([.object(["id": .string("d9"), "title": .string("新しい題"), "notify": .bool(true)])])])))
        try await waitLine(#line) { app.store.items.contains { $0.id == "A~d9" } }
        app.unlockTapped()
        try await waitLine(#line) { link2.sent.contains { $0.string("type") == "operate" } }
        link2.emit(.message(jmsg("operate_ok")))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .operable }
        // 操作できても、本文（snapshot）がまだの判断待ちは見出しだけ
        panel.open(id: "A~d9")
        let d = try XCTUnwrap(panel.detail)
        XCTAssertTrue(d.locked, "操作できても、本文がまだ届いていない判断待ちは見出しだけ")
        XCTAssertFalse(d.canEdit)
        XCTAssertFalse(d.canAnswer)
        XCTAssertFalse(d.canStartVoice)
        XCTAssertFalse(d.canLater)
        XCTAssertFalse(d.canAddImage)
        XCTAssertEqual(d.optionRows, [])
        XCTAssertEqual(d.parts.count, 3, "場所・見出し・鍵の注（3つだけ）")
        XCTAssertEqual(panel.rows.first { $0.id == "A~d9" }?.locked, true, "一覧の行も同じ判定")
        // 新しい snapshot で本文が届いた → 操作できる
        link2.emit(.message(snapshot([decision("d9")])))
        try await waitLine(#line) { !d.locked }
        XCTAssertTrue(d.canEdit)
        XCTAssertTrue(d.canAnswer)
        XCTAssertFalse(d.optionRows.isEmpty)
    }

    @MainActor func testReadOnlyAfterTransportLostAllFiveFalse() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        XCTAssertTrue(app.store.items.first?.readOnly == true)
        XCTAssertFalse(d.canEdit)
        XCTAssertFalse(d.canAnswer)
        XCTAssertFalse(d.canStartVoice)
        XCTAssertFalse(d.canLater)
        XCTAssertFalse(d.canAddImage)
        XCTAssertEqual(d.answerLabel, "回答する")
        answerWithDefault(d)
        await settle()
        XCTAssertEqual(count(link, "answer"), 0)
    }

    // MARK: 選択肢

    @MainActor func testSingleSelectTappingChosenAgainKeepsIt() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        d.toggle(option: "o1")
        XCTAssertEqual(d.draft.options, ["o1"])
        d.toggle(option: "o1")
        XCTAssertEqual(d.draft.options, ["o1"], "単一選択は、もう一度押しても外れない")
        d.toggle(option: "o2")
        XCTAssertEqual(d.draft.options, ["o2"], "別の物を押すと入れ替わる")
        d.toggle(option: "nope")
        XCTAssertEqual(d.draft.options, ["o2"], "判断待ちに無い選択肢は、何もしない")
    }

    @MainActor func testMultiSelectAddsAndRemoves() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1", multi: true)])
        let d = try openDetail(panel, "A~d1")
        d.toggle(option: "o2")
        d.toggle(option: "o1")
        XCTAssertEqual(d.draft.options, ["o2", "o1"])
        d.toggle(option: "o2")
        XCTAssertEqual(d.draft.options, ["o1"], "複数選択は外れる")
        XCTAssertEqual(d.answerLabel, "回答する（1つ）")
        XCTAssertEqual(d.multiSelectGuide, DecisionPresentation.multiSelectGuide(selected: 1))
    }

    @MainActor func testGroupRowDefaultIsFirstChoiceAndAnswersWithIt() async throws {
        let groupOptions: [JSONValue] = [
            .object(["id": .string("h1"), "label": .string("1時"), "group": .string("hours"), "group_label": .string("時間"), "choice_label": .string("1時間")]),
            .object(["id": .string("h2"), "label": .string("2時"), "group": .string("hours"), "group_label": .string("時間"), "choice_label": .string("2時間")]),
            .object(["id": .string("o9"), "label": .string("なし")]),
        ]
        let (_, _, link, panel) = try await panelFixture([decision("g1").replacingOptions(groupOptions)])
        let d = try openDetail(panel, "A~g1")
        // 何も触らずに group の行を押す（行の id は既定の最初の選択肢）
        let row = try XCTUnwrap(d.optionRows.first)
        XCTAssertEqual(row.group, "hours")
        d.toggle(option: row.id)
        XCTAssertEqual(d.draft.options, ["h1"], "既定の最初の選択肢が入る")
        // 行の下の選択肢を押す → 入れ替わり、開いていた行は閉じる
        d.toggleGroup("hours")
        XCTAssertEqual(d.openGroup, "hours")
        d.choose(group: "hours", option: "h2")
        XCTAssertEqual(d.draft.options, ["h2"])
        XCTAssertNil(d.openGroup)
        // 既定のまま回答 → 送った options は、選んだ物だけ
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        XCTAssertEqual(answers(link).last?.array("options").map { $0.stringValue ?? "" }, ["h2"])
    }

    @MainActor func testToggleGroupOpensClosesAndSwitchesAndNeedsEditing() async throws {
        let groupOptions: [JSONValue] = [
            .object(["id": .string("h1"), "label": .string("1"), "group": .string("g"), "group_label": .string("G")]),
            .object(["id": .string("h2"), "label": .string("2"), "group": .string("g"), "group_label": .string("G")]),
            .object(["id": .string("k1"), "label": .string("K"), "group": .string("k"), "group_label": .string("K")]),
        ]
        let (app, _, link, panel) = try await panelFixture([decision("g1").replacingOptions(groupOptions)])
        let d = try openDetail(panel, "A~g1")
        XCTAssertNil(d.openGroup)
        d.toggleGroup("g"); XCTAssertEqual(d.openGroup, "g")
        d.toggleGroup("g"); XCTAssertNil(d.openGroup)
        d.toggleGroup("g"); d.toggleGroup("k"); XCTAssertEqual(d.openGroup, "k", "別の group を開くと、前は閉じる")
        // canEdit が false の間は、開かない・選ばない（送信中）
        d.toggle(option: "h1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        d.toggleGroup("g"); XCTAssertEqual(d.openGroup, "k", "送信中は、toggleGroup で何も変わらない")
        _ = app
    }

    @MainActor func testMultiGroupRowTapTogglesAndChooseReplacesWithinGroup() async throws {
        let groupOptions: [JSONValue] = [
            .object(["id": .string("h1"), "label": .string("1"), "group": .string("g"), "group_label": .string("G")]),
            .object(["id": .string("h2"), "label": .string("2"), "group": .string("g"), "group_label": .string("G")]),
            .object(["id": .string("o9"), "label": .string("なし")]),
        ]
        let (_, _, _, panel) = try await panelFixture([decision("m1", multi: true).replacingOptions(groupOptions)])
        let d = try openDetail(panel, "A~m1")
        d.toggle(option: "h1")
        XCTAssertEqual(d.draft.options, ["h1"])
        d.toggle(option: "h1")
        XCTAssertEqual(d.draft.options, [], "選んでいる物を行で押すと外れる")
        d.choose(group: "g", option: "h2")
        XCTAssertEqual(d.draft.options, ["h2"])
        d.toggle(option: "o9")
        XCTAssertEqual(d.draft.options, ["h2", "o9"], "ほかの group の物は、同じ group の選択を外さない")
    }

    /// 何も選ばず・文字も写真も無いまま押すと、PC へ送らず、送信待ちも作らず、失敗の文を出す（U0 の c。PC の「回答が空です」と同じ文）
    @MainActor func testAnswerWithNoSelectionSendsNothing() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        d.answer(voiceBusy: false)
        await settle()
        XCTAssertEqual(count(link, "answer"), 0)
        XCTAssertEqual(app.answers.pendingCount, 0)
        XCTAssertEqual(d.status, .failed("回答が空です"))
    }

    @MainActor func testCommentOnlyAnswerSendsOneAnswer() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        d.draft = Draft(options: [], text: "コメントだけ")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        XCTAssertEqual(answers(link)[0].string("text"), "コメントだけ")
        _ = app
    }

    @MainActor func testAnswerFailedWithEmptyShowsPCTextAndNoSecondTry() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("failed"), "message": .string("回答が空です")])))
        try await waitLine(#line) { app.ui.toast == "回答が空です" }
        XCTAssertEqual(count(link, "answer"), 1)
    }

    /// 結果を待っている回答が上限（256件）まであると、次の回答は断られる: 理由は詳細に出て、一時の知らせも認証も出ず、下書きは残る。1件片付くと、同じ下書きで送れる
    @MainActor func testAnswerBeyondTheHeldLimitIsRefusedInTheDetailOnly() async throws {
        let (app, w, link, panel) = try await panelFixture((0...256).map { decision("d\($0)", options: ["o1"]) })
        for i in 0..<256 {
            let item = try XCTUnwrap(app.store.items.first { $0.id == "A~d\(i)" })
            app.answers.setDraft(Draft(options: ["o1"]), for: item.id)   // 送る中身のある回答を、上限まで積む（空の回答は止まる）
            XCTAssertNotNil(app.answers.submit(decision: item))
        }
        XCTAssertEqual(app.answers.pendingCount, 256)
        let sent = answers(link).count, signs = w.key.signing.calls
        panel.open(id: "A~d256")
        let detail = try XCTUnwrap(panel.detail)
        detail.draft.text = "最後の1件"
        answerWithDefault(detail)
        XCTAssertEqual(detail.status, .failed("結果を待っている回答が多すぎます。先の回答の結果を待ってから、もう一度回答してください"))
        XCTAssertNil(app.ui.toast)
        XCTAssertEqual(w.key.signing.calls, signs)
        XCTAssertEqual(answers(link).count, sent, "送らない")
        XCTAssertEqual(detail.draft.text, "最後の1件")
        XCTAssertTrue(detail.canAnswer, "下書きを変えなくても押し直せる")
        link.emit(.message(jmsg("answer_result", ["sequence": .string(answers(link)[0].string("sequence")), "status": .string("answered")])))
        try await waitLine(#line) { app.answers.pendingCount == 255 }
        answerWithDefault(detail)
        XCTAssertEqual(detail.status, .awaitingReconnect, "先に待っている回答の後に、順番を待つ")
        XCTAssertEqual(app.answers.pendingCount, 256)
    }

    @MainActor func testAnswerVoiceBusyShowsToastAndSendsNothing() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        d.answer(voiceBusy: true)
        XCTAssertEqual(app.ui.toast, "話した内容を文字にし終わってから送ってください")
        await settle()
        XCTAssertEqual(count(link, "answer"), 0)
    }

    @MainActor func testUnknownResendsTheSameBytesWithSameSequence() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        let seq = lastSequence(link)
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown"), "message": .string("保存結果を確認できません")])))
        try await waitLine(#line) { d.status == .unknown(sequence: seq) }
        answerWithDefault(d)   // 保存状態を確認（同じ sequence で同じバイト列を、もう1通）
        try await waitLine(#line) { count(link, "answer") == 2 }
        XCTAssertEqual(answers(link)[1], answers(link)[0], "同じ番号・同じ中身")
        d.retryUnknown()
        XCTAssertEqual(d.status, .sending, "押すたびに新しい回答は作らない")
    }

    /// 回答の結果が「届いたか分からない」になった詳細（確認待ち）と、その番号
    @MainActor private func unknownDetail(_ link: FakeLink, _ panel: DecisionsPanelModel) async throws -> (DecisionDetailModel, String) {
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        let seq = lastSequence(link)
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown"), "message": .string("保存結果を確認できません")])))
        try await waitLine(#line) { d.status == .unknown(sequence: seq) }
        return (d, seq)
    }

    /// 操作できるのに、送る列に積めなかった: 確認待ちのままで、送れなかった文を出す
    @MainActor func testRetryUnknownThatCannotBeQueuedShowsSendBlockText() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let (d, seq) = try await unknownDetail(link, panel)
        link.setAccepts(false)
        d.retryUnknown()
        XCTAssertEqual(d.status, .unknown(sequence: seq))
        XCTAssertTrue(app.ui.toast?.hasSuffix(ScreenSendBlock.none.failureText) == true, "前の文が1秒以内なら、改行で足す")
    }

    /// 切れてつなぎ直した直後（認証は通ったが、一覧がまだ届いていない）は、「保存状態を確認」も送らない。一覧が届けば送れる
    @MainActor func testRetryUnknownWaitsForTheSnapshotAfterReconnect() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1")])
        let (d, seq) = try await unknownDetail(link, panel)
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        let before = app.ui.toast
        d.retryUnknown()
        XCTAssertEqual(app.ui.toast, before, "切れている間は押せないので、文も出さない")
        app.connections.connectDisconnected()
        try await waitLine(#line) { w.links.made.count == 2 }
        let link2 = w.links.made[1]
        link2.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitLine(#line) { [.headingsOnly, .awaitingOperateOK].contains(app.connections.sources["A"]?.auth) }
        app.unlockTapped()
        try await waitLine(#line) { link2.sent.contains { $0.string("type") == "operate" } }
        link2.emit(.message(jmsg("operate_ok")))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .operable }
        d.retryUnknown()
        answerWithDefault(d)
        XCTAssertEqual(count(link2, "answer"), 0, "閲覧のみの間は、どちらの入口からも送らない")
        XCTAssertEqual(d.status, .unknown(sequence: seq))
        link2.emit(.message(snapshot([decision("d1")])))
        try await waitLine(#line) { d.canAnswer }
        d.retryUnknown()
        XCTAssertEqual(count(link2, "answer"), 1)
        XCTAssertEqual(answers(link2).first, answers(link).first, "同じ番号・同じ中身")
    }

    /// 別の詳細へ替えた後の、前の詳細のモデルからは、何も送れず・何も変えられず・今の詳細も閉じない
    @MainActor func testReplacedDetailAcceptsNothing() async throws {
        let groupOptions: [JSONValue] = ["h1", "h2"].map { .object(["id": .string($0), "label": .string($0), "group": .string("hours"), "group_label": .string("時")]) }
        let (app, _, link, panel) = try await panelFixture([decision("d1", media: [mediaItem("m0")]).replacingOptions(groupOptions), decision("d2")])
        let old = try openDetail(panel, "A~d1")
        let row = try XCTUnwrap(old.mediaRows.first)
        old.draft = Draft(options: ["h1"], text: "書きかけ", images: [Data([1])])
        let kept = old.draft
        let now = try openDetail(panel, "A~d2")
        XCTAssertFalse(old.canEdit || old.canAnswer || old.canLater || old.canStartVoice || old.canAddImage)
        answerWithDefault(old)
        old.later()
        old.toggle(option: "h2")
        old.choose(group: "hours", option: "h2")
        old.toggleGroup("hours")
        old.removeAttachment(id: old.attachments.first?.id ?? UUID())
        old.draft = Draft(text: "書き換え")
        old.fetch(row: row)
        XCTAssertEqual(count(link, "answer") + count(link, "later") + count(link, "media_fetch"), 0)
        XCTAssertEqual(old.draft, kept)
        XCTAssertNil(old.openGroup)
        XCTAssertEqual(app.media.state, .idle)
        XCTAssertNil(app.ui.toast)
        XCTAssertTrue(panel.detail === now, "今の詳細は開いたまま")
        XCTAssertTrue(now.canAnswer)
    }

    /// 閉じた後の、確認待ちの詳細からも送らない
    @MainActor func testClosedDetailDoesNotRetryUnknown() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let (d, seq) = try await unknownDetail(link, panel)
        panel.closeDetail()
        d.retryUnknown()
        XCTAssertEqual(count(link, "answer"), 1)
        XCTAssertEqual(d.status, .unknown(sequence: seq))
    }

    @MainActor func testLaterSendsOnceClosesDetailAndKeepsRow() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        panel.open(id: "A~d1")
        let d = try XCTUnwrap(panel.detail)
        d.later()
        try await waitLine(#line) { count(link, "later") == 1 }
        XCTAssertNil(panel.detail, "あとでが届いたら、一覧へ戻る")
        XCTAssertEqual(panel.rows.map(\.id), ["A~d1"], "判断待ちは一覧に残る")
        XCTAssertEqual(count(link, "later"), 1)
    }

    @MainActor func testLaterWhenSendRefusedKeepsDetailOpen() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        panel.open(id: "A~d1")
        let d = try XCTUnwrap(panel.detail)
        link.setAccepts(false)
        d.later()
        XCTAssertNotNil(panel.detail, "送る列に積めなかったら、詳細のまま")
    }

    // MARK: 添付（写真・カメラ）

    @MainActor func testAddAttachmentAcceptsPNGUnchanged() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let png = pngData()
        await d.addAttachment(load: { png })
        XCTAssertEqual(d.draft.images, [png], "受け付けた4形式は、元のバイト列のまま")
        XCTAssertNil(d.attachmentError)
        XCTAssertFalse(d.attachmentLoading)
    }

    @MainActor func testAddAttachmentNilLoadSaysCannotOpen() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { nil })
        XCTAssertEqual(d.attachmentError, "画像を開けません")
        XCTAssertEqual(d.draft.images, [])
        XCTAssertFalse(d.attachmentLoading)
    }

    @MainActor func testAddAttachmentRejectsNonImageAndTinyJPEGHeadAsUnreadable() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { Data("not an image at all".utf8) })
        XCTAssertEqual(d.attachmentError, "画像を開けません", "画像でない小さいバイト列")
        // 先頭だけ JPEG で、絵の無い 20 バイトの中身
        await d.addAttachment(load: { Data([0xFF, 0xD8, 0xFF, 0xE0] + [UInt8](repeating: 0, count: 16)) })
        XCTAssertEqual(d.attachmentError, "画像を開けません", "絵の無い 20 バイトの JPEG")
        XCTAssertEqual(d.draft.images, [])
    }

    @MainActor func testAddAttachmentOverLimitBeforeConversionSaysTooLarge() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let big = Data(repeating: 0x41, count: Attachment.maxBytes + 1)   // 先頭が画像でない・上限を1バイト超える
        await d.addAttachment(load: { big })
        XCTAssertEqual(d.attachmentError, "画像は1枚20MBまでです", "「画像を開けません」ではない")
        XCTAssertEqual(d.draft.images, [])
    }

    @MainActor func testAddAttachmentConvertsHEICToJPEG() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let heic = heicOpaque()
        await d.addAttachment(load: { heic })
        XCTAssertNil(d.attachmentError)
        XCTAssertEqual(d.draft.images.count, 1)
        XCTAssertEqual(Array((d.draft.images.first ?? Data()).prefix(3)), [0xFF, 0xD8, 0xFF], "HEIC は JPEG に変えて足す")
    }

    @MainActor func testAddAttachmentTooLargeAfterConversionSaysTooLarge() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let heic = heicOpaque()
        d.attachmentLimit = heic.count   // 変えた後の大きさ（JPEG）が、上限を超える
        await d.addAttachment(load: { heic })
        XCTAssertEqual(d.attachmentError, "画像は1枚20MBまでです")
        XCTAssertEqual(d.draft.images, [])
    }

    @MainActor func testAddAttachmentSmallLimitRejectsTooLargeFile() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        d.attachmentLimit = 1
        await d.addAttachment(load: { Data([0x00, 0x01]) })
        XCTAssertEqual(d.attachmentError, "画像は1枚20MBまでです", "上限をちょうど1超えるとき")
        let png = pngData()
        d.attachmentLimit = png.count
        await d.addAttachment(load: { png })
        XCTAssertEqual(d.draft.images, [png], "上限ちょうどは通る")
    }

    @MainActor func testFourthAttachmentAllowedFifthRefused() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let png = pngData()
        for _ in 0..<3 { await d.addAttachment(load: { png }) }
        XCTAssertTrue(d.canAddImage, "3枚なら、まだ足せる")
        await d.addAttachment(load: { png })
        XCTAssertEqual(d.draft.images.count, 4)
        XCTAssertFalse(d.canAddImage, "4枚付いている間は、写真を選べない")
        await d.addAttachment(load: { png })
        XCTAssertEqual(d.draft.images.count, 4, "5枚目は足さない")
        XCTAssertEqual(d.attachmentError, "画像は4枚までです")
    }

    @MainActor func testOneOfTwoPickedWhenThreeAlreadyStaysWithinLimit() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let png = pngData()
        for _ in 0..<3 { await d.addAttachment(load: { png }) }
        // 2枚を選んだ時: 1枚目は通り、2枚目は4枚を超えるので断る（文は「画像は4枚までです」）
        let first = HeldLoad(), second = HeldLoad()
        async let a: Void = d.addAttachment(load: { await first.load() })
        async let b: Void = d.addAttachment(load: { await second.load() })
        try await waitLine(#line) { first.isWaiting && second.isWaiting }
        first.release(png)
        second.release(png)
        _ = await (a, b)
        XCTAssertEqual(d.draft.images.count, 4)
        XCTAssertEqual(d.attachmentError, "画像は4枚までです")
    }

    @MainActor func testRemoveAttachmentClearsErrorAndOnlyWhenEditable() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let png = pngData()
        await d.addAttachment(load: { png })
        await d.addAttachment(load: { nil })
        XCTAssertEqual(d.attachmentError, "画像を開けません")
        d.removeAttachment(id: try XCTUnwrap(d.attachments.first).id)
        XCTAssertEqual(d.draft.images, [])
        XCTAssertNil(d.attachmentError, "外すと文は消える")
        d.removeAttachment(id: UUID())   // 無い id は何もしない
        XCTAssertEqual(d.draft.images, [])
    }

    @MainActor func testRemovingAnEarlierAttachmentKeepsLaterIdsWithTheirImages() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData() })
        await d.addAttachment(load: { pngData(2) })
        await d.addAttachment(load: { pngData(3) })
        let before = d.attachments
        XCTAssertEqual(before.count, 3)
        XCTAssertEqual(Set(before.map(\.id)).count, 3, "同じバイト列でも、足した数だけ別の id")
        d.removeAttachment(id: before[0].id)
        XCTAssertEqual(d.attachments, Array(before.dropFirst()), "外した後も、残りの id と中身が動かない")
        XCTAssertEqual(d.draft.images, before.dropFirst().map(\.data), "送る物は、残った画像の順")
    }

    @MainActor func testRestoreBringsBackTheSameIdAndPlace() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        await d.addAttachment(load: { pngData(2) })
        await d.addAttachment(load: { pngData(3) })
        let before = d.attachments
        d.removeAttachment(id: before[1].id)
        XCTAssertEqual(d.removed?.id, before[1].id, "外した1枚は、元の id を覚える")
        XCTAssertEqual(d.attachmentSlots, [.image(before[0].id), .restore(before[1].id), .image(before[2].id)], "場所は、そのまま（外した所に「戻す」）")
        d.restoreAttachment()
        XCTAssertEqual(d.attachments, before, "戻すと、元の id・中身・場所に戻る")
        XCTAssertNil(d.removed, "戻したら、取り消しの1枚は消える")
        XCTAssertEqual(d.draft.images, before.map(\.data), "送る物も元の並び")
    }

    @MainActor func testAddingAnAttachmentLosesTheRestorableOne() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        await d.addAttachment(load: { pngData(2) })
        d.removeAttachment(id: try XCTUnwrap(d.attachments.first).id)
        await d.addAttachment(load: { pngData(3) })
        XCTAssertNil(d.removed, "別の画像を足したら、取り消しの1枚はもう戻せない")
        let kept = d.attachments
        d.restoreAttachment()
        XCTAssertEqual(d.attachments, kept, "戻せない時は何もしない")
    }

    @MainActor func testRestoreDoesNothingWhenFourAreAttachedOrNotEditable() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        await d.addAttachment(load: { pngData(2) })
        d.removeAttachment(id: try XCTUnwrap(d.attachments.first).id)
        let pending = try XCTUnwrap(d.removed)
        d.draft = Draft(images: [pngData(5), pngData(6), pngData(7), pngData(8)])   // 4枚: 足せない
        d.restoreAttachment()
        XCTAssertEqual(d.draft.images.count, 4, "4枚あると、戻さない")
        XCTAssertEqual(d.removed, pending, "戻さなかった時は、取り消しの1枚は残す")
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        d.restoreAttachment()
        XCTAssertEqual(d.draft.images.count, 4, "閲覧のみの間は、戻さない")
    }

    @MainActor func testLeavingTheDetailDropsRestoreButKeepsTheDraft() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        await d.addAttachment(load: { pngData(2) })
        d.removeAttachment(id: try XCTUnwrap(d.attachments.first).id)
        let kept = d.attachments
        panel.closeDetail()
        XCTAssertNil(d.removed, "詳細を離れたら、取り消しの1枚は消える")
        let again = try openDetail(panel, "A~d1")
        XCTAssertNil(again.removed)
        XCTAssertEqual(again.attachments, kept, "下書きの添付は残る")
    }

    @MainActor func testTransportLostDropsRestoreButKeepsTheDraft() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        await d.addAttachment(load: { pngData(2) })
        d.removeAttachment(id: try XCTUnwrap(d.attachments.first).id)
        let kept = d.attachments
        panel.sweep(.transportLost(source: "A"))
        XCTAssertNil(d.removed, "① で、その PC の詳細の取り消しの1枚は消える")
        XCTAssertTrue(panel.detail === d, "① では詳細は閉じない")
        XCTAssertEqual(d.attachments, kept, "下書きは残る")
    }

    @MainActor func testFailedSendKeepsTheRestorableOneAndSentOneDropsIt() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        d.removeAttachment(id: try XCTUnwrap(d.attachments.first).id)
        d.answer(voiceBusy: false)   // 写真が無い（空）: 送られない
        XCTAssertTrue(answers(link).isEmpty, "空の回答は送られない")
        XCTAssertNotNil(d.removed, "送れなかった時は、取り消しの1枚が残る")
        d.restoreAttachment()
        XCTAssertEqual(d.attachments.count, 1)
        d.answer(voiceBusy: false)
        try await waitLine(#line) { !answers(link).isEmpty }
        XCTAssertNil(d.removed, "送った時は、取り消しの1枚は消える")
    }

    @MainActor func testSendingDropsTheRestorableOne() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        await d.addAttachment(load: { pngData(2) })
        d.removeAttachment(id: try XCTUnwrap(d.attachments.first).id)
        XCTAssertNotNil(d.removed)
        answerWithDefault(d)
        XCTAssertNil(d.removed, "送ったら、取り消しの1枚は消える（送った中身に戻す物を残さない）")
    }

    /// 外す・戻す・足すの後に送ると、PC へ出た通の画像は、いま見えている並びと同じ中身・同じ順
    @MainActor func testSentImagesMatchTheVisibleOrderAfterRemoveRestoreAndAdd() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        await d.addAttachment(load: { pngData(2) })
        await d.addAttachment(load: { pngData(3) })
        d.removeAttachment(id: try XCTUnwrap(d.attachments.first).id)   // 先頭を外す
        d.restoreAttachment()                                             // 戻す（先頭へ）
        d.removeAttachment(id: d.attachments[1].id)                       // 真ん中を外す
        await d.addAttachment(load: { pngData(4) })                       // 足す（末尾へ）
        let visible = d.attachments
        d.answer(voiceBusy: false)
        try await waitLine(#line) { !answers(link).isEmpty }
        let sent = try XCTUnwrap(answers(link).first)
        XCTAssertEqual(sent.array("images"), visible.map { .string($0.data.base64EncodedString()) },
                       "送った通の画像は、見えている並びと同じ中身・同じ順")
    }

    /// 先頭を外して送ると、先頭の画像は送られない（残りの中身と順が送られる）
    @MainActor func testSentImagesDropTheRemovedFirstOne() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        await d.addAttachment(load: { pngData(2) })
        await d.addAttachment(load: { pngData(3) })
        d.removeAttachment(id: try XCTUnwrap(d.attachments.first).id)
        let visible = d.attachments
        XCTAssertEqual(visible.count, 2)
        d.answer(voiceBusy: false)
        try await waitLine(#line) { !answers(link).isEmpty }
        let sent = try XCTUnwrap(answers(link).first)
        XCTAssertEqual(sent.array("images"), visible.map { .string($0.data.base64EncodedString()) })
        XCTAssertEqual(sent.array("images").count, 2, "外した先頭は、送る通に入らない")
    }

    /// 添付の並び（場所）の試験: 外す・戻す・足す・片付け・鍵・送った後の並びと、下書きの中身と順が合う
    @MainActor private func imagesInSlots(_ d: DecisionDetailModel) -> [UUID] {
        d.attachmentSlots.compactMap { if case .image(let id) = $0 { return id } else { return nil } }
    }

    @MainActor func testRemovingInOrderLeavesGoneSlotsAndOneRestore() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        await d.addAttachment(load: { pngData(2) })
        await d.addAttachment(load: { pngData(3) })
        let ids = d.attachments.map(\.id)
        d.removeAttachment(id: ids[0])
        XCTAssertEqual(d.attachmentSlots, [.restore(ids[0]), .image(ids[1]), .image(ids[2])])
        d.removeAttachment(id: ids[1])
        XCTAssertEqual(d.attachmentSlots, [.gone(ids[0]), .restore(ids[1]), .image(ids[2])], "前の「戻す」は場所だけ残る")
        d.removeAttachment(id: ids[2])
        XCTAssertEqual(d.attachmentSlots, [.gone(ids[0]), .gone(ids[1]), .restore(ids[2])])
        XCTAssertEqual(d.draft.images, [], "全部外した")
        XCTAssertEqual(d.removed?.id, ids[2], "取り消しは直前の1枚だけ")
    }

    @MainActor func testRemovingFromTheEndKeepsEachPlace() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        await d.addAttachment(load: { pngData(2) })
        await d.addAttachment(load: { pngData(3) })
        let ids = d.attachments.map(\.id)
        d.removeAttachment(id: ids[2])
        d.removeAttachment(id: ids[1])
        d.removeAttachment(id: ids[0])
        XCTAssertEqual(d.attachmentSlots, [.restore(ids[0]), .gone(ids[1]), .gone(ids[2])], "場所は、並びの位置のまま（後ろから外しても、前の場所は動かない）")
    }

    @MainActor func testRemoveRestoreRemoveAgainKeepsThePlace() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        await d.addAttachment(load: { pngData(2) })
        await d.addAttachment(load: { pngData(3) })
        let ids = d.attachments.map(\.id)
        d.removeAttachment(id: ids[0])
        d.removeAttachment(id: ids[1])
        d.restoreAttachment()
        XCTAssertEqual(d.attachmentSlots, [.gone(ids[0]), .image(ids[1]), .image(ids[2])], "戻すと、元の場所の写真に戻る")
        XCTAssertEqual(imagesInSlots(d), d.draft.imageIds)
        d.removeAttachment(id: ids[1])
        XCTAssertEqual(d.attachmentSlots, [.gone(ids[0]), .restore(ids[1]), .image(ids[2])], "戻した1枚を、また外すと同じ場所")
        XCTAssertEqual(d.draft.images, [pngData(3)])
    }

    @MainActor func testRemovingThenAddingDropsTheRestorableOneKeepsItsPlace() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        await d.addAttachment(load: { pngData(2) })
        let ids = d.attachments.map(\.id)
        d.removeAttachment(id: ids[0])
        await d.addAttachment(load: { pngData(4) })
        XCTAssertNil(d.removed)
        XCTAssertEqual(d.attachmentSlots.first, .gone(ids[0]), "読み終えて足した時、外した場所は残るが戻せない")
        XCTAssertEqual(imagesInSlots(d), d.draft.imageIds)
        XCTAssertEqual(d.draft.images, [pngData(2), pngData(4)])
    }

    @MainActor func testPickingClearsGoneButKeepsTheRestorableOne() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        await d.addAttachment(load: { pngData(2) })
        await d.addAttachment(load: { pngData(3) })
        let ids = d.attachments.map(\.id)
        d.removeAttachment(id: ids[0])
        d.removeAttachment(id: ids[1])
        d.clearGone()
        XCTAssertEqual(d.attachmentSlots, [.restore(ids[1]), .image(ids[2])], "片付けは、外した場所だけ。戻せる1枚は残る")
    }

    @MainActor func testLockedQuestionKeepsOnlyTheDraftOrder() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        await d.addAttachment(load: { pngData(2) })
        await d.addAttachment(load: { pngData(3) })
        let ids = d.attachments.map(\.id)
        d.removeAttachment(id: ids[0])
        d.removeAttachment(id: ids[1])
        link.emit(.message(snapshot([decision("d1", extra: ["locked": .bool(true)])])))
        try await waitLine(#line) { d.locked }
        XCTAssertNil(d.removed)
        XCTAssertEqual(d.attachmentSlots, [.image(ids[2])], "鍵が掛かったら、外した場所は消え、下書きの並びだけ")
        d.restoreAttachment()
        XCTAssertEqual(d.draft.images, [pngData(3)], "解いても、戻せない")
    }

    @MainActor func testSentDraftMatchesTheSlotsAfterRemove() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        await d.addAttachment(load: { pngData(2) })
        await d.addAttachment(load: { pngData(3) })
        d.removeAttachment(id: try XCTUnwrap(d.attachments.first).id)
        XCTAssertEqual(imagesInSlots(d), d.draft.imageIds)
        d.answer(voiceBusy: false)
        try await waitLine(#line) { !answers(link).isEmpty }
        XCTAssertEqual(d.attachmentSlots, d.attachments.map { .image($0.id) }, "送った後は、下書きの並びだけ")
    }

    @MainActor func testReplacingTheDraftWithSameCountGivesNewIds() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        d.draft = Draft(images: [pngData(1), pngData(1)])
        let made = d.attachments.map(\.id)
        XCTAssertEqual(Set(made).count, 2, "作る時に渡した数だけ、別々の id（同じバイト列でも）")
        d.draft = Draft(images: [pngData(2)])
        let first = try XCTUnwrap(d.attachments.first).id
        XCTAssertFalse(made.contains(first), "作り直すと、前の id は残らない")
        d.draft = Draft(images: [pngData(3)])
        let second = try XCTUnwrap(d.attachments.first).id
        XCTAssertEqual(d.attachments.count, 1)
        XCTAssertNotEqual(first, second, "同じ枚数の別の画像に替えたら、古い id は残らない")
    }

    @MainActor func testCameraDeniedShowsMessageAndNextAcceptedAttachmentClearsIt() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        d.cameraDenied()
        XCTAssertEqual(d.attachmentError, "カメラが許可されていません。設定アプリで、ikesu のカメラを許可してください。")
        let png = pngData()
        await d.addAttachment(load: { png })
        XCTAssertNil(d.attachmentError, "次の添付を受け付けると消える")
        XCTAssertEqual(d.draft.images.count, 1)
    }

    @MainActor func testCameraDeniedOnPreviousDetailDoesNotShowOnCurrent() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1"), decision("d2")])
        let x = try openDetail(panel, "A~d1")
        panel.closeDetail()
        panel.open(id: "A~d2")
        let y = try XCTUnwrap(panel.detail)
        x.cameraDenied()
        XCTAssertNil(y.attachmentError, "前の詳細の文は、今の詳細に出ない")
    }

    @MainActor func testAttachmentFromPreviousDetailIsDroppedAndNotCountedAfterReopen() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1"), decision("d2")])
        _ = link
        let x = try openDetail(panel, "A~d1")
        let png = pngData()
        let held = HeldLoad()
        async let done: Void = x.addAttachment(load: { await held.load() })
        try await waitLine(#line) { held.isWaiting }
        XCTAssertTrue(x.attachmentLoading)
        panel.closeDetail()
        panel.open(id: "A~d2")
        let y = try XCTUnwrap(panel.detail)
        XCTAssertFalse(y.attachmentLoading)
        answerWithDefault(x)
        x.answer(voiceBusy: true)
        XCTAssertNil(app.ui.toast, "前の詳細からは、写真・声を待つ知らせも出さない")
        held.release(png)
        await done
        XCTAssertEqual(x.draft.images, [], "前の詳細の下書きに、読み終えた写真は付かない")
        XCTAssertEqual(app.answers.draft(for: "A~d1").images, [], "答えの下書きにも付かない")
        // A → B → A と戻った後に読み終えた写真も付かない（詳細の実体が違う）
        panel.closeDetail()
        panel.open(id: "A~d1")
        XCTAssertFalse(try XCTUnwrap(panel.detail).attachmentLoading)
        XCTAssertEqual(try XCTUnwrap(panel.detail).draft.images, [])
        XCTAssertFalse(try XCTUnwrap(panel.detail) === x)
    }

    @MainActor func testStaleAddAttachmentDoesNotCallLoad() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1"), decision("d2")])
        let x = try openDetail(panel, "A~d1")
        panel.closeDetail()
        panel.open(id: "A~d2")
        var called = 0
        await x.addAttachment(load: { called += 1; return pngData() })
        XCTAssertEqual(called, 0, "今の詳細でなければ、読まない（load も呼ばない）")
        XCTAssertEqual(try XCTUnwrap(panel.detail).draft.images, [])
        panel.closeDetail()
        panel.open(id: "A~d1")
        await x.addAttachment(load: { called += 1; return pngData() })
        XCTAssertEqual(called, 0, "開き直した後も、前の詳細は読まない")
    }

    @MainActor func testAnswerWhileLoadingShowsToastAndSendsNothing() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let held = HeldLoad()
        async let done: Void = d.addAttachment(load: { await held.load() })
        try await waitLine(#line) { held.isWaiting }
        XCTAssertTrue(d.attachmentLoading)
        answerWithDefault(d)
        answerWithDefault(d)
        XCTAssertEqual(app.ui.toast, "写真を読み込み終わってから送ってください")
        await settle()
        XCTAssertEqual(count(link, "answer"), 0)
        XCTAssertEqual(d.status, .idle, "送っていない")
        held.release(pngData())
        await done
        XCTAssertFalse(d.attachmentLoading)
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        XCTAssertEqual(answers(link)[0].array("images").count, 1, "読み終えた写真を含めて送る")
    }

    @MainActor func testTwoLoadsBothMustFinishBeforeAnswering() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let h1 = HeldLoad(), h2 = HeldLoad()
        async let a: Void = d.addAttachment(load: { await h1.load() })
        async let b: Void = d.addAttachment(load: { await h2.load() })
        try await waitLine(#line) { h1.isWaiting && h2.isWaiting }
        h1.release(pngData())
        try await waitLine(#line) { d.draft.images.count == 1 }
        XCTAssertTrue(d.attachmentLoading, "2つ目が終わるまでは、読み込み中")
        answerWithDefault(d)
        XCTAssertEqual(app.ui.toast, "写真を読み込み終わってから送ってください")
        h2.release(nil)
        _ = await (a, b)
        XCTAssertFalse(d.attachmentLoading)
        XCTAssertEqual(d.attachmentError, "画像を開けません")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
    }

    /// 開いている間に、コメントを書けない物になったら、書きかけのコメントと写真は回答に入れない（下書きには残り、書けるように戻れば、また入る）
    @MainActor func testAnswerLeavesOutHiddenCommentAndPhotos() async throws {
        for allowed in [false, true] {
            let (app, _, link, panel) = try await panelFixture([decision("d1")])
            let d = try openDetail(panel, "A~d1")
            d.toggle(option: "o2")
            d.draft.text = "書きかけ"
            await d.addAttachment(load: { pngData() })
            XCTAssertEqual(d.draft.images.count, 1, "前提: 写真が付いている")
            link.emit(.message(snapshot([decision("d1", allowText: false)])))
            try await waitLine(#line) { !d.allowText }
            if allowed {
                link.emit(.message(snapshot([decision("d1")])))
                try await waitLine(#line) { d.allowText }
            }
            XCTAssertEqual(d.draft.text, "書きかけ", "下書きには残す")
            answerWithDefault(d)
            try await waitLine(#line) { count(link, "answer") == 1 }
            let sent = answers(link)[0]
            XCTAssertEqual(sent.array("options"), [.string("o2")], "選んだ物は送る")
            XCTAssertEqual(sent.string("text"), allowed ? "書きかけ" : "", "書ける \(allowed)")
            XCTAssertEqual(sent.array("images").count, allowed ? 1 : 0, "書ける \(allowed)")
            _ = app
        }
    }

    /// 写真を読んでいる間に、コメントを書けない物になったら、読み終えた写真を足さない
    @MainActor func testPhotoLoadedAfterCommentClosedIsDropped() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let held = HeldLoad()
        async let done: Void = d.addAttachment(load: { await held.load() })
        try await waitLine(#line) { held.isWaiting }
        link.emit(.message(snapshot([decision("d1", allowText: false)])))
        try await waitLine(#line) { !d.allowText }
        held.release(pngData())
        await done
        XCTAssertEqual(d.draft.images, [], "見えない添付を作らない")
        XCTAssertFalse(d.attachmentLoading, "読み込み中は解ける")
        XCTAssertNil(d.attachmentError)
    }

    /// 開いている詳細が、コメントを書けない物になったら、録音の持ち主へ知らせる。書けるまま・ほかの判断待ちの変化・閲覧のみでは、知らせない
    @MainActor func testCommentClosedIsToldOnlyForTheOpenDetail() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1"), decision("d2")])
        let spy = DetailSpy()
        app.register(detail: spy)
        _ = try openDetail(panel, "A~d1")
        link.emit(.message(snapshot([decision("d1"), decision("d2", allowText: false)])))
        try await waitLine(#line) { app.store.items.contains { !$0.raw.bool("allow_text") } }
        await settle()
        XCTAssertEqual(spy.closed, [], "ほかの判断待ちの変化では知らせない")
        link.emit(.message(snapshot([decision("d1", allowText: false), decision("d2")])))
        try await waitLine(#line) { !spy.closed.isEmpty }
        XCTAssertEqual(Set(spy.closed), ["A~d1"])
        XCTAssertEqual(panel.detail?.decisionId, "A~d1", "詳細は開いたまま")
        XCTAssertEqual(spy.left, [])

        // 見出しだけになった時も知らせる
        link.emit(.message(snapshot([decision("d1"), decision("d2")])))
        try await waitLine(#line) { panel.detail?.allowText == true }
        spy.closed = []
        link.emit(.message(snapshot([decision("d1", extra: ["locked": .bool(true)]), decision("d2")])))
        try await waitLine(#line) { !spy.closed.isEmpty }
        XCTAssertEqual(Set(spy.closed), ["A~d1"])

        // 切れて閲覧のみになっただけでは、知らせない（録音は続ける）
        link.emit(.message(snapshot([decision("d1"), decision("d2")])))
        try await waitLine(#line) { panel.detail?.locked == false }
        spy.closed = []
        link.finish(LinkClose(kind: .other))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        await settle()
        XCTAssertEqual(spy.closed, [])
    }

    /// 写真を外したあと、同じ質問が鍵のかかった物になったら、外した1枚は残さない（鍵を解いても戻せない）。下書きの残りは、そのまま
    @MainActor func testLockingTheQuestionDropsTheRestorableOneAndUnlockDoesNotBringItBack() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData(1) })
        await d.addAttachment(load: { pngData(2) })
        d.removeAttachment(id: try XCTUnwrap(d.attachments.first).id)
        XCTAssertNotNil(d.removed)
        link.emit(.message(snapshot([decision("d1", extra: ["locked": .bool(true)])])))
        try await waitLine(#line) { d.locked }
        XCTAssertNil(d.removed, "鍵がかかったら、取り消しの1枚は残さない")
        link.emit(.message(snapshot([decision("d1")])))
        try await waitLine(#line) { !d.locked }
        d.restoreAttachment()
        XCTAssertEqual(d.attachments.count, 1, "鍵を解いても、外した1枚は戻せない")
        XCTAssertEqual(d.draft.images.count, 1, "下書きの残りは、そのまま")
    }

    @MainActor func testNilLoadThenAnswerSendsWithoutPhoto() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { nil })
        XCTAssertFalse(d.attachmentLoading)
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        XCTAssertEqual(answers(link)[0].array("images").count, 0)
    }

    @MainActor func testStoppedLoadThenReopenDoesNotAddPhoto() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let x = try openDetail(panel, "A~d1")
        let held = HeldLoad()
        async let done: Void = x.addAttachment(load: { await held.load() })
        try await waitLine(#line) { held.isWaiting }
        panel.closeDetail(); panel.open(id: "A~d1")
        let again = try XCTUnwrap(panel.detail)
        XCTAssertFalse(again.attachmentLoading, "閉じ直せば、読み込み中は無くなる")
        held.release(pngData())
        await done
        XCTAssertEqual(again.draft.images, [], "後から返っても、添付は増えない")
        XCTAssertFalse(again.attachmentLoading)
    }

    @MainActor func testTransportLostKeepsLoadingAndAddsPhoto() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let held = HeldLoad()
        async let done: Void = d.addAttachment(load: { await held.load() })
        try await waitLine(#line) { held.isWaiting }
        app.sweepers.forEach { $0.sweep(.transportLost(source: "A")) }   // ① 通信断
        held.release(pngData())
        await done
        XCTAssertEqual(d.draft.images.count, 1, "通信が切れても、読み終えた写真は下書きに付く")
        XCTAssertNotNil(panel.detail)
    }

    @MainActor func testSelectingAfterTurningReadOnlyStillAddsPhoto() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let held = HeldLoad()
        async let done: Void = d.addAttachment(load: { await held.load() })
        try await waitLine(#line) { held.isWaiting }
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        held.release(pngData())
        await done
        XCTAssertEqual(d.draft.images.count, 1, "選んでいる間に閲覧のみになっても、選んだ写真は足す")
        XCTAssertFalse(d.canAddImage, "閲覧のみの間は、写真を選び始められない（画面の側で見る）")
    }

    @MainActor func testSwitchingMachineWhileLoadingStillAddsPhoto() async throws {
        let (app, w) = startedApp()
        _ = try await addOperable(app, w, machineOf("A"))
        _ = try await addOperable(app, w, machineOf("B"))
        let link = w.links.made[0]
        link.emit(.message(snapshot([decision("a1")])))
        try await waitLine(#line) { app.store.items.count == 1 }
        let panel = DecisionsPanelModel(app: app)
        app.selectMachine(id: "A")
        let d = try openDetail(panel, "A~a1")
        let held = HeldLoad()
        async let done: Void = d.addAttachment(load: { await held.load() })
        try await waitLine(#line) { held.isWaiting }
        app.selectMachine(id: "B")
        held.release(pngData())
        await done
        XCTAssertEqual(d.draft.images.count, 1, "端末で見る PC を替えただけなら、詳細は続く")
    }

    @MainActor func testMachineLockWhileLoadingDropsPhotoOnlyForThatDetail() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let held = HeldLoad()
        async let done: Void = d.addAttachment(load: { await held.load() })
        try await waitLine(#line) { held.isWaiting }
        app.connections.lock(source: "A", reason: .operateExpired)   // ② 詳細は閉じる
        try await waitLine(#line) { panel.detail == nil }
        held.release(pngData())
        await done
        XCTAssertEqual(d.draft.images, [], "閉じた詳細には付かない")
    }

    // MARK: メディア（行・取得・置き場）

    @MainActor func testMediaRowsShownFromBodyPathWhenNoMediaItems() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1", extra: ["body": .string("画像は /tmp/shot.png です")])])
        let d = try openDetail(panel, "A~d1")
        XCTAssertEqual(d.mediaRows.map(\.name), ["shot.png"])
    }

    @MainActor func testMediaRowsFromMediaItemsAndLockedHidesThem() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1", media: [mediaItem("m0", name: "x.png")])])
        let d = try openDetail(panel, "A~d1")
        XCTAssertEqual(d.mediaRows.map(\.name), ["x.png"])
        app.connections.lock(source: "A", reason: .operateExpired)
        try await waitLine(#line) { d.locked }
        XCTAssertEqual(d.mediaRows, [], "鍵がかかっている間は、メディアの行を出さない")
    }

    @MainActor func testFetchStartsOneMediaFetchWithDecisionLocator() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1", media: [mediaItem("m0")])])
        let d = try openDetail(panel, "A~d1")
        d.fetch(row: try XCTUnwrap(d.mediaRows.first))
        try await waitLine(#line) { count(link, "media_fetch") == 1 }
        let sent = try XCTUnwrap(link.sent.first { $0.string("type") == "media_fetch" })
        XCTAssertEqual(sent.string("decision_id"), "d1", "判断待ちの remote id と、キー")
        XCTAssertEqual(sent.string("key"), "m0")
        XCTAssertEqual(app.media.state.originDecisionId, "A~d1")
    }

    @MainActor func testFetchRefusedWhileDisconnectedShowsToast() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1", media: [mediaItem("m0")])])
        let d = try openDetail(panel, "A~d1")
        link.finish(LinkClose(kind: .timeout))   // 切れても詳細は開いたまま（鍵がかかった時は、詳細が閉じる）
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        d.fetch(row: MediaRow(id: "m0", name: "x.png", kind: .image, locator: .decision(remoteId: "d1", key: "m0"), remaining: nil))
        XCTAssertEqual(app.ui.toast, "顔・指紋で開いて接続中にすると取得できます")
        XCTAssertEqual(count(link, "media_fetch"), 0)
        XCTAssertEqual(app.media.state, .idle)
    }

    @MainActor func testFetchFromReadOnlyWithCachedFileOpensDone() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1", media: [mediaItem("m0")])])
        let d = try openDetail(panel, "A~d1")
        // 置き場に、この行の取得元の物を入れておく（閲覧のみ・操作できない間でも、開ける）
        let cid = SecureMediaStore.cacheId(source: "A", key: "d\u{0}d1\u{0}m0")
        let handle = try app.mediaStore.openTemp(for: cid)
        handle.handle.write(Data([1, 2, 3]))
        try handle.handle.close()
        _ = try app.mediaStore.commit(id: cid, name: "x.png", mime: "image/png", kind: "image")
        link.finish(LinkClose(kind: .timeout))   // 閲覧のみ（本文は残り、操作はできない）
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        d.fetch(row: MediaRow(id: "m0", name: "x.png", kind: .image, locator: .decision(remoteId: "d1", key: "m0"), remaining: nil))
        guard case .done = app.media.state else { return XCTFail("置き場にあれば、閲覧のみでも開く") }
    }

    @MainActor func testOtherDecisionSameKeyRowHasNoRemainingTime() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1", media: [mediaItem("m0")]), decision("d2", media: [mediaItem("m0")])])
        let cid = SecureMediaStore.cacheId(source: "A", key: "d\u{0}d1\u{0}m0")
        let handle = try app.mediaStore.openTemp(for: cid)
        handle.handle.write(Data([1]))
        try handle.handle.close()
        _ = try app.mediaStore.commit(id: cid, name: "x.png", mime: "image/png", kind: "image")
        let d1 = try openDetail(panel, "A~d1")
        XCTAssertNotNil(d1.mediaRows.first?.remaining, "d1 の取得元は置き場にある")
        let d2 = try openDetail(panel, "A~d2")
        XCTAssertNil(d2.mediaRows.first?.remaining, "同じキーでも判断待ちが違えば、残り時間は出ない")
    }

    @MainActor func testOtherPCLockKeepsFetchOfThisDetail() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        _ = try await addOperable(app, w, machineOf("B"))
        a.emit(.message(snapshot([decision("a1", media: [mediaItem("m0")])])))
        try await waitLine(#line) { app.store.items.count == 1 }
        let panel = DecisionsPanelModel(app: app)
        let d = try openDetail(panel, "A~a1")
        d.fetch(row: try XCTUnwrap(d.mediaRows.first))
        try await waitLine(#line) { app.media.state.isFetching }
        let before = app.media.state
        app.connections.lock(source: "B", reason: .operateExpired)   // ほかの PC の鍵
        await settle()
        XCTAssertEqual(app.media.state, before, "ほかの PC の鍵では、この詳細の取得は続く")
        XCTAssertNotNil(panel.detail)
    }

    // MARK: 鍵・閲覧のみ・今の詳細でない時に、何も変えない

    @MainActor func testConnectingMachineCountsAsNotConnectedInDetailParts() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1")])
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        app.connections.connectDisconnected()
        try await waitLine(#line) { w.links.made.count == 2 }
        XCTAssertEqual(app.connections.sources["A"]?.auth, .connecting, "つなぎ直しの途中（握手の前）")
        let d = try openDetail(panel, "A~d1")
        XCTAssertTrue(d.parts.contains(.readOnlyBanner(connected: false)), "つなぎ中は、つながっていないと見る")
        XCTAssertFalse(d.parts.contains(.readOnlyBanner(connected: true)))
    }

    /// U4: 閲覧のみ（①の後）で、送らずに残した下書きがあれば、閲覧のみの文の下に1行を出す（同じ文を、1回の表示で1つだけ）
    /// 壊し方: draftKeptNote の readOnly の条件を外すと、つながっている間の詳細にも出て落ちる
    @MainActor func testReadOnlyWithUnsentDraftShowsKeptNote() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        var written = Draft()
        written.text = "書きかけ"
        d.draft = written
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        XCTAssertEqual(d.draftKeptNote, "書きかけの回答は残っています。つながって認証すると、続きから答えられます", "切れていて、下書きが残っている")
        XCTAssertNil(d.answerStateNote, "回答の状態の文は出ていない（同時に1つ）")
    }

    /// U4: 切れている → つながった（認証待ち）で、文が替わる（上の「再接続しました」「回線が切れています」と同じ分け方）
    @MainActor func testKeptNoteChangesWhenTheMachineIsConnectedAgain() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        var written = Draft()
        written.text = "書きかけ"
        d.draft = written
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        XCTAssertEqual(d.draftKeptNote, "書きかけの回答は残っています。つながって認証すると、続きから答えられます", "切れている")
        app.connections.connectDisconnected()
        try await waitLine(#line) { w.links.made.count == 2 }
        w.links.made[1].emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitLine(#line) { [.headingsOnly, .awaitingOperateOK].contains(app.connections.sources["A"]?.auth) }
        XCTAssertEqual(d.draftKeptNote, "書きかけの回答は残っています。顔・指紋で操作を再開すると、続きから答えられます", "つながった（認証待ち）")
        XCTAssertTrue(d.parts.contains(.readOnlyBanner(connected: true)), "（前提）上の帯は「再接続しました」")
    }

    /// U4: 送信中の回答が鍵で止まり、認証すると、同じ回答が1回だけ送り直される。書きかけを捨てた質問が無いので、知らせは出ない
    @MainActor func testLockedSendingAnswerResentOnceAfterAuthWithoutNotice() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        await uncovered(app)   // 知らせが見える状態で試す（覆いの中では、誤った知らせも抑えられて通ってしまう）
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("operate_expired")))   // 鍵がかかる（本物の道）
        try await waitLine(#line) { app.answers.status(for: "A~d1") == .awaitingReconnect }
        XCTAssertTrue(app.coordinator.draftsDropped.isEmpty, "書きかけを捨てた質問が無いので、印は付かない")
        let operatesBefore = link.sent.filter { $0.string("type") == "operate" }.count
        app.unlockTapped()
        try await waitLine(#line) { link.sent.filter { $0.string("type") == "operate" }.count > operatesBefore }
        link.emit(.message(jmsg("operate_ok")))   // 認証の後
        try await waitLine(#line) { count(link, "answer") == 2 }
        XCTAssertFalse(app.ui.toast?.contains("安全のため、書きかけの回答と添付を消しました") ?? false, "書きかけを捨てた質問が無いので、知らせは出ない")
        XCTAssertEqual(count(link, "answer"), 2, "送り直しは1回（元の1通と合わせて2通）")
        XCTAssertEqual(answers(link).first, answers(link).last, "送り直したのは、同じ回答の中身")
    }

    /// U4: 送信中の回答が鍵で止まり、同じ PC に書きかけの別の質問もある → 認証で、知らせは1回出て、送り直しも1回
    @MainActor func testLockedSendingAnswerWithAnotherDraftResendsOnceAndNotifies() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1"), decision("d2")])
        await uncovered(app)
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        var written = Draft()
        written.text = "別の書きかけ"
        app.answers.setDraft(written, for: "A~d2")
        link.emit(.message(jmsg("operate_expired")))
        try await waitLine(#line) { app.answers.status(for: "A~d1") == .awaitingReconnect }
        let operatesBefore = link.sent.filter { $0.string("type") == "operate" }.count
        app.unlockTapped()
        try await waitLine(#line) { link.sent.filter { $0.string("type") == "operate" }.count > operatesBefore }
        link.emit(.message(jmsg("operate_ok")))
        try await waitLine(#line) { app.ui.toast?.contains("安全のため、書きかけの回答と添付を消しました") == true }   // 直前の知らせと並ぶことがある
        try await waitLine(#line) { count(link, "answer") == 2 }
        XCTAssertEqual(count(link, "answer"), 2, "送り直しは1回")
    }

    /// U4: ③（裏へ回る）で書きかけを捨てた PC は、前面へ戻った時点では知らせず、認証の後に1回出る
    @MainActor func testBackgroundSweepNotifiesOnlyAfterAuthOnForeground() async throws {
        let (app, w, _, panel) = try await panelFixture([decision("d1")])
        await uncovered(app)
        let d = try openDetail(panel, "A~d1")
        var written = Draft()
        written.text = "書きかけ"
        d.draft = written
        await app.lifecycle.phaseChanged(.background)   // ③（全部の片付け）
        XCTAssertEqual(app.coordinator.draftsDropped, ["A"], "裏へ回って、書きかけを捨てた PC に印が付く")
        await app.lifecycle.phaseChanged(.active)   // 前面へ戻る（まだ認証していない）
        XCTAssertNil(app.ui.toast, "認証の前は出ない")
        try await waitLine(#line) { w.links.made.count == 2 }
        let link2 = w.links.made[1]
        link2.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitLine(#line) { [.headingsOnly, .awaitingOperateOK].contains(app.connections.sources["A"]?.auth) }
        app.unlockTapped()
        try await waitLine(#line) { link2.sent.contains { $0.string("type") == "operate" } }
        link2.emit(.message(jmsg("operate_ok")))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .operable }
        XCTAssertEqual(app.ui.toast, "安全のため、書きかけの回答と添付を消しました", "認証の後に1回")
        XCTAssertTrue(app.coordinator.draftsDropped.isEmpty)
    }

    /// U4: 前面へ戻ったが、認証をやめた（操作できない）時は、知らせは出ないまま印が残る
    @MainActor func testBackgroundSweepKeepsMarkWhenNotAuthenticated() async throws {
        let (app, w, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        var written = Draft()
        written.text = "書きかけ"
        d.draft = written
        await app.lifecycle.phaseChanged(.background)
        w.key.signing.setOutcome(.cancelled)   // 認証を、利用者がやめた
        app.lifecycle.sceneAttached(capture: .inactive)
        await app.lifecycle.phaseChanged(.active)
        try await waitLine(#line) { w.links.made.count == 2 }
        let signed = w.key.signing.calls
        w.links.made[1].emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitLine(#line) {   // 認証の署名が呼ばれ、取り消しの処理まで終わった
            w.key.signing.calls == signed + 1 && !app.unlock.signing
        }
        XCTAssertNotEqual(app.connections.sources["A"]?.auth, .operable, "認証をやめたので、操作できない")
        XCTAssertNil(app.ui.toast, "認証しなかったので、知らせは出ない")
        XCTAssertEqual(app.coordinator.draftsDropped, ["A"], "印は残る")
    }

    /// U4（Astra 1回目 1）: 認証が通った後・snapshot の前は、閲覧のみでも「もう一度認証して」の文を出さない（何も出さない）
    /// 壊し方: draftKeptNote の !operable を外すと、この試験が落ちる
    @MainActor func testKeptNoteIsNilOnceOperableBeforeSnapshot() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        var written = Draft()
        written.text = "書きかけ"
        d.draft = written
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        XCTAssertNotNil(d.draftKeptNote, "（前提）切れている間は文が出る")
        XCTAssertFalse(d.showsResumeButton, "切れている間は、再開のボタンを出さない（今までどおり）")
        app.connections.connectDisconnected()
        try await waitLine(#line) { w.links.made.count == 2 }
        let link2 = w.links.made[1]
        link2.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitLine(#line) { [.headingsOnly, .awaitingOperateOK].contains(app.connections.sources["A"]?.auth) }
        XCTAssertTrue(d.showsResumeButton, "つながって認証が要る時は、再開のボタン")
        app.unlockTapped()
        try await waitLine(#line) { link2.sent.contains { $0.string("type") == "operate" } }
        link2.emit(.message(jmsg("operate_ok")))   // 認証が通った。snapshot はまだ
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .operable }
        XCTAssertNil(d.draftKeptNote, "認証済みなら、何も出さない（もう一度認証する文を出さない）")
        XCTAssertFalse(d.showsResumeButton, "認証が通った後は、押しても認証は始まらないので、再開のボタンを出さない")
    }

    /// U4（Astra 1回目 2）: 覆いの裏で操作できた時は知らせを出さず印を残し、覆いが外れた時に1回出して印を外す
    /// 壊し方: Lifecycle.applyCover の announceDroppedDrafts() の呼び出しを外すと、この試験が落ちる
    @MainActor func testDroppedNoticeWaitsBehindCoverUntilItLifts() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        var written = Draft()
        written.text = "書きかけ"
        d.draft = written
        // 鍵がかかる（②）で、書きかけを捨てる。知らせは、まだ覆いの中
        link.emit(.message(jmsg("operate_expired")))
        try await waitLine(#line) { app.coordinator.draftsDropped == ["A"] }
        app.lifecycle.sceneAttached(capture: .inactive)
        await app.lifecycle.phaseChanged(.inactive)   // 操作を覆う（前面のまま）
        let operatesBefore = link.sent.filter { $0.string("type") == "operate" }.count
        app.unlockTapped()
        try await waitLine(#line) { link.sent.filter { $0.string("type") == "operate" }.count > operatesBefore }
        link.emit(.message(jmsg("operate_ok")))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .operable }
        XCTAssertFalse(app.ui.toast?.contains("安全のため、書きかけの回答と添付を消しました") ?? false, "覆いの裏では出さない")
        XCTAssertEqual(app.coordinator.draftsDropped, ["A"], "印は残る")
        await app.lifecycle.phaseChanged(.active)   // 覆いが外れた
        XCTAssertEqual(app.ui.toast?.components(separatedBy: "安全のため、書きかけの回答と添付を消しました").count, 2, "見えたら1回出る")
        XCTAssertTrue(app.coordinator.draftsDropped.isEmpty, "出したら印は外れる")
    }

    /// U4: 失敗の後の下書き（回答の状態の文「書いた内容は残っています」が出ている）は、閲覧のみでも新しい文を出さない
    @MainActor func testFailedWithDraftReadOnlyKeepsOnlyTheStateNote() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("failed"), "message": .string("回答が空です")])))
        try await waitLine(#line) { app.ui.toast == "回答が空です" }
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        XCTAssertNil(d.draftKeptNote, "失敗の文が出ている時は、新しい文は出さない")
        XCTAssertEqual(d.answerStateNote, "書いた内容は残っています", "今の文はある")
    }

    /// U4: 閲覧のみでない（つながっていて、操作できる）詳細には、残した下書きの文を出さない
    @MainActor func testOperableDetailWithDraftShowsNoKeptNote() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        var written = Draft()
        written.text = "書きかけ"
        d.draft = written
        XCTAssertNil(d.draftKeptNote, "閲覧のみでなければ出さない")
    }

    @MainActor func testReadOnlyItemIsNotEditableEvenWhenOperableBeforeSnapshot() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1")])
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        app.connections.connectDisconnected()
        try await waitLine(#line) { w.links.made.count == 2 }
        let link2 = w.links.made[1]
        link2.emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitLine(#line) { [.headingsOnly, .awaitingOperateOK].contains(app.connections.sources["A"]?.auth) }
        app.unlockTapped()
        try await waitLine(#line) { link2.sent.contains { $0.string("type") == "operate" } }
        link2.emit(.message(jmsg("operate_ok")))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .operable }
        // 操作できる。でも snapshot がまだなので、残した本文は閲覧のみのまま
        let d = try openDetail(panel, "A~d1")
        XCTAssertFalse(d.locked, "本文は残っている")
        XCTAssertFalse(d.canEdit, "閲覧のみの項目は、操作できても編集できない")
        XCTAssertFalse(d.canAnswer)
        XCTAssertFalse(d.canLater)
        XCTAssertFalse(d.canStartVoice)
        XCTAssertFalse(d.canAddImage)
        d.toggle(option: "o1")
        XCTAssertEqual(d.draft.options, [], "閲覧のみの間は、選ぶと何も変わらない")
    }

    @MainActor func testToggleIgnoresOptionNotInDecision() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1"), decision("m1", multi: true)])
        let single = try openDetail(panel, "A~d1")
        single.toggle(option: "zzz")
        XCTAssertEqual(single.draft.options, [], "判断待ちに無い選択肢は、単一でも足さない")
        let multi = try openDetail(panel, "A~m1")
        multi.toggle(option: "zzz")
        XCTAssertEqual(multi.draft.options, [], "判断待ちに無い選択肢は、複数でも足さない")
    }

    @MainActor func testGroupRowTapRemembersTheChoiceItShows() async throws {
        let groupOptions: [JSONValue] = [
            .object(["id": .string("h1"), "label": .string("1"), "group": .string("hours"), "group_label": .string("時")]),
            .object(["id": .string("h2"), "label": .string("2"), "group": .string("hours"), "group_label": .string("時")]),
        ]
        let (_, _, _, panel) = try await panelFixture([decision("g1").replacingOptions(groupOptions)])
        let d = try openDetail(panel, "A~g1")
        d.toggle(option: "h2")
        XCTAssertEqual(d.draft.groupChoice["hours"], "h2", "押した選択肢を、その組の表示にも覚える")
        XCTAssertEqual(d.optionRows.first?.id, "h2", "行は押した物を出す")
    }

    /// 見た目が同じで文字の並びが違う選択肢は、別の物として選べて、両方が PC へ届く
    @MainActor func testOptionsDifferingOnlyInUnicodeFormAreSeparate() async throws {
        let composed = "\u{00E9}", combining = "e\u{0301}"
        let (_, _, link, panel) = try await panelFixture([decision("m1", options: [composed, combining], multi: true)])
        let d = try openDetail(panel, "A~m1")
        d.toggle(option: composed)
        d.toggle(option: combining)
        XCTAssertEqual(d.draft.options.map { Array($0.utf16) }, [Array(composed.utf16), Array(combining.utf16)])
        d.toggle(option: composed)
        XCTAssertEqual(d.draft.options.map { Array($0.utf16) }, [Array(combining.utf16)], "押した方だけが外れる")
        d.toggle(option: composed)
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        let sent = try XCTUnwrap(answers(link).first).array("options").map { value -> [UInt16] in
            if case .string(let id) = value { return Array(id.utf16) }
            return []
        }
        XCTAssertEqual(sent, [Array(composed.utf16), Array(combining.utf16)])
    }

    /// 見た目が同じ id の一方だけが組に入っている時は、押した方の組だけを見る
    @MainActor func testTapLooksUpTheExactOption() async throws {
        let composed = "\u{00E9}", combining = "e\u{0301}"
        let items: [JSONValue] = [
            .object(["id": .string(composed), "label": .string("1"), "group": .string("g"), "group_label": .string("組")]),
            .object(["id": .string("g2"), "label": .string("2"), "group": .string("g"), "group_label": .string("組")]),
            .object(["id": .string(combining), "label": .string("3")]),
        ]
        let (_, _, _, panel) = try await panelFixture([decision("m1", multi: true).replacingOptions(items)])
        let d = try openDetail(panel, "A~m1")
        d.toggle(option: "g2")
        d.toggle(option: combining)
        XCTAssertEqual(d.draft.options.map { Array($0.utf16) }, [Array("g2".utf16), Array(combining.utf16)], "組の選択は外れない")
        XCTAssertEqual(d.draft.groupChoice, ["g": "g2"])
    }

    /// 見た目が同じで文字の並びが違う組も、別の組として扱う
    @MainActor func testGroupsDifferingOnlyInUnicodeFormAreSeparate() async throws {
        let composed = "\u{00E9}", combining = "e\u{0301}"
        let groupOptions: [JSONValue] = [("a1", composed), ("a2", composed), ("b1", combining), ("b2", combining)].map {
            .object(["id": .string($0.0), "label": .string($0.0), "group": .string($0.1), "group_label": .string("組")])
        }
        let (_, _, _, panel) = try await panelFixture([decision("m1", multi: true).replacingOptions(groupOptions)])
        let d = try openDetail(panel, "A~m1")
        d.toggle(option: "a1")
        d.toggle(option: "b1")
        XCTAssertEqual(d.draft.options, ["a1", "b1"])
        d.choose(group: combining, option: "b2")
        XCTAssertEqual(d.draft.options, ["a1", "b2"])
        d.toggleGroup(composed)
        d.toggleGroup(combining)
        XCTAssertEqual(d.openGroup.map { Array($0.utf16) }, Array(combining.utf16), "別の組を開くと、そちらに替わる")
    }

    /// 見た目が同じで文字の並びが違う2つの組は、最後に選んだ物を別々に覚える（外した後の行は、それぞれが最後に選んだ物のまま。もう一度押すと、それが入る）
    @MainActor func testLastChoiceIsRememberedPerGroupDifferingOnlyInUnicodeForm() async throws {
        let composed = "\u{00E9}", combining = "e\u{0301}"
        let groupOptions: [JSONValue] = [("a1", composed), ("a2", composed), ("b1", combining), ("b2", combining)].map {
            .object(["id": .string($0.0), "label": .string($0.0), "group": .string($0.1), "group_label": .string("組")])
        }
        let (_, _, _, panel) = try await panelFixture([decision("m1", multi: true).replacingOptions(groupOptions)])
        let d = try openDetail(panel, "A~m1")
        d.choose(group: composed, option: "a2")
        d.choose(group: combining, option: "b2")
        d.toggle(option: "a2")   // 外す
        d.toggle(option: "b2")
        XCTAssertEqual(d.draft.options, [])
        XCTAssertEqual(d.optionRows.map(\.id), ["a2", "b2"], "行は、それぞれの組で最後に選んだ物")
        for row in d.optionRows { d.toggle(option: row.id) }
        XCTAssertEqual(d.draft.options, ["a2", "b2"])
    }

    /// その組に無い選択肢を渡しても、何も変えない（1つの組から2つを選んだ形にならない）。空の組の名前も同じ
    @MainActor func testChooseRejectsOptionOfAnotherGroup() async throws {
        let groupOptions: [JSONValue] = [("a1", "A"), ("a2", "A"), ("b1", "B"), ("b2", "B"), ("c", "")].map {
            .object(["id": .string($0.0), "label": .string($0.0), "group": .string($0.1), "group_label": .string($0.1)])
        }
        let (_, _, _, panel) = try await panelFixture([decision("m1", multi: true).replacingOptions(groupOptions)])
        let d = try openDetail(panel, "A~m1")
        d.toggle(option: "a1")
        d.toggle(option: "b1")
        d.toggleGroup("A")
        let before = d.draft
        d.choose(group: "A", option: "b2")
        d.choose(group: "", option: "c")
        d.choose(group: "無い組", option: "a2")
        XCTAssertEqual(d.draft, before)
        XCTAssertEqual(d.openGroup, "A", "開いた選択肢も、そのまま")
    }

    /// 送信中に一覧から消えた後に切れた: 送った時の中身は読めるが、操作できないので、どのボタンも押せない
    @MainActor func testSentContentAfterDisconnectAcceptsNoOperation() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1"), decision("d2")])
        app.setDecisionsShown(true)
        panel.open(id: "A~d1")
        let d = try XCTUnwrap(panel.detail)
        d.toggle(option: "o1")
        answerWithDefault(d)
        try await waitLine(#line) { answers(link).count == 1 }
        link.emit(.message(snapshot([decision("d2")])))
        try await waitLine(#line) { app.store.ids == ["A~d2"] }
        XCTAssertTrue(d.canLater, "つながっている間は押せる")
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        XCTAssertTrue(panel.detail === d)
        XCTAssertFalse(d.locked)
        XCTAssertFalse(d.canEdit || d.canAnswer || d.canLater || d.canStartVoice || d.canAddImage)
    }

    /// 選択肢が多くても、1回の操作が選択肢の数の2乗にならない
    @MainActor func testGroupTapStaysFastWithManyOptions() async throws {
        let count = 5_000
        let many: [JSONValue] = (0..<count).map { .object(["id": .string("s\($0)"), "label": .string("L")]) }
            + (0..<count).map { .object(["id": .string("g\($0)"), "label": .string("L"), "group": .string("big"), "group_label": .string("組")]) }
        let (_, _, _, panel) = try await panelFixture([decision("m1", multi: true).replacingOptions(many)])
        let d = try openDetail(panel, "A~m1")
        let singles = (0..<count).map { "s\($0)" }
        d.draft = Draft(options: singles)
        let started = cpuNow()
        d.toggle(option: "g1")
        d.choose(group: "big", option: "g2")
        let elapsed = cpuNow() - started
        XCTAssertEqual(d.draft.options, singles + ["g2"])
        XCTAssertLessThan(elapsed, .seconds(1))
    }

    @MainActor func testMultiGroupTapClearsWhenAnyMemberOfTheGroupIsChecked() async throws {
        // Android（MainActivity.kt の pick）: clear = toggle && checked。checked は組の中のどれかが選ばれているか
        let groupOptions: [JSONValue] = [
            .object(["id": .string("h1"), "label": .string("1"), "group": .string("hours"), "group_label": .string("時")]),
            .object(["id": .string("h2"), "label": .string("2"), "group": .string("hours"), "group_label": .string("時")]),
        ]
        let (_, _, _, panel) = try await panelFixture([decision("m1", multi: true).replacingOptions(groupOptions)])
        let d = try openDetail(panel, "A~m1")
        d.toggle(option: "h1")
        XCTAssertEqual(d.draft.options, ["h1"])
        d.toggle(option: "h2")
        XCTAssertEqual(d.draft.options, [], "組に選んだ物がある間に、組の別の物を押すと、外すだけで入れない")
        XCTAssertEqual(d.draft.groupChoice["hours"], "h2")
    }

    @MainActor func testChooseIsIgnoredWhileNotEditable() async throws {
        let groupOptions: [JSONValue] = [
            .object(["id": .string("h1"), "label": .string("1"), "group": .string("hours"), "group_label": .string("時")]),
            .object(["id": .string("h2"), "label": .string("2"), "group": .string("hours"), "group_label": .string("時")]),
        ]
        let (app, _, link, panel) = try await panelFixture([decision("g1").replacingOptions(groupOptions)])
        let d = try openDetail(panel, "A~g1")
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        d.choose(group: "hours", option: "h2")
        XCTAssertEqual(d.draft.options, [], "閲覧のみの間は、選んでも変わらない")
        XCTAssertNil(d.draft.groupChoice["hours"])
    }

    @MainActor func testChooseRejectsOptionNotInDecision() async throws {
        let groupOptions: [JSONValue] = [
            .object(["id": .string("h1"), "label": .string("1"), "group": .string("hours"), "group_label": .string("時")]),
            .object(["id": .string("h2"), "label": .string("2"), "group": .string("hours"), "group_label": .string("時")]),
        ]
        let (_, _, _, panel) = try await panelFixture([decision("g1").replacingOptions(groupOptions)])
        let d = try openDetail(panel, "A~g1")
        d.toggleGroup("hours")
        d.choose(group: "hours", option: "zzz")
        XCTAssertNil(d.draft.groupChoice["hours"], "判断待ちに無い選択肢は、選ばない")
        XCTAssertEqual(d.draft.options, [])
        XCTAssertEqual(d.openGroup, "hours", "選べなかったので、開いたままにする")
    }

    @MainActor func testRemoveAttachmentIsIgnoredWhileNotEditable() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData() })
        XCTAssertEqual(d.draft.images.count, 1)
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        d.removeAttachment(id: try XCTUnwrap(d.attachments.first).id)
        XCTAssertEqual(d.draft.images.count, 1, "閲覧のみの間は、外せない")
    }

    @MainActor func testCameraDeniedOnStaleDetailSetsNothing() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1"), decision("d2")])
        let stale = try openDetail(panel, "A~d1")
        let current = try openDetail(panel, "A~d2")
        stale.cameraDenied()
        XCTAssertNil(stale.attachmentError, "今の詳細でない物には、文を出さない")
        XCTAssertNil(current.attachmentError)
        current.cameraDenied()
        XCTAssertEqual(current.attachmentError, "カメラが許可されていません。設定アプリで、ikesu のカメラを許可してください。")
    }

    /// 空のまま2回押すと、失敗の回数が2になる（同じ文のままでも、押したことが分かる）。送った通は0
    @MainActor func testFailureNoticeCountsEveryStoppedEmptyPress() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        XCTAssertEqual(d.failureNotice, 0)
        d.answer(voiceBusy: false)
        d.answer(voiceBusy: false)
        await settle()
        XCTAssertEqual(d.failureNotice, 2)
        XCTAssertEqual(count(link, "answer"), 0)
    }

    /// 送れた回答は、失敗の回数を増やさない
    @MainActor func testFailureNoticeNotCountedWhenSent() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        XCTAssertEqual(d.failureNotice, 0)
    }

    /// つながっていない間の押下は、送らず、失敗の回数も増やさない（操作できない時は、押せない物として何もしない）
    @MainActor func testFailureNoticeNotCountedWhileDisconnected() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        d.answer(voiceBusy: false)
        await settle()
        XCTAssertEqual(d.failureNotice, 0)
        XCTAssertEqual(count(link, "answer"), 0)
    }

    @MainActor func testAnswerWithUnknownWhileNotOperableSaysNothing() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        let seq = lastSequence(link)
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seq), "status": .string("unknown"), "message": .string("保存結果を確認できません")])))
        try await waitLine(#line) { d.status == .unknown(sequence: seq) }
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        let before = app.ui.toast
        answerWithDefault(d)   // つながっていないので、何も送らず、知らせも出さない
        await settle()
        XCTAssertEqual(app.ui.toast, before, "保存状態の確認は、押せない間は知らせも出さない")
        XCTAssertEqual(count(link, "answer"), 1)
        XCTAssertEqual(d.status, .unknown(sequence: seq))
    }

    @MainActor func testLaterIsIgnoredAfterAnswered() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { d.status == .answered }
        d.later()
        await settle()
        XCTAssertEqual(count(link, "later"), 0, "回答し終えた判断待ちに、あとでは送らない")
        XCTAssertNotNil(panel.detail)
        XCTAssertEqual(app.store.items.count, 1)
    }

    @MainActor func testOpenSettingsClosesDetailEvenWhenPanelWasNotShown() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1")])
        let spy = DetailSpy()
        app.register(detail: spy)
        _ = try openDetail(panel, "A~d1")
        panel.openSettings()
        XCTAssertNil(panel.detail, "設定へ移るとき、詳細は必ず閉じる")
        XCTAssertEqual(spy.left, ["A~d1"], "離れたことは1回だけ伝える")
        XCTAssertTrue(app.ui.showSettings)
    }

    @MainActor func testAnsweredHereWaitsForOtherPendingAnswers() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1"), decision("d2")])
        app.setDecisionsShown(true)
        let d1 = try openDetail(panel, "A~d1")
        answerWithDefault(d1)
        try await waitLine(#line) { count(link, "answer") == 1 }
        let d2 = try openDetail(panel, "A~d2")
        answerWithDefault(d2)
        try await waitLine(#line) { count(link, "answer") == 2 }
        link.emit(.message(snapshot([])))   // 両方とも一覧から消える（送った時の中身は残る）
        try await waitLine(#line) { app.store.items.isEmpty }
        let first = answers(link)[0].string("sequence"), second = answers(link)[1].string("sequence")
        link.emit(.message(jmsg("answer_result", ["sequence": .string(first), "status": .string("answered")])))
        try await waitLine(#line) { app.answers.pendingCount == 1 }
        await settle()
        XCTAssertTrue(app.ui.showDecisions, "まだ送信待ちが1つある間は、パネルを閉じない")
        link.emit(.message(jmsg("answer_result", ["sequence": .string(second), "status": .string("answered")])))
        try await waitLine(#line) { app.ui.showDecisions == false }
    }

    @MainActor func testMachineSweepClosesDetailWithoutDetailLeftNotice() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1")])
        let spy = DetailSpy()
        app.register(detail: spy)
        _ = try openDetail(panel, "A~d1")
        panel.sweep(.machine(source: "A", reason: .operateExpired))
        XCTAssertNil(panel.detail)
        XCTAssertEqual(spy.left, [], "片付けで閉じるときは、利用者の操作ではないので知らせない")
    }

    // MARK: 詳細の開き直し・送った時の中身・ほかの取得

    @MainActor func testSubmittedContentIsDroppedWhenKeyRebuildFailsAfterSnapshot() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1")])
        app.setDecisionsShown(true)
        let d = try openDetail(panel, "A~d1")
        d.toggle(option: "o2")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(snapshot([])))   // 回答の後で、判断待ちが無い snapshot
        try await waitLine(#line) { app.store.items.isEmpty }
        await settle()
        XCTAssertNotNil(panel.detail, "送った時の中身を、結果が来るまで出す")
        XCTAssertNotNil(app.answers.submittedDecision(for: "A~d1"))
        link.finish(LinkClose(kind: .timeout))   // 切れる
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        await settle()
        XCTAssertNotNil(panel.detail, "切れても、詳細は開いたまま")
        w.links.makeError = FakeFailure()   // つなぎ直しの LINK を作れない
        app.connections.connectDisconnected()
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertNil(app.answers.submittedDecision(for: "A~d1"), "送った時の中身も残らない")
        XCTAssertEqual(app.answers.pendingCount, 0, "送信待ちも残らない")
    }

    @MainActor func testRefusedRowDoesNotCancelFetchAlreadyRunning() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1", media: [mediaItem("m0"), mediaItem("m1")])])
        let d = try openDetail(panel, "A~d1")
        d.fetch(row: try XCTUnwrap(d.mediaRows.first))
        try await waitLine(#line) { app.media.state.isFetching }
        link.finish(LinkClose(kind: .timeout))   // 開けない状態にする（閲覧のみ）
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        let before = app.media.state
        d.fetch(row: try XCTUnwrap(d.mediaRows.last))   // 開けない行を押す
        await settle()
        XCTAssertEqual(app.ui.toast, "顔・指紋で開いて接続中にすると取得できます")
        XCTAssertEqual(app.media.state, before, "開けなかった行は、ほかの取得を止めない")
        XCTAssertEqual(count(link, "media_fetch"), 1, "送ったのは最初の1つだけ")
    }

    @MainActor func testPhotoOnlyAnswerSendsOneAnswer() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        await d.addAttachment(load: { pngData() })
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        XCTAssertEqual(answers(link).last?.array("options"), [], "選ばずに写真だけでも1通")
    }

    @MainActor func testPhotoOfOpenedFromAnotherDecisionIsNotAttached() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1"), decision("d2")])
        let d1 = try openDetail(panel, "A~d1")
        let held = HeldLoad()
        async let done: Void = d1.addAttachment(load: { await held.load() })
        try await waitLine(#line) { held.isWaiting }
        let d2 = try openDetail(panel, "A~d2")   // 読み込み中に、別の判断待ちへ移る
        held.release(pngData())
        await done
        XCTAssertEqual(d1.draft.images.count, 0, "読み終えた写真は、移った先にも前にも付かない")
        XCTAssertEqual(d2.draft.images.count, 0)
    }

    @MainActor func testPhotoIsNotAttachedAfterBackAndForthOrReopen() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1"), decision("d2")])
        let d1 = try openDetail(panel, "A~d1")
        let held = HeldLoad()
        async let done: Void = d1.addAttachment(load: { await held.load() })
        try await waitLine(#line) { held.isWaiting }
        _ = try openDetail(panel, "A~d2")   // d1 → d2
        let d1again = try openDetail(panel, "A~d1")   // → d1（開き直し）
        XCTAssertFalse(d1 === d1again)
        held.release(pngData())
        await done
        XCTAssertEqual(d1.draft.images.count, 0)
        XCTAssertEqual(d1again.draft.images.count, 0, "戻った後に読み終えた写真も、今の詳細には付かない")
        XCTAssertFalse(d1again.attachmentLoading)
    }

    @MainActor func testOtherMachineLockKeepsPhotoOfThisDetail() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        _ = try await addOperable(app, w, machineOf("B"))
        a.emit(.message(snapshot([decision("a1")])))
        try await waitLine(#line) { app.store.items.count == 1 }
        let panel = DecisionsPanelModel(app: app)
        let d = try openDetail(panel, "A~a1")
        let held = HeldLoad()
        async let done: Void = d.addAttachment(load: { await held.load() })
        try await waitLine(#line) { held.isWaiting }
        app.connections.lock(source: "B", reason: .operateExpired)   // ほかの PC の鍵
        await settle()
        XCTAssertTrue(panel.detail === d, "ほかの PC の鍵では、この詳細は続く")
        held.release(pngData())
        await done
        XCTAssertEqual(d.draft.images.count, 1, "ほかの PC の鍵では、読み終えた写真は付く")
    }

    @MainActor func testVoiceBusyWhileLoadingShowsOnlyTheVoiceText() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let held = HeldLoad()
        async let done: Void = d.addAttachment(load: { await held.load() })
        try await waitLine(#line) { held.isWaiting }
        d.answer(voiceBusy: true)
        XCTAssertEqual(app.ui.toast, "話した内容を文字にし終わってから送ってください", "録音の文が先")
        XCTAssertEqual(count(link, "answer"), 0)
        held.release(pngData())
        await done
    }

    @MainActor func testLaterWorksWhilePhotoIsLoading() async throws {
        let (_, _, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let held = HeldLoad()
        async let done: Void = d.addAttachment(load: { await held.load() })
        try await waitLine(#line) { held.isWaiting }
        d.later()
        XCTAssertEqual(count(link, "later"), 1, "読み込み中でも、あとでは今までどおり送る")
        XCTAssertNil(panel.detail)
        held.release(pngData())
        await done
    }

    @MainActor func testSnapshotChangeKeepsOpenDetailAndItsDraft() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1"), decision("d2")])
        let d = try openDetail(panel, "A~d1")
        d.toggle(option: "o2")
        d.draft = Draft(options: d.draft.options, text: "コメント")
        link.emit(.message(snapshot([decision("d1", extra: ["title": .string("変わった題")]), decision("d2"), decision("d3")])))
        try await waitLine(#line) { app.store.items.count == 3 }
        await settle()
        XCTAssertTrue(panel.detail === d, "一覧が変わっても、開いている詳細は作り直さない")
        XCTAssertEqual(d.draft.options, ["o2"])
        XCTAssertEqual(d.draft.text, "コメント")
    }

    @MainActor func testBodyPCAndHeadingOnlyPCInOnePanel() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("A"))
        a.emit(.message(snapshot([decision("a1", extra: ["question_label": .string("どうしますか")])])))
        try await waitLine(#line) { app.store.items.count == 1 }
        let panel = DecisionsPanelModel(app: app)
        // A は切れて、本文を残したままつなぎ直す（認証はまだ）
        a.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        app.connections.connectDisconnected()
        try await waitLine(#line) { w.links.made.count == 2 }
        w.links.made[1].emit(.ready(handshakeHash: Data(repeating: 1, count: 64)))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .headingsOnly }
        // B は見出しだけで届く（B は本文を読めない）
        let b = try await addHandshaken(app, w, machineOf("B"))
        b.emit(.message(jmsg("notice", ["decisions": .array([.object(["id": .string("b1"), "title": .string("B の題"), "notify": .bool(true)])])])))
        try await waitLine(#line) { app.store.items.contains { $0.id == "B~b1" } }
        // 一覧: A の行は本文あり（question_label が入る）、B の行は見出しだけ
        let rows = panel.rows
        XCTAssertEqual(rows.first { $0.id == "A~a1" }?.locked, false)
        XCTAssertEqual(rows.first { $0.id == "A~a1" }?.questionLabel, "どうしますか")
        XCTAssertEqual(rows.first { $0.id == "B~b1" }?.locked, true)
        XCTAssertNil(rows.first { $0.id == "B~b1" }?.questionLabel)
        // 詳細: A は残した本文が出て、操作はできない。B は見出しだけ
        let da = try openDetail(panel, "A~a1")
        XCTAssertFalse(da.locked)
        XCTAssertFalse(da.canEdit)
        let db = try openDetail(panel, "B~b1")
        XCTAssertTrue(db.locked)
        XCTAssertEqual(db.parts.count, 3, "場所・見出し・鍵の注だけ")
        XCTAssertEqual(db.optionRows, [])
        // B が操作できても（snapshot はまだ）、B の詳細は見出しだけのまま
        app.unlockTapped()
        try await waitLine(#line) { b.sent.contains { $0.string("type") == "operate" } }
        b.emit(.message(jmsg("operate_ok")))
        try await waitLine(#line) { app.connections.sources["B"]?.auth == .operable }
        XCTAssertTrue(db.locked, "操作できても、本文が届くまでは見出しだけ")
        XCTAssertFalse(db.canEdit)
        XCTAssertFalse(da.locked, "A の残した本文は、そのまま")
    }

    @MainActor func testRefusedFirstPickKeepsItsTextWhenSecondIsAdded() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let h1 = HeldLoad(), h2 = HeldLoad()
        let big = Data(repeating: 0x41, count: Attachment.maxBytes + 1)
        async let p1: Void = d.addAttachment(load: { await h1.load() })
        async let p2: Void = d.addAttachment(load: { await h2.load() })
        try await waitLine(#line) { h1.isWaiting && h2.isWaiting }
        h1.release(big)   // 1枚目は上限を超えて断られる
        await p1
        XCTAssertEqual(d.attachmentError, "画像は1枚20MBまでです")
        h2.release(pngData())   // 2枚目は入る。1枚目の文はそのまま
        await p2
        XCTAssertEqual(d.draft.images.count, 1)
        XCTAssertEqual(d.attachmentError, "画像は1枚20MBまでです", "後から入った写真は、前の文を消さない")
    }

    // MARK: 送った時の中身・操作の番号

    @MainActor func testSubmittedDetailShowsSameContentAfterRemovedFromList() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1", extra: ["body": .string("本文")])])
        app.setDecisionsShown(true)
        let d = try openDetail(panel, "A~d1")
        d.toggle(option: "o2")
        let before = d.parts
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { app.store.items.isEmpty }
        await settle()
        XCTAssertNotNil(panel.detail)
        XCTAssertEqual(d.parts, before, "送った時の中身を出す")
        XCTAssertEqual(d.optionRows.map(\.id), ["o1", "o2", "o3"])
    }

    @MainActor func testOperateExpiredThenNoticeWithoutDecisionClosesAndKeepsPending() async throws {
        let (app, _, link, panel) = try await panelFixture([decision("d1")])
        app.setDecisionsShown(true)
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("operate_expired")))
        try await waitLine(#line) { panel.detail == nil }
        panel.open(id: "A~d1")
        XCTAssertNotNil(panel.detail)
        link.emit(.message(jmsg("notice", ["decisions": .array([])])))   // 見出しだけの知らせ（判断待ちは0件）
        try await waitLine(#line) { app.store.items.isEmpty }
        await settle()
        XCTAssertNil(panel.detail, "判断待ちが一覧から消え、送った時の中身も今は無い（閉じる）")
        XCTAssertEqual(app.answers.pendingCount, 1, "送信待ちは残る")
    }

    @MainActor func testSecondRoundDetailIsNewInstanceAfterClose() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let first = try openDetail(panel, "A~d1")
        panel.closeDetail()
        let second = try openDetail(panel, "A~d1")
        XCTAssertFalse(first === second, "閉じた後に開いたら、別の実体")
    }

    @MainActor func testPanelIsRegisteredOnceAsSweeperAndObserver() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1")])
        XCTAssertEqual(app.sweepers.filter { $0 === panel }.count, 1, "登録は init の1回だけ")
        XCTAssertEqual(app.decisionsObservers.filter { $0 === panel }.count, 1)
    }

    // MARK: 境界（大きい文字・上限）

    @MainActor func testLargeBodyPartsWithinOneSecond() async throws {
        let big = String(repeating: "あ", count: 1_000_000)   // 約 1 MB の本文
        let (_, _, _, panel) = try await panelFixture([decision("big", extra: ["body": .string(big)])])
        let d = try openDetail(panel, "A~big")
        let start = cpuNow()
        let parts = d.parts
        let elapsed = cpuNow() - start
        XCTAssertFalse(parts.isEmpty)
        XCTAssertLessThan(elapsed, .seconds(1), "1 MB の本文でも、中身を作るのは1秒以内")
    }

    // 1通の上限を超える回答は、送らず .failed にする（小さい上限での試験は IkesuLinkTests/AnswerLimitTests。ここでは、失敗の表示だけを見る: testAnswerFailedWithEmptyShowsPCTextAndNoSecondTry）

    // MARK: ベル（bellTapped）

    @MainActor func testBellWithNoDecisionShowsTheList() async throws {
        let (app, _, _, panel) = try await panelFixture([])
        panel.bellTapped()
        XCTAssertTrue(app.ui.showDecisions)
        XCTAssertNil(panel.detail, "0件は一覧（開く物が無い）")
    }

    @MainActor func testBellWithOneDecisionOpensItDirectly() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1")])
        panel.bellTapped()
        XCTAssertTrue(app.ui.showDecisions)
        XCTAssertEqual(panel.detail?.decisionId, "A~d1", "1件なら、その詳細を直に開く")
    }

    @MainActor func testBellWithTwoDecisionsShowsTheListOnly() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1"), decision("d2")])
        panel.bellTapped()
        XCTAssertTrue(app.ui.showDecisions)
        XCTAssertNil(panel.detail, "2件以上は一覧だけ（勝手に開かない）")
    }

    @MainActor func testBellWhileShowingHidesAndOpensNothing() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("d1")])
        app.setDecisionsShown(true)
        panel.bellTapped()
        XCTAssertFalse(app.ui.showDecisions, "出ている時のベルは閉じるだけ")
        XCTAssertNil(panel.detail, "閉じる時に、詳細を開かない")
    }

    @MainActor func testBellOnOneLockedDecisionOpensTheLockedDetail() async throws {
        let (app, w) = startedApp()
        let link = try await addHandshaken(app, w, machineOf("A"))
        link.emit(.message(jmsg("notice", ["decisions": .array([decision("d1")])])))
        try await waitLine(#line) { app.store.items.count == 1 }
        let panel = DecisionsPanelModel(app: app)
        panel.bellTapped()
        XCTAssertTrue(app.ui.showDecisions)
        XCTAssertEqual(panel.detail?.decisionId, "A~d1", "鍵のかかった1件も直に開く（中身は出さない表示）")
        XCTAssertEqual(panel.detail?.locked, true)
    }

    /// 押した後で、パネルを開く所で一覧を差し替える（id を押した時に読んでいれば、押した時の質問を開く。読み直すと、差し替えた別の質問を開いてしまう）
    @MainActor func testBellDoesNotRereadTheIdAfterThePanelOpens() async throws {
        let (app, _, _, panel) = try await panelFixture([decision("a")])
        let spy = ShowReplacesList()
        app.register(decisions: spy)
        // 差し替えは同じ場で行う（link.emit は後で届くので、開く判断より後になってしまう）
        spy.onShow = { app.store.applySnapshot(source: "A", machineName: "A", message: snapshot([decision("b")])) }
        panel.bellTapped()
        XCTAssertTrue(app.ui.showDecisions)
        XCTAssertNil(panel.detail, "押した時の A は、もう一覧に無い。差し替えた B も開かず、一覧を出す")
    }

    @MainActor func testAllowTextFalseHidesCommentVoiceAndAttachments() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1", allowText: false)])
        let d = try openDetail(panel, "A~d1")
        XCTAssertFalse(d.allowText)
        XCTAssertFalse(d.canStartVoice)
        XCTAssertFalse(d.canAddImage)
        XCTAssertTrue(d.canEdit, "選択肢は変えられる")
    }

    @MainActor func testMultiSelectAnswerLabelCountsSelections() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1", multi: true)])
        let d = try openDetail(panel, "A~d1")
        XCTAssertEqual(d.answerLabel, "回答する")
        d.toggle(option: "o1"); d.toggle(option: "o3")
        XCTAssertEqual(d.answerLabel, "回答する（2つ）")
        XCTAssertNotNil(d.multiSelectGuide, "複数選択は案内を出す")
    }

    @MainActor func testSingleSelectHasNoGuide() async throws {
        let (_, _, _, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        XCTAssertNil(d.multiSelectGuide, "単一選択は案内を出さない")
    }

    // MARK: 10分後（番号 7）。ボタンが呼ぶ remindTapped（V2・V4）

    /// PC へ出た通の種類（送信の数える種類。どれも0通であるべき時に使う）
    @MainActor private func pcSentCount(_ link: FakeLink) -> Int {
        ["answer", "later", "screen_input", "screen_file", "operate", "shown"].reduce(0) { $0 + count(link, $1) }
    }

    /// V2: 押す → prepare が1回・詳細が閉じない・PC へ出た通が0。送った後の答えは、待つ物として残す
    @MainActor func testV2RemindTappedPreparesOnceKeepsTheDetailAndSendsNothing() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        let before = pcSentCount(link)
        d.remindTapped()
        try await waitLine(#line) { w.reminders.calls.contains("prepare") }
        XCTAssertEqual(w.reminders.calls.filter { $0 == "prepare" }.count, 1, "押す → prepare は1回")
        XCTAssertTrue(panel.detail === d, "詳細は閉じない")
        XCTAssertTrue(app.reminders.asking, "聞いている間（まだ答えの無い prepare）")
        XCTAssertEqual(pcSentCount(link), before, "PC へ出た通は0")
        w.reminders.resolveAll()
    }

    /// V4: 替えた後の古い詳細（A の詳細を開いたまま B を開いた）からは、押しても prepare を呼ばない
    @MainActor func testV4RemindFromAnOldDetailAfterSwapPreparesNothing() async throws {
        let (_, w, _, panel) = try await panelFixture([decision("d1"), decision("d2")])
        let old = try openDetail(panel, "A~d1")
        _ = try openDetail(panel, "A~d2")
        XCTAssertFalse(old.isCurrent, "（前提）古い詳細は今の詳細ではない")
        old.remindTapped()
        await settleTasks()
        XCTAssertEqual(w.reminders.calls.filter { $0 == "prepare" }.count, 0, "古い詳細からは prepare を呼ばない")
    }

    /// V4: 鍵がかかった後は、押しても prepare を呼ばない
    @MainActor func testV4RemindWhileLockedPreparesNothing() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        link.emit(.message(jmsg("operate_expired")))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .headingsOnly }
        XCTAssertTrue(d.locked, "（前提）鍵がかかっている")
        d.remindTapped()
        await settleTasks()
        XCTAssertEqual(w.reminders.calls.filter { $0 == "prepare" }.count, 0, "鍵がかかった後は prepare を呼ばない")
    }

    /// V4: 回答済み（.answered）は、押しても prepare を呼ばない
    @MainActor func testV4RemindAfterAnsweredPreparesNothing() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { d.status == .answered }
        d.remindTapped()
        await settleTasks()
        XCTAssertEqual(w.reminders.calls.filter { $0 == "prepare" }.count, 0, "回答済みは prepare を呼ばない")
    }

    /// V4: 回答の送信中に、その質問の無い snapshot が届いた後は、押しても prepare を呼ばない（一覧から消えた質問）
    @MainActor func testV4RemindWhileSendingAfterSnapshotWithoutItPreparesNothing() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1"), decision("d2")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        XCTAssertEqual(d.status, .sending)
        link.emit(.message(snapshot([decision("d2")])))   // d1 の無い一覧（送信の結果はまだ）
        try await waitLine(#line) { !app.store.ids.contains("A~d1") }
        d.remindTapped()
        await settleTasks()
        XCTAssertEqual(w.reminders.calls.filter { $0 == "prepare" }.count, 0, "一覧から消えた質問には、予約しない")
    }

    /// V4: 「ほかの窓口で回答されました」の結果で、開いていた詳細は閉じる（巡回の決まり）。閉じた詳細からは、一覧にまだあっても prepare を呼ばない
    @MainActor func testV4RemindAfterAnsweredElsewhereClosesTheDetailAndPreparesNothing() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1"), decision("d2")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered_elsewhere")])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertTrue(app.store.ids.contains("A~d1"), "（前提）まだ一覧にある")
        XCTAssertFalse(d.isCurrent, "（前提）閉じた詳細は今の詳細ではない")
        d.remindTapped()
        await settleTasks()
        XCTAssertEqual(w.reminders.calls.filter { $0 == "prepare" }.count, 0, "閉じた詳細からは prepare を呼ばない")
    }

    /// 2: 送信 → その質問の無い一覧 → 通信が切れた: 一覧から消えた質問は、押せず、予約も出さない
    @MainActor func testCanRemindIsFalseAfterTheQuestionLeftTheListAndTheLinkDropped() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1"), decision("d2")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(snapshot([decision("d2")])))
        try await waitLine(#line) { !app.store.ids.contains("A~d1") }
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        XCTAssertFalse(d.canRemind, "一覧から消えた質問は、予約できない")
        d.remindTapped()
        await settleTasks()
        XCTAssertEqual(w.reminders.calls.filter { $0 == "prepare" }.count, 0, "prepare は0回")
    }

    /// 2: 通信が切れて閲覧のみになっても、一覧に残っている質問は押せて、予約できる
    @MainActor func testCanRemindWhileReadOnlyButStillListedPreparesOnce() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        XCTAssertTrue(d.canRemind, "閲覧のみでも、一覧に残っていれば押せる")
        d.remindTapped()
        try await waitLine(#line) { w.reminders.calls.filter { $0 == "prepare" }.count == 1 }
        w.reminders.resolveAll()
    }

    /// 2: 予約済みなら、通信が切れていても取り消せる（OS の予約も消える）
    @MainActor func testCancelingASetReminderWhileDisconnectedWorks() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        d.remindTapped()
        try await waitLine(#line) { w.reminders.calls.contains("prepare") }
        w.reminders.replyPrepare(0, .allowed(summaryOn: false))
        try await waitLine(#line) { w.reminders.calls.contains("add") }
        w.reminders.acceptAdd(0)
        w.reminders.replyAdd(0, true)
        try await waitLine(#line) { app.reminders.isSet(for: "A~d1") }
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        XCTAssertTrue(d.canRemind, "予約済みなら、切れていても取り消せる")
        d.remindTapped()
        try await waitLine(#line) { !app.reminders.isSet(for: "A~d1") }
        XCTAssertFalse(w.reminders.pending, "OS の予約も消える")
    }

    /// V4: 送信中（一覧にある）は、押せば prepare を1回呼ぶ
    @MainActor func testV4RemindWhileSendingPreparesOnce() async throws {
        let (_, w, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        XCTAssertEqual(d.status, .sending)
        d.remindTapped()
        try await waitLine(#line) { w.reminders.calls.filter { $0 == "prepare" }.count == 1 }
        XCTAssertEqual(w.reminders.calls.filter { $0 == "prepare" }.count, 1, "送信中（一覧にある）は押せる")
        w.reminders.resolveAll()
    }

    /// V4: 閲覧のみ（通信が切れた。一覧にはある）は、押せば prepare を1回呼ぶ
    @MainActor func testV4RemindWhileReadOnlyPreparesOnce() async throws {
        let (app, w, link, panel) = try await panelFixture([decision("d1")])
        let d = try openDetail(panel, "A~d1")
        link.finish(LinkClose(kind: .timeout))
        try await waitLine(#line) { app.connections.sources["A"]?.auth == .disconnected }
        XCTAssertFalse(d.canEdit, "（前提）閲覧のみ")
        d.remindTapped()
        try await waitLine(#line) { w.reminders.calls.filter { $0 == "prepare" }.count == 1 }
        XCTAssertEqual(w.reminders.calls.filter { $0 == "prepare" }.count, 1, "閲覧のみでも、押せば prepare を1回呼ぶ")
        w.reminders.resolveAll()
    }

    /// 押した後の Task（prepare を呼ぶ所）が走るまで待つ。「呼ばれない」の確かめの前に置く
    @MainActor private func settleTasks() async {
        for _ in 0..<100 { await Task.yield() }
    }
}

private extension MediaState {
    var isFetching: Bool { if case .fetching = self { return true } else { return false } }
    var originDecisionId: String? {
        switch self {
        case .idle: return nil
        case .fetching(let o, _, _), .done(let o, _, _, _, _), .startFailed(let o), .failed(let o, _): return o.decisionId
        }
    }
}

private extension JSONValue {
    /// 試験用: 判断待ちの options だけを差し替えた値
    func replacingOptions(_ options: [JSONValue]) -> JSONValue {
        guard case .object(var o) = self else { return self }
        o["options"] = .array(options)
        return .object(o)
    }
}

// MARK: U2: N件を順に見る（巡回）。計画 2.7 の「変えた後の、表の全部の順」を、1行1つの試験にする

@MainActor final class DecisionsTourTests: XCTestCase {
    /// A-later: 最後の B で戻る → 行から B を開く → 下書きを入れて「あとで」→ 残り0件の中断した巡回は消える（laterAccepted の片付け）
    @MainActor func testInterruptedTourWithNothingLeftIsDiscardedByLaterFromRow() async throws {
        let (app, _, _, panel) = try await fixture(2)
        panel.startTour()
        panel.detail?.later()
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        panel.backTapped(try XCTUnwrap(panel.detail))
        XCTAssertNotNil(panel.tour, "（前提）戻ったので、巡回は中断している（残りは B）")
        panel.open(id: "A~d2")
        app.answers.setDraft(Draft(text: "書き"), for: "A~d2")
        panel.detail?.later()
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertNil(panel.tour, "残りが0件なので、「あとで」で閉じた時に、中断した巡回は消える")
    }

    /// A-update: 中断した巡回の残り（B）が、一覧の更新で消える → 残り0件なので、巡回は消える（decisionsOrAnswersChanged の片付け）
    @MainActor func testInterruptedTourWithNothingLeftIsDiscardedByListUpdate() async throws {
        let (_, _, link, panel) = try await fixture(2)
        panel.startTour()
        panel.detail?.later()
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        panel.backTapped(try XCTUnwrap(panel.detail))
        XCTAssertNotNil(panel.tour, "（前提）戻ったので、巡回は中断している（残りは B）")
        link.emit(.message(snapshot([decision("d1")])))   // B（A~d2）だけが消える
        try await waitLine(#line) { panel.rows.count == 1 }
        XCTAssertNil(panel.tour, "残りが0件になったので、中断した巡回は消える")
    }

    /// A: 中断した巡回で、今の位置より後ろの候補が無くなったら（最後の B に下書きを入れて戻る）巡回は消える。下書きを消しても「続きを見る」は出ず、新しく「2件を順に見る」と数え直す
    @MainActor func testInterruptedTourWithNothingLeftIsDiscarded() async throws {
        let (app, _, _, panel) = try await fixture(2)
        panel.startTour()
        panel.detail?.later()
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        app.answers.setDraft(Draft(text: "書き"), for: "A~d2")
        panel.backTapped(try XCTUnwrap(panel.detail))
        XCTAssertNil(panel.tour, "残りの候補が無いので、中断中の巡回は消える")
        app.answers.setDraft(Draft(text: ""), for: "A~d2")
        XCTAssertEqual(panel.tourButton, .start(count: 2), "続きは出ず、新しく2件で数え直す")
    }

    /// B: 自分が答えた行（最後の B）を、一覧から開き直して、その行が消えたら、パネルも閉じる（U2 の前と同じ。閉じなくなるのを防ぐ）
    @MainActor func testReopenedOwnAnsweredRowClosesPanelWhenGone() async throws {
        let (app, _, link, panel) = try await fixture(2)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 2 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail == nil }
        link.emit(.message(snapshot([decision("d2")])))   // A~d1 だけ消える。A~d2 は一覧に残る
        try await waitLine(#line) { panel.rows.count == 1 }
        panel.open(id: "A~d2")   // 一覧に残った、自分が答えた行を開き直す
        XCTAssertEqual(panel.detail?.decisionId, "A~d2")
        XCTAssertTrue(app.ui.showDecisions)
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { panel.detail == nil }
        try await waitLine(#line) { !app.ui.showDecisions }
    }

    /// 位置は、開いている詳細が巡回の今の質問（ids[index]）の時だけ出す。巡回の外の質問が開いたら、違う数は出さない（読み上げの文も同じ）
    /// 壊し方: tourPosition の id の条件を外すと、「1 / 3」が出たまま落ちる
    @MainActor func testTourPositionOnlyWhenOpenIsCurrentTourItem() async throws {
        let (app, _, _, panel) = try await fixture(3)
        panel.startTour()
        XCTAssertEqual(panel.tourPositionText, "1 / 3", "（前提）今の質問の位置が出る")
        XCTAssertEqual(panel.tourPositionSpoken, "3件中 1件目", "読み上げは「N件中 M件目」")
        panel.open(id: app.store.items[2].id)   // 巡回の外の質問を、別の道で開く
        XCTAssertNil(panel.tourPositionText, "巡回の今の質問でない詳細には、位置を出さない")
        XCTAssertNil(panel.tourPositionSpoken, "読み上げの文も出さない")
    }
    /// n 件（A~d1…）を一覧に入れ、パネルを出す
    private func fixture(_ n: Int) async throws -> (AppModel, World, FakeLink, DecisionsPanelModel) {
        let (app, w, link, panel) = try await panelFixture((1...n).map { decision("d\($0)") })
        app.setDecisionsShown(true)
        return (app, w, link, panel)
    }

    /// 巡回の試験の中で、PC へ出た通の数（pcSentCount と同じ数え方）
    private func tourSentToPC(_ link: FakeLink) -> Int {
        ["answer", "later", "screen_input", "screen_file", "operate", "shown"].reduce(0) { $0 + count(link, $1) }
    }

    /// 巡回 (a): 1件目で「10分後」を押しても、詳細と巡回の位置は変わらず、PC へは何も出ない
    /// 「あとで」の読み上げの補足: 順に見ている間は「次へ進みます」、それ以外は「一覧に戻ります」
    @MainActor func testLaterHintSaysNextWhileTouringAndBackToListOtherwise() async throws {
        let (_, _, _, panel) = try await fixture(2)
        panel.open(id: "A~d1")
        XCTAssertEqual(panel.detail?.laterHint, "PC に伝えて一覧に戻ります", "（対照）順に見ていない時は、一覧に戻る")
        panel.startTour()
        XCTAssertEqual(panel.detail?.laterHint, "PC に伝えて次へ進みます", "順に見ている間は、次へ進む")
    }

    @MainActor func testTourRemindOnFirstItemKeepsDetailAndPosition() async throws {
        let (app, w, link, panel) = try await fixture(3)
        panel.startTour()
        let d = try XCTUnwrap(panel.detail)
        let before = tourSentToPC(link)
        d.remindTapped()
        try await waitLine(#line) { w.reminders.calls.contains("prepare") }
        w.reminders.replyPrepare(0, .allowed(summaryOn: false))
        try await waitLine(#line) { w.reminders.calls.contains("add") }
        w.reminders.acceptAdd(0)
        w.reminders.replyAdd(0, true)
        try await waitLine(#line) { app.reminders.isSet(for: "A~d1") }
        XCTAssertTrue(panel.detail === d, "詳細は同じまま")
        XCTAssertEqual(panel.tour?.index, 0, "巡回の位置は1件目のまま")
        XCTAssertEqual(panel.tour?.running, true, "巡回は走ったまま")
        XCTAssertEqual(tourSentToPC(link), before, "PC へは何も出ない")
    }

    /// 巡回 (b): 1件目に予約してから答えると、その予約は消え、巡回は2件目へ進む
    @MainActor func testTourRemindThenAnswerFirstEndsTheReminderAndOpensNext() async throws {
        let (app, w, link, panel) = try await fixture(3)
        panel.startTour()
        let d = try XCTUnwrap(panel.detail)
        d.remindTapped()
        try await waitLine(#line) { w.reminders.calls.contains("prepare") }
        w.reminders.replyPrepare(0, .allowed(summaryOn: false))
        try await waitLine(#line) { w.reminders.calls.contains("add") }
        w.reminders.acceptAdd(0)
        w.reminders.replyAdd(0, true)
        try await waitLine(#line) { app.reminders.isSet(for: "A~d1") }
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        XCTAssertFalse(app.reminders.isSet(for: "A~d1"), "答えた質問の予約は消える")
        XCTAssertEqual(panel.tour?.index, 1, "巡回は2件目へ")
        XCTAssertEqual(panel.tour?.running, true)
    }

    /// 巡回 (c): 巡回の途中で通知の「開く」が来ても、パネルが出ているので何も起きず、巡回も止まらない
    @MainActor func testTourOutsideOpenWhileShownChangesNothing() async throws {
        let (app, _, link, panel) = try await fixture(3)
        app.sceneAttached(capture: .inactive)        // 外から開く要求を受けられる状態（起動して、前面にいる）にしてから
        await app.scenePhaseChanged(.active)
        panel.startTour()
        let d = try XCTUnwrap(panel.detail)
        let tourBefore = panel.tour
        let before = tourSentToPC(link)
        app.requestDecisionsFromOutside()
        XCTAssertTrue(panel.detail === d, "詳細は同じまま")
        XCTAssertEqual(panel.tour, tourBefore, "巡回の位置と running は変わらない")
        XCTAssertTrue(app.ui.showDecisions, "パネルは出たまま")
        XCTAssertEqual(tourSentToPC(link), before, "PC へは何も出ない")
    }

    // 各順の試験（表の行の順）

    /// A 送信 → A の無い一覧 → A 成功: B が開く
    @MainActor func testTourOrderSendThenRemovedThenSuccessOpensNext() async throws {
        let (_, _, link, panel) = try await fixture(3)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(snapshot([decision("d2"), decision("d3")])))
        try await waitLine(#line) { panel.rows.count == 2 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        XCTAssertEqual(panel.tour?.index, 1)
        XCTAssertEqual(panel.tour?.running, true)
    }

    /// A 送信 → A 成功 → A の無い一覧: B が開いたまま
    @MainActor func testTourOrderSendThenSuccessThenRemovedKeepsNext() async throws {
        let (_, _, link, panel) = try await fixture(3)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        link.emit(.message(snapshot([decision("d2"), decision("d3")])))
        try await waitLine(#line) { panel.rows.count == 2 }
        XCTAssertEqual(panel.detail?.decisionId, "A~d2", "A が一覧から消えても、B は開いたまま")
    }

    /// A 送信 → あとで → B → A 成功: 今の位置（B）は動かない
    @MainActor func testTourOrderLaterThenEarlierSuccessKeepsPosition() async throws {
        let (app, _, link, panel) = try await fixture(3)
        panel.startTour()
        let d1 = try XCTUnwrap(panel.detail)
        answerWithDefault(d1)
        try await waitLine(#line) { count(link, "answer") == 1 }
        d1.later()
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { app.answers.status(for: "A~d1") == .answered }
        XCTAssertEqual(panel.detail?.decisionId, "A~d2", "前の質問の成功では進まない")
        XCTAssertEqual(panel.tour?.index, 1)
    }

    /// A 成功 → B → B がほかで消滅: 一覧に留まる（残りが0でも閉じない）
    @MainActor func testTourOrderSuccessThenNextRemovedElsewhereStaysOpen() async throws {
        let (app, _, link, panel) = try await fixture(2)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertTrue(panel.closeHeld)
        XCTAssertTrue(app.ui.showDecisions, "残りが0でも、閉じない")
    }

    /// A 送信 → あとで → A 成功 → B 消滅: 同じく一覧に留まる
    @MainActor func testTourOrderLaterThenEarlierSuccessThenNextRemovedStaysOpen() async throws {
        let (app, _, link, panel) = try await fixture(2)
        panel.startTour()
        let d1 = try XCTUnwrap(panel.detail)
        answerWithDefault(d1)
        try await waitLine(#line) { count(link, "answer") == 1 }
        d1.later()
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { app.answers.status(for: "A~d1") == .answered }
        link.emit(.message(snapshot([decision("d1")])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertTrue(app.ui.showDecisions)
    }

    /// A 送信 → あとで → B 消滅 → A 成功、残り0: B の消滅で一覧に留まり、A の成功（今の詳細ではない）は閉じる判定を下ろさない
    @MainActor func testTourOrderNextRemovedThenEarlierSuccessWithNothingLeftStaysOpen() async throws {
        let (app, _, link, panel) = try await fixture(2)
        panel.startTour()
        let d1 = try XCTUnwrap(panel.detail)
        answerWithDefault(d1)
        try await waitLine(#line) { count(link, "answer") == 1 }
        d1.later()
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        link.emit(.message(snapshot([decision("d1")])))
        try await waitLine(#line) { panel.detail == nil }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { app.answers.status(for: "A~d1") == .answered }
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { panel.rows.isEmpty }
        XCTAssertTrue(app.ui.showDecisions, "閉じるのは止めたまま")
    }

    /// B で戻る → 行から B → B 成功 → B 消滅: 自分の成功なので、閉じる判定は今と同じ
    @MainActor func testTourOrderBackThenRowThenOwnSuccessThenRemovedCloses() async throws {
        let (app, _, link, panel) = try await fixture(2)
        panel.startTour()
        panel.backTapped(try XCTUnwrap(panel.detail))
        panel.open(id: "A~d2")
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { app.answers.status(for: "A~d2") == .answered }
        link.emit(.message(snapshot([decision("d1")])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertFalse(panel.closeHeld)
        XCTAssertTrue(app.ui.showDecisions, "判断待ちが残っているので、閉じない")
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { !app.ui.showDecisions }
    }

    /// 最後の B 成功: 巡回は終わり、詳細は閉じる（一覧に残っていても）
    @MainActor func testTourOrderLastSuccessEndsTour() async throws {
        let (app, _, link, panel) = try await fixture(2)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 2 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertNil(panel.tour, "候補が尽きたら巡回は終わる")
        XCTAssertTrue(app.ui.showDecisions, "一覧は残っている")
    }

    /// A のほかでの終了の結果（一覧に残っている）: すぐ閉じ、ended に入り、続きで開かない
    @MainActor func testTourOrderOtherEndedWhileListedClosesAndSkipsOnResume() async throws {
        let (app, _, link, panel) = try await fixture(3)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered_elsewhere")])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertTrue(panel.ended.contains("A~d1"))
        panel.resumeTour()
        XCTAssertEqual(panel.detail?.decisionId, "A~d2", "ほかで終わった質問は、続きで開かない")
        XCTAssertTrue(app.ui.showDecisions)
    }

    /// A の無い一覧の後で、A のほかでの終了の結果が届く: 結果を受けた時に閉じる
    @MainActor func testTourOrderRemovedThenOtherEndedClosesOnResult() async throws {
        let (app, _, link, panel) = try await fixture(2)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(snapshot([decision("d2")])))
        try await waitLine(#line) { panel.rows.count == 1 }
        XCTAssertEqual(panel.detail?.decisionId, "A~d1", "送信中に一覧から消えても、詳細は残る")
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered_elsewhere")])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertTrue(panel.closeHeld)
        XCTAssertTrue(app.ui.showDecisions)
    }

    /// A → 戻る → 続きを見る: 件数も開く物も、今の位置から
    @MainActor func testTourOrderBackThenResumeOpensFromCurrent() async throws {
        let (_, _, _, panel) = try await fixture(3)
        panel.startTour()
        panel.backTapped(try XCTUnwrap(panel.detail))
        XCTAssertEqual(panel.tourButton, .resume(count: 3))
        panel.resumeTour()
        XCTAssertEqual(panel.detail?.decisionId, "A~d1")
        XCTAssertEqual(panel.tour?.running, true)
    }

    /// 最後の B → 戻る → 続きを見る: 残り1件で B
    @MainActor func testTourOrderBackOnLastThenResumeOpensLast() async throws {
        let (_, _, link, panel) = try await fixture(2)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        panel.backTapped(try XCTUnwrap(panel.detail))
        XCTAssertEqual(panel.tourButton, .resume(count: 1))
        panel.resumeTour()
        XCTAssertEqual(panel.detail?.decisionId, "A~d2")
    }

    /// A → 戻る → 行から別の質問に答える: 巡回は進まない
    @MainActor func testTourOrderBackThenRowAnswerDoesNotAdvance() async throws {
        let (app, _, link, panel) = try await fixture(3)
        panel.startTour()
        panel.backTapped(try XCTUnwrap(panel.detail))
        panel.open(id: "A~d3")
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { app.answers.status(for: "A~d3") == .answered }   // 結果が処理された後に見る（前から成り立つ条件では、何も起きていなくても通る）
        XCTAssertEqual(panel.detail?.decisionId, "A~d3", "行から開いた A~d3 の成功で、次へ進まない")
        XCTAssertEqual(panel.tour?.index, 0)
        XCTAssertEqual(panel.tour?.running, false)
    }

    /// A → B → 古い A の操作（戻る・あとで）: 今の詳細は動かない
    @MainActor func testTourOrderOldDetailActionsDoNotTouchCurrent() async throws {
        let (_, _, _, panel) = try await fixture(2)
        panel.startTour()
        let old = try XCTUnwrap(panel.detail)
        old.later()
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        panel.backTapped(old)
        panel.laterAccepted(old)
        XCTAssertEqual(panel.detail?.decisionId, "A~d2")
        XCTAssertEqual(panel.tour?.running, true, "古い詳細の戻るでは中断しない")
        XCTAssertEqual(panel.tour?.index, 1)
    }

    /// B が文字にしている最中: 巡回の候補に入らず、自動では開かない（B 宛ての回答も送られない）
    @MainActor func testTourOrderVoiceBusyDecisionIsNotOpenedByTour() async throws {
        let (_, _, link, panel) = try await fixture(3)
        panel.voiceOwner = { VoiceModel.Owner.comment(decisionId: "A~d2") }
        panel.startTour()
        XCTAssertEqual(panel.tour?.ids, ["A~d1", "A~d3"], "文字にしている最中の質問は、数にも入らない")
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d3" }
        XCTAssertEqual(answers(link).count, 1, "B 宛ての回答は送られない")
    }

    // 候補・件数・進まない物

    /// 書きかけ・送信中・件数: 候補は、下書きが空で、送信中でない物だけ。1件ならボタンが出ない
    @MainActor func testTourCandidatesExcludeDraftAndSending() async throws {
        let (_, _, link, panel) = try await fixture(4)
        let d1 = try openDetail(panel, "A~d1")
        d1.draft = Draft(options: ["o1"])
        answerWithDefault(try openDetail(panel, "A~d2"))
        try await waitLine(#line) { count(link, "answer") == 1 }
        XCTAssertEqual(panel.tourButton, .start(count: 2), "書きかけ（d1）と送信中（d2）は数えない")
    }

    @MainActor func testSingleCandidateShowsNoTourButton() async throws {
        let (_, _, _, panel) = try await fixture(1)
        XCTAssertNil(panel.tourButton)
    }

    /// 送信失敗・確認待ち・再認証: その質問のまま、巡回は進まない
    @MainActor func testTourFailedAndUnknownKeepCurrent() async throws {
        let (app, _, link, panel) = try await fixture(2)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("failed"), "message": .string("NG")])))
        try await waitLine(#line) { app.answers.status(for: "A~d1") == .failed("NG") }
        XCTAssertEqual(panel.detail?.decisionId, "A~d1")
        XCTAssertEqual(panel.tour?.running, true)
        XCTAssertEqual(panel.tour?.index, 0)
    }

    @MainActor func testTourUnknownKeepsCurrent() async throws {
        let (app, _, link, panel) = try await fixture(2)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("unknown"), "message": .string("保存結果を確認できません")])))
        try await waitLine(#line) { if case .unknown = app.answers.status(for: "A~d1") { return true } else { return false } }
        XCTAssertEqual(panel.detail?.decisionId, "A~d1")
        XCTAssertEqual(panel.tour?.running, true)
    }

    /// 今の質問が、ほかで終わった（取り消し・期限切れ）: 閉じて、続きで開かない
    @MainActor func testTourCancelledAndExpiredCloseAndSkip() async throws {
        for status in ["cancelled", "expired"] {
            let (_, _, link, panel) = try await fixture(3)
            panel.startTour()
            answerWithDefault(try XCTUnwrap(panel.detail))
            try await waitLine(#line) { count(link, "answer") == 1 }
            link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string(status)])))
            try await waitLine(#line) { panel.detail == nil }
            panel.resumeTour()
            XCTAssertEqual(panel.detail?.decisionId, "A~d2", "\(status): 続きで開かない")
        }
    }

    /// 一覧から消えた後は ended が空になる
    @MainActor func testTourEndedIsClearedWhenRemoved() async throws {
        let (_, _, link, panel) = try await fixture(3)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered_elsewhere")])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertTrue(panel.ended.contains("A~d1"))
        link.emit(.message(snapshot([decision("d2"), decision("d3")])))
        try await waitLine(#line) { panel.rows.count == 2 }
        XCTAssertTrue(panel.ended.isEmpty)
    }

    /// ended を空にする道（② ③・設定・パネルを閉じる）: 先に A~d1 を ended に入れてから片付け、次の巡回を始めて、最初に開いた質問の id を返す（A~d1 に戻れば、片付けで空になった証拠）
    @MainActor private func firstTourQuestionAfter(_ cleanup: (DecisionsPanelModel) -> Void) async throws -> String? {
        let (app, _, link, panel) = try await fixture(3)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered_elsewhere")])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertTrue(panel.ended.contains("A~d1"), "（前提）A~d1 が ended に入っている")
        cleanup(panel)
        XCTAssertTrue(panel.ended.isEmpty, "片付けで ended が空になる")
        link.emit(.message(snapshot([decision("d1"), decision("d2"), decision("d3")])))   // 一覧を受け直す（認証し直しの後と同じ知らせ）
        try await waitLine(#line) { app.store.items.count == 3 }
        XCTAssertTrue(panel.ended.isEmpty, "一覧を受け直した後も、ended は空のまま")
        panel.startTour()
        return panel.detail?.decisionId
    }
    @MainActor func testEndedClearedByMachineSweep() async throws {
        let first = try await firstTourQuestionAfter { $0.sweep(.machine(source: "A", reason: .operateExpired)) }
        XCTAssertEqual(first, "A~d1", "空になったので、A~d1 は次の巡回の最初の候補に戻る")
    }
    @MainActor func testEndedClearedByAllSweep() async throws {
        let first = try await firstTourQuestionAfter { $0.sweep(.all) }
        XCTAssertEqual(first, "A~d1", "空になったので、A~d1 は次の巡回の最初の候補に戻る")
    }
    @MainActor func testEndedClearedByOpeningSettings() async throws {
        let first = try await firstTourQuestionAfter { $0.openSettings() }
        XCTAssertEqual(first, "A~d1", "空になったので、A~d1 は次の巡回の最初の候補に戻る")
    }
    @MainActor func testEndedClearedByClosingPanel() async throws {
        let first = try await firstTourQuestionAfter { $0.panelShownChanged(false) }
        XCTAssertEqual(first, "A~d1", "空になったので、A~d1 は次の巡回の最初の候補に戻る")
    }

    /// 送信中に一覧から消えて、結果が unknown のまま消えた（endedUnknown）: 閉じて、一覧に留まる
    @MainActor func testTourUnknownRemovedClosesAndStaysOnList() async throws {
        let (app, _, link, panel) = try await fixture(1)
        let d = try openDetail(panel, "A~d1")
        answerWithDefault(d)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("unknown"), "message": .string("保存結果を確認できません")])))
        try await waitLine(#line) { if case .unknown = app.answers.status(for: "A~d1") { return true } else { return false } }
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertTrue(panel.closeHeld)
        XCTAssertTrue(app.ui.showDecisions)
    }

    /// 巡回の無い順: 行から A に答え、B を開いて、B がほかで消える → 残り0 → 開いたまま
    @MainActor func testNoTourOrderRemovedNextStaysOpenWithNothingLeft() async throws {
        let (app, _, link, panel) = try await fixture(2)
        answerWithDefault(try openDetail(panel, "A~d1"))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { app.answers.status(for: "A~d1") == .answered }
        _ = try openDetail(panel, "A~d2")
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertTrue(app.ui.showDecisions)
        XCTAssertTrue(panel.closeHeld)
    }

    // 片付け（②③ と、パネルを閉じる）

    /// ③ は巡回と ended を消す。① は消さない
    @MainActor func testSweepAllEndsTourButTransportLostKeepsIt() async throws {
        let (_, _, _, panel) = try await fixture(3)
        panel.startTour()
        panel.sweep(.transportLost(source: "A"))
        XCTAssertNotNil(panel.tour, "①は何もしない")
        panel.sweep(.all)
        XCTAssertNil(panel.tour)
    }

    /// ② は、どの PC のものでも巡回と ended を消す（閉じるのは、開いている詳細がその PC の時だけ）
    @MainActor func testSweepMachineOfOtherPCEndsTour() async throws {
        let (_, _, _, panel) = try await fixture(3)
        panel.startTour()
        panel.sweep(.machine(source: "Z", reason: .operateExpired))
        XCTAssertNil(panel.tour)
        XCTAssertNotNil(panel.detail, "ほかの PC の②では、開いている詳細は閉じない")
    }

    /// パネルを閉じると、巡回・ended・closeHeld が消える
    @MainActor func testClosingPanelClearsTourEndedAndCloseHeld() async throws {
        let (app, _, link, panel) = try await fixture(2)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered_elsewhere")])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertTrue(panel.closeHeld)
        app.setDecisionsShown(false)
        try await waitLine(#line) { panel.tour == nil }
        XCTAssertFalse(panel.closeHeld)
        XCTAssertTrue(panel.ended.isEmpty)
    }

    // 2 回目（計画 2.7 の表の抜け・文字起こし・ids・あとで・片付け・引き継ぎ・続けて押す・通）

    /// box の持ち主を、試験の途中で替える（文字起こし・録音の代わり）
    @MainActor private final class OwnerBox { var owner: VoiceModel.Owner? = nil }

    /// A 成功 → B → 別の PC の ② → B 消滅、残り0 → 開いたまま
    @MainActor func testTourOrderSuccessThenOtherPCSweepThenNextRemovedStaysOpen() async throws {
        let (app, _, link, panel) = try await fixture(2)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        panel.sweep(.machine(source: "Z", reason: .operateExpired))
        XCTAssertNil(panel.tour)
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertTrue(panel.closeHeld)
        XCTAssertTrue(app.ui.showDecisions)
    }

    /// B で戻る → 行から B → B 消滅（送信中なので詳細は残る）→ 自分の成功 → 閉じる（残りが無くなれば、パネルも閉じる）
    @MainActor func testTourOrderBackRowRemovedWhileSendingThenOwnSuccessCloses() async throws {
        let (app, _, link, panel) = try await fixture(2)
        panel.startTour()
        panel.backTapped(try XCTUnwrap(panel.detail))
        panel.open(id: "A~d2")
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(snapshot([decision("d1")])))
        try await waitLine(#line) { panel.rows.count == 1 }
        XCTAssertEqual(panel.detail?.decisionId, "A~d2", "送信中なので、詳細は残る")
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertFalse(panel.closeHeld, "自分の成功なので、閉じるのを止めない")
        XCTAssertTrue(app.ui.showDecisions, "d1 が残っているので、一覧のまま")
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { !app.ui.showDecisions }
    }

    /// A 送信 → あとで → B 消滅 → 行から C を開いて送る → C 失敗 → 戻る → C がほかで消滅 → 遅れた answered(A)、残り0 → 開いたまま
    @MainActor func testTourOrderSecondLosesOrderStaysOpen() async throws {
        let (app, _, link, panel) = try await fixture(3)
        panel.startTour()
        let a = try XCTUnwrap(panel.detail)
        answerWithDefault(a)
        try await waitLine(#line) { count(link, "answer") == 1 }
        let seqA = lastSequence(link)
        a.later()
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        link.emit(.message(snapshot([decision("d1"), decision("d3")])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertTrue(panel.closeHeld)
        panel.open(id: "A~d3")
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 2 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("failed"), "message": .string("NG")])))
        try await waitLine(#line) { app.answers.status(for: "A~d3") == .failed("NG") }
        panel.backTapped(try XCTUnwrap(panel.detail))
        link.emit(.message(snapshot([decision("d1")])))
        try await waitLine(#line) { panel.rows.count == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(seqA), "status": .string("answered")])))
        try await waitLine(#line) { app.answers.status(for: "A~d1") == .answered }
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { panel.rows.isEmpty }
        XCTAssertTrue(app.ui.showDecisions, "残りが0でも、閉じるのを止めたまま")
    }

    /// 文字起こし（重大1）: B が文字にしている最中は、A の成功（前）・A の成功（後）・A の「あとで」（前後）のどれでも、B は自動で開かない。文字は B の下書きに入り、B 宛ての回答は送られない
    @MainActor func testTourVoiceBusyBeforeSuccessTranscriptFinishesBeforeSuccess() async throws {
        let (app, _, link, panel) = try await fixture(3)
        let box = OwnerBox()
        panel.voiceOwner = { box.owner }
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        box.owner = .comment(decisionId: "A~d2")
        box.owner = nil
        app.answers.setDraft(Draft(text: "文字"), for: "A~d2")   // 文字にし終わって、B の下書きへ入った
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d3" }
        XCTAssertEqual(answers(link).filter { $0.string("id") == "d2" }.count, 0, "B 宛ての回答は送られない")
        XCTAssertEqual(app.answers.draft(for: "A~d2").text, "文字")
    }

    @MainActor func testTourVoiceBusyBeforeSuccessTranscriptFinishesAfterSuccess() async throws {
        let (app, _, link, panel) = try await fixture(3)
        let box = OwnerBox()
        panel.voiceOwner = { box.owner }
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        box.owner = .comment(decisionId: "A~d2")
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d3" }
        box.owner = nil
        app.answers.setDraft(Draft(text: "文字"), for: "A~d2")   // 次へ進んだ後に、文字にし終わった
        XCTAssertEqual(panel.detail?.decisionId, "A~d3", "B が後から空いても、今の位置は動かない")
        XCTAssertEqual(answers(link).filter { $0.string("id") == "d2" }.count, 0)
        XCTAssertEqual(app.answers.draft(for: "A~d2").text, "文字")
    }

    @MainActor func testTourVoiceBusyBeforeLaterTranscriptFinishesAfterwards() async throws {
        let (app, _, link, panel) = try await fixture(3)
        let box = OwnerBox()
        panel.voiceOwner = { box.owner }
        panel.startTour()
        box.owner = .comment(decisionId: "A~d2")
        let a = try XCTUnwrap(panel.detail)
        answerWithDefault(a)
        try await waitLine(#line) { count(link, "answer") == 1 }
        a.later()
        try await waitLine(#line) { panel.detail?.decisionId == "A~d3" }
        box.owner = nil
        app.answers.setDraft(Draft(text: "文字"), for: "A~d2")
        XCTAssertEqual(answers(link).filter { $0.string("id") == "d2" }.count, 0)
        XCTAssertEqual(app.answers.draft(for: "A~d2").text, "文字")
    }

    /// ids の順: 新しい質問が先頭に入っても、次は始めた時の順。次が消えていたら飛ばす。始めた後に次へ下書きを入れたら飛ばす
    @MainActor func testTourIdsNewQuestionAtTopKeepsOrder() async throws {
        let (_, _, link, panel) = try await fixture(3)
        panel.startTour()
        link.emit(.message(snapshot([decision("d0"), decision("d1"), decision("d2"), decision("d3")])))
        try await waitLine(#line) { panel.rows.count == 4 }
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        XCTAssertEqual(panel.tour?.ids, ["A~d1", "A~d2", "A~d3"], "始めた時の候補のまま")
    }

    @MainActor func testTourSkipsNextThatVanished() async throws {
        let (_, _, link, panel) = try await fixture(3)
        panel.startTour()
        link.emit(.message(snapshot([decision("d1"), decision("d3")])))
        try await waitLine(#line) { panel.rows.count == 2 }
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d3" }
    }

    @MainActor func testTourSkipsNextWithDraftAddedAfterStart() async throws {
        let (app, _, link, panel) = try await fixture(3)
        panel.startTour()
        app.answers.setDraft(Draft(text: "書き"), for: "A~d2")
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d3" }
    }

    /// あとで: 積めない → そのまま。積めた最後の質問 → 巡回が終わり、詳細は閉じて一覧へ。巡回の外 → 今と同じく閉じる
    @MainActor func testTourLaterRefusedKeepsCurrent() async throws {
        let (_, _, link, panel) = try await fixture(2)
        panel.startTour()
        link.setAccepts(false)
        let d1 = try XCTUnwrap(panel.detail)
        d1.later()
        XCTAssertTrue(panel.detail === d1, "積めなかったので、そのまま")
        XCTAssertEqual(panel.tour?.index, 0)
        XCTAssertEqual(panel.tour?.running, true)
        XCTAssertEqual(count(link, "later"), 1, "送ろうとした1通（積めなかった。FakeLink は試みを記録する）")
    }

    @MainActor func testTourLaterOnLastEndsTourAndClosesDetail() async throws {
        let (app, _, _, panel) = try await fixture(2)
        panel.startTour()
        try XCTUnwrap(panel.detail).later()
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        try XCTUnwrap(panel.detail).later()
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertNil(panel.tour)
        XCTAssertTrue(app.ui.showDecisions, "一覧は残っている")
    }

    @MainActor func testLaterOutsideTourClosesAsBefore() async throws {
        let (_, _, link, panel) = try await fixture(2)
        panel.open(id: "A~d1")
        try XCTUnwrap(panel.detail).later()
        try await waitLine(#line) { count(link, "later") == 1 }
        XCTAssertNil(panel.detail)
        XCTAssertNil(panel.tour)
    }

    /// 消す所: 設定を開くと、巡回と ended が消える。reauth では進まない
    @MainActor func testOpeningSettingsClearsTour() async throws {
        let (_, _, _, panel) = try await fixture(3)
        panel.startTour()
        panel.openSettings()
        XCTAssertNil(panel.tour)
        XCTAssertTrue(panel.ended.isEmpty)
    }

    @MainActor func testTourReauthDoesNotAdvance() async throws {
        let (app, _, link, panel) = try await fixture(2)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("reauth"), "message": .string("再承認")])))
        try await waitLine(#line) { app.answers.status(for: "A~d1") == .idle }   // 再承認: 送信は解け、下書きは残る（状態は idle）
        XCTAssertFalse(app.answers.draft(for: "A~d1").isBlank, "下書きは残る")
        XCTAssertEqual(panel.detail?.decisionId, "A~d1")
        XCTAssertEqual(panel.tour?.running, true)
        XCTAssertEqual(panel.tour?.index, 0)
    }

    /// 引き継がない: A で選択・コメント・画像を入れて答えても、次の B の下書きは空
    @MainActor func testTourDoesNotCarryDraftToNext() async throws {
        let (_, _, link, panel) = try await fixture(2)
        panel.startTour()
        let d1 = try XCTUnwrap(panel.detail)
        d1.draft = Draft(options: ["o2"], text: "A の文", images: [pngData(7)])
        d1.answer(voiceBusy: false)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        let d2 = try XCTUnwrap(panel.detail)
        XCTAssertTrue(d2.draft.isBlank, "B の下書きは空")
        XCTAssertTrue(d2.attachments.isEmpty)
    }

    /// 続けて押した時: (i) 古い A の実体の回答・あとでは通らない（通は0）。(ii) 新しい B に回答を2回→送らず「回答が空です」。(iii) B のあとで → 1通・次へ
    @MainActor func testTourOldDetailAnswerAndLaterSendNothing() async throws {
        let (_, _, link, panel) = try await fixture(2)
        panel.startTour()
        let oldA = try XCTUnwrap(panel.detail)
        answerWithDefault(oldA)
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        oldA.answer(voiceBusy: false)
        oldA.later()
        XCTAssertEqual(count(link, "answer"), 1)
        XCTAssertEqual(count(link, "later"), 0)
    }

    @MainActor func testTourBlankAnswerTwiceOnNextSendsNothing() async throws {
        let (app, _, link, panel) = try await fixture(2)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        let b = try XCTUnwrap(panel.detail)
        b.answer(voiceBusy: false)
        b.answer(voiceBusy: false)
        try await waitLine(#line) { app.answers.status(for: "A~d2") == .failed("回答が空です") }
        XCTAssertEqual(count(link, "answer"), 1, "B へは、0通（A の1通だけ）")
    }

    @MainActor func testTourLaterOnNextSendsOneAndMovesOn() async throws {
        let (_, _, link, panel) = try await fixture(3)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        try XCTUnwrap(panel.detail).later()
        try await waitLine(#line) { panel.detail?.decisionId == "A~d3" }
        XCTAssertEqual(count(link, "later"), 1)
    }

    /// 通の突き合わせ: 3件に、質問ごとに違う選択・コメント・違うバイト列の画像で答える。送られた3通の PC・質問の id・選択・コメント・画像の順とバイト列が、質問ごとに合う
    @MainActor func testTourEachAnswerMatchesItsQuestion() async throws {
        let (_, _, link, panel) = try await fixture(3)
        panel.startTour()
        for n in 1...3 {
            let d = try XCTUnwrap(panel.detail)
            d.draft = Draft(options: ["o\(n)"], text: "文\(n)", images: [pngData(n)])
            d.answer(voiceBusy: false)
            try await waitLine(#line) { count(link, "answer") == n }
            link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
            if n < 3 { try await waitLine(#line) { panel.detail?.decisionId == "A~d\(n + 1)" } }
        }
        let sent = answers(link)
        XCTAssertEqual(sent.count, 3)
        for n in 1...3 {
            let m = sent[n - 1]
            XCTAssertEqual(m.string("id"), "d\(n)", "質問 \(n) の id")
            XCTAssertEqual(m["options"]?.arrayValue?.compactMap(\.stringValue), ["o\(n)"], "質問 \(n) の選択")
            XCTAssertEqual(m.string("text"), "文\(n)", "質問 \(n) のコメント")
            let images = m["images"]?.arrayValue?.compactMap(\.stringValue) ?? []
            XCTAssertEqual(images, [pngData(n).base64EncodedString()], "質問 \(n) の画像のバイト列")
        }
    }

    /// 2台の PC（同じ番号の質問 A~d1 と B~d1 を含む）を順に答える。送られた中身は、その質問が出した物と1つずつ合う（画像は質問ごとに違う2枚）
    @MainActor func testTourEachAnswerMatchesItsQuestionAcrossTwoPCs() async throws {
        let (app, w, linkA, panel) = try await fixture(2)   // A~d1・A~d2
        let linkB = try await addOperable(app, w, machineOf("B"))
        linkB.emit(.message(snapshot([decision("d1"), decision("d2")])))
        try await waitLine(#line) { app.store.items.count == 4 }
        panel.startTour()
        XCTAssertEqual(Set((1...8).map { pngData($0) }).count, 8, "（前提）8枚の画像は、どれも違う絵")
        var expected: [String: (opt: String, text: String, seed: Int)] = [:]
        var n = 0
        while let d = panel.detail, n < 8 {
            n += 1
            let key = d.decisionId
            let link = key.hasPrefix("A~") ? linkA : linkB
            expected[key] = (opt: "o\(n)", text: "文\(n)", seed: n)
            d.draft = Draft(options: ["o\(n)"], text: "文\(n)", images: [pngData(n), pngData(n + 4)])
            let sentBefore = count(link, "answer")
            d.answer(voiceBusy: false)
            try await waitLine(#line) { count(link, "answer") == sentBefore + 1 }
            link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
            try await waitLine(#line) { app.answers.status(for: key) == .answered }
            try await waitLine(#line) { panel.detail?.decisionId != key }
        }
        XCTAssertEqual(n, 4, "4件とも、順に答えられた")
        for (link, prefix) in [(linkA, "A~"), (linkB, "B~")] {
            let sent = answers(link)
            XCTAssertEqual(sent.count, 2, "\(prefix) の PC へ、2件送られた")
            for m in sent {
                let key = prefix + (m.string("id") ?? "")
                let e = try XCTUnwrap(expected[key], "\(key) の質問が、出た物に無い")
                XCTAssertEqual(m["options"]?.arrayValue?.compactMap(\.stringValue), [e.opt], "\(key) の選択")
                XCTAssertEqual(m.string("text"), e.text, "\(key) のコメント")
                let images = m["images"]?.arrayValue?.compactMap(\.stringValue) ?? []
                XCTAssertEqual(images, [pngData(e.seed).base64EncodedString(), pngData(e.seed + 4).base64EncodedString()], "\(key) の画像のバイト列（2枚とも、その質問の物）")
            }
        }
    }

    /// team-lead の形で × だった1つ目の順: A 成功 → B → B がほかで消滅（閉じるのを止める）→ 別の PC の ② → 残り0 → 開いたまま
    @MainActor func testTourCloseHeldSurvivesOtherPCSweep() async throws {
        let (app, _, link, panel) = try await fixture(3)
        panel.startTour()
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { panel.detail?.decisionId == "A~d2" }
        link.emit(.message(snapshot([decision("d1"), decision("d3")])))
        try await waitLine(#line) { panel.detail == nil }
        XCTAssertTrue(panel.closeHeld)
        panel.sweep(.machine(source: "Z", reason: .operateExpired))
        XCTAssertTrue(panel.closeHeld, "②では閉じるのを止めたままにする")
        link.emit(.message(snapshot([])))
        try await waitLine(#line) { panel.rows.isEmpty }
        XCTAssertTrue(app.ui.showDecisions, "残り0でも、閉じない")
    }

    /// 同じ A を行から開き直して答えた（中断のまま）: 候補の B は開かない（巡回は動かない）
    @MainActor func testTourInterruptedSameRowAnswerDoesNotOpenNext() async throws {
        let (app, _, link, panel) = try await fixture(3)
        panel.startTour()
        panel.backTapped(try XCTUnwrap(panel.detail))
        panel.open(id: "A~d1")
        answerWithDefault(try XCTUnwrap(panel.detail))
        try await waitLine(#line) { count(link, "answer") == 1 }
        link.emit(.message(jmsg("answer_result", ["sequence": .string(lastSequence(link)), "status": .string("answered")])))
        try await waitLine(#line) { app.answers.status(for: "A~d1") == .answered }   // 結果が処理された後に見る（処理の前に見ると、何も起きていなくても通る）
        XCTAssertEqual(panel.detail?.decisionId, "A~d1", "B（A~d2）は勝手に開かない")
        XCTAssertEqual(panel.tour?.running, false)
        XCTAssertEqual(panel.tour?.index, 0)
    }
}
