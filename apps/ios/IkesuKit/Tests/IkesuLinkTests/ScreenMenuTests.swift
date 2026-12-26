import XCTest
import IkesuProtocol
import IkesuCore
import IkesuLink

/// メニュー・ダイアログ・進めている最中の試験の土台（合図の JSON の作り方、キーの数え方、偽の時計の進め方）。
/// 合図は、PC が画面に出す OSC 7767 を、screen_data で届ける（ScreenSessionTestCase.signal）。
@MainActor
class ScreenNativeTestCase: ScreenSessionTestCase {
    /// メニューの1行（PC の合図の items の1つ。キーは NativeUi.swift の decode のとおり）
    struct Row {
        var label: String
        var detail: String = ""
        var sep: Bool = false
        var dis: Bool = false
        var status: String = ""
    }

    static let rowsABC = [Row(label: "a"), Row(label: "b"), Row(label: "c")]
    static let rowsABCDE = [Row(label: "a"), Row(label: "b"), Row(label: "c"), Row(label: "d"), Row(label: "e")]

    /// 矢印（下・上）と Enter と Esc（PC へ送るキー）
    static let keyDown = Data("\u{1B}[B".utf8)
    static let keyUp = Data("\u{1B}[A".utf8)
    static let keyEnter = Data([0x0D])
    static let keyEsc = Data([0x1B])

    /// JSON を、キーの順を揃えて文字列にする（試験の合図を作る）
    func json(_ o: [String: Any]) -> String {
        let d = (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()
        return String(decoding: d, as: UTF8.self)
    }

    /// メニューの合図（kind: menu。sel が -1 なら何も選んでいない）
    func menuJSON(_ rows: [Row], sel: Int, title: String = "pick") -> String {
        json([
            "kind": "menu", "title": title, "sel": sel, "filterable": false,
            "items": rows.map { r -> [String: Any] in
                ["label": r.label, "detail": r.detail, "separator": r.sep, "disabled": r.dis, "status": r.status]
            },
        ])
    }

    /// ダイアログの合図（input を渡すと入力欄のあるダイアログ。nil なら入力欄なし）
    func dialogJSON(title: String = "t", detail: String = "d", lines: [String] = [], input: String? = nil,
                    confirm: String = "ok", cancel: String = "no", noButtons: Bool = false, continueOnly: Bool = false) -> String {
        var o: [String: Any] = [
            "kind": "dialog", "title": title, "detail": detail, "lines": lines,
            "confirm": confirm, "cancel": cancel, "no_buttons": noButtons, "continue_only": continueOnly,
        ]
        if let input { o["input"] = input }
        return json(o)
    }

    /// 合図を画面（番号 n）に出す（screen_data で、合図だけの通）
    func show(_ rig: Rig, _ link: FakeLink, _ signalJSON: String, n: Int64 = 5) async throws {
        try await deliver(rig, link, screenData(n, signal(signalJSON)))
    }

    /// 合図を空にする（kind: none）= PC の合図が終わった
    func showNone(_ rig: Rig, _ link: FakeLink) async throws {
        try await show(rig, link, json(["kind": "none"]))
    }

    /// 画面を開く（番号 5・80×24）。terminal_reply を許す（TerminalReplyFilter の試験用）
    func openReply(_ rig: Rig, _ s: ScreenSession, _ link: FakeLink, n: Int64 = 5) async throws {
        s.viewSize(cols: 80, rows: 24)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1, "開く要求が1つ出る")
        try await deliver(rig, link, cmsg("screen_opened", ["screen": .int(n), "terminal_reply": .bool(true)]))
        XCTAssertEqual(s.screenId, Int(n))
    }

    /// 送ろうとした通（積めたか断られたかを問わない）のうち、type の物
    func attempted(_ link: FakeLink, _ type: String) -> [JSONValue] {
        link.calls.compactMap { (c: FakeLink.Call) -> JSONValue? in
            if case .send(let j) = c, j.string("type") == type { return j }
            return nil
        }
    }

    /// 送ろうとした screen_input の中身（断られた物も含む）
    func attemptedInputs(_ link: FakeLink) -> [Data] {
        attempted(link, "screen_input").map { B64.stdDecode($0.string("data")) ?? Data() }
    }

    /// 偽の時計を d 進める。待ちが1つできてから進める（待ちの Task が始まる前に進めない）
    func tick(_ rig: Rig, _ d: Swift.Duration) async throws {
        try await rig.clock.untilWaiting(1)
        rig.clock.advance(by: d)
    }

    /// 画面の大きさの待ち（200ms）を、偽の時計で終わらせ、screen_resize が出るまで待つ（進めている最中の時計と並ぶので、待ちは2つ）
    func flushSize(_ rig: Rig, _ link: FakeLink, _ before: Int) async throws {
        try await rig.clock.untilWaiting(2)
        rig.clock.advance(by: .milliseconds(200))
        try await rig.until { self.acceptedCount(link, "screen_resize") == before + 1 }
    }
}

/// メニューの試験: 出した回の番号、目当ての行への矢印と Enter、行の対応づけ、3秒の時計
@MainActor
final class ScreenMenuTests: ScreenNativeTestCase {

    // MARK: 出した回の番号（nativeShownID）

    /// 選んでいる行だけが違う合図では番号は進まず、項目の違うメニューでは進む
    func testShownIDKeptForSelectionOnlyChange() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        let n1 = try XCTUnwrap(s.nativeShownID)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 1))
        XCTAssertEqual(s.nativeShownID, n1, "選んでいる行だけが違う合図では進まない")
        try await show(rig, link, menuJSON([Row(label: "x"), Row(label: "y")], sel: 0))
        let n2 = try XCTUnwrap(s.nativeShownID)
        XCTAssertNotEqual(n2, n1, "項目の違うメニューは新しい番号")
    }

    /// 番号の決まり: 空の合図で nil、同じ中身のメニューをもう一度（空を挟んだ後）で新しい番号、ダイアログ・別のダイアログも新しい番号、片付けで nil
    func testShownIDRulesAcrossMenuAndDialog() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let b = [Row(label: "x"), Row(label: "y")]
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        let n1 = try XCTUnwrap(s.nativeShownID)
        try await show(rig, link, menuJSON(b, sel: 0))
        let n2 = try XCTUnwrap(s.nativeShownID)
        XCTAssertNotEqual(n2, n1)
        try await showNone(rig, link)
        XCTAssertNil(s.nativeShownID, "空の合図で nil")
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        let n3 = try XCTUnwrap(s.nativeShownID)
        XCTAssertNotEqual(n3, n1)
        XCTAssertNotEqual(n3, n2)
        try await showNone(rig, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        let n4 = try XCTUnwrap(s.nativeShownID)
        XCTAssertNotEqual(n4, n3, "同じ中身の a をもう一度（空を挟んだ）は新しい番号")
        XCTAssertNotEqual(n4, n1)
        try await show(rig, link, dialogJSON(title: "c"))
        let n5 = try XCTUnwrap(s.nativeShownID)
        XCTAssertNotEqual(n5, n4, "空を挟まないダイアログは新しい番号")
        try await show(rig, link, dialogJSON(title: "d"))
        let n6 = try XCTUnwrap(s.nativeShownID)
        XCTAssertNotEqual(n6, n5, "文の違うダイアログ（空を挟まない）は新しい番号")
        s.sweep(.transportLost(source: "A"))
        XCTAssertNil(s.nativeShownID, "画面が片付いたら nil")
    }

    /// 同じ中身のダイアログの合図では、番号を進めない
    func testShownIDNotAdvancedForSameDialog() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, dialogJSON(title: "same"))
        let n = try XCTUnwrap(s.nativeShownID)
        try await show(rig, link, dialogJSON(title: "same"))
        XCTAssertEqual(s.nativeShownID, n, "同じ中身のダイアログは進めない")
    }

    /// 知らない kind の合図は無視する（メニュー・ダイアログ・番号は変わらない）
    func testUnknownKindIsIgnored() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, json(["kind": "something_new"]))
        XCTAssertNil(s.menu)
        XCTAssertNil(s.dialog)
        XCTAssertNil(s.nativeShownID)
        XCTAssertFalse(s.progressing)
        XCTAssertEqual(acceptedCount(link, "screen_input"), 0)
    }

    /// 合図だけの通では、画面のバイトを流さず（onScreenBytes を呼ばず）、hasLastScreen も変えない
    func testSignalOnlyPacketLeavesScreenAlone() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        var shown: [Data] = []
        s.onScreenBytes = { shown.append($0) }
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        XCTAssertTrue(shown.isEmpty, "合図だけの通は流さない")
        XCTAssertFalse(s.hasLastScreen, "合図だけの通は hasLastScreen を変えない")
        try await deliver(rig, link, screenData(5, Data("hi".utf8)))
        XCTAssertTrue(s.hasLastScreen)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 1))
        XCTAssertEqual(shown, [Data("hi".utf8)], "合図だけの通の後も、流したのは最初の1回だけ")
        XCTAssertTrue(s.hasLastScreen)
    }

    /// 同じ通の中では、画面のバイトが先、合図が後（バイトを流す時点では、まだ合図の menu は出ていない）
    func testScreenBytesComeBeforeSignalInSamePacket() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        var menuAtBytes: [Bool] = []
        s.onScreenBytes = { _ in menuAtBytes.append(s.menu == nil) }
        var packet = Data("x".utf8)
        packet += signal(menuJSON(Self.rowsABC, sel: 0))
        try await deliver(rig, link, screenData(5, packet))
        XCTAssertEqual(menuAtBytes, [true], "画面のバイトを流した時、合図はまだ出ていない")
        XCTAssertNotNil(s.menu, "合図は後で出る")
    }

    // MARK: 目当ての行への矢印と Enter（行の対応づけ・途中の一覧）

    /// 5行のメニューの目当ての行へ、1歩ずつ矢印を送り、着いた所で Enter。2秒ごとに進むので、諦めない
    func testChooseMenuStepByStepNeverTimesOut() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        var timeouts = 0
        s.onProgressTimedOut = { timeouts += 1 }
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[3]))
        try await tick(rig, .seconds(2))
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 1))
        try await tick(rig, .seconds(2))
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 2))
        try await tick(rig, .seconds(2))
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 3))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown, Self.keyDown, Self.keyDown, Self.keyEnter], "矢印3つと Enter 1つ")
        XCTAssertEqual(timeouts, 0, "1歩ごとに始め直すので、諦めない")
    }

    /// 途中で一覧が作り直されて目当ての行の位置が変わっても、その行で Enter を送る（矢印は、いつも1つずつ）
    func testEnterOnTargetAfterListRebuiltWithShiftedRows() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[3]))   // d
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown])
        // 先頭に行が足された（d は 4 番目へ）。選んでいる行は b（送った時の a は 1 番目の位置）
        let shifted = [Row(label: "z")] + Self.rowsABCDE
        try await show(rig, link, menuJSON(shifted, sel: 2))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown, Self.keyDown])
        try await show(rig, link, menuJSON(shifted, sel: 3))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown, Self.keyDown, Self.keyDown])
        try await show(rig, link, menuJSON(shifted, sel: 4))
        XCTAssertEqual(attemptedInputs(link).last, Self.keyEnter, "目当ての d の位置で Enter")
        XCTAssertEqual(attemptedInputs(link).count, 4, "矢印3つと Enter 1つ")
    }

    /// 目当ての行が消えたら、Enter を送らずにやめる（一覧は出す）
    func testMissingTargetRowStopsWithoutEnter() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown])
        try await show(rig, link, menuJSON([Row(label: "a"), Row(label: "b")], sel: 1))
        XCTAssertFalse(s.progressing, "目当ての行が無いので、やめる")
        XCTAssertNotNil(s.menu, "その一覧を出す")
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown], "Enter は送らない")
    }

    /// 中身で探して2つ以上見つかった一覧（同じ文字の行が並んだ）は、やめる（Enter は送らない）
    func testAmbiguousRowsStopWithoutEnter() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        try await show(rig, link, menuJSON([Row(label: "b"), Row(label: "c"), Row(label: "c")], sel: 0))
        XCTAssertFalse(s.progressing)
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown], "2つ見つかったので、何も送らない")
    }

    /// 選んでいた行が、届いた一覧で無くなったら、やめる
    func testSentSelectedRowGoneStops() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[3]))
        try await show(rig, link, menuJSON([Row(label: "b"), Row(label: "c"), Row(label: "d")], sel: 0))
        XCTAssertFalse(s.progressing, "送った時に選んでいた a が無い")
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown])
    }

    /// selected が -1 は「何も選んでいない」。並びが同じなら、違う行になったと見て、次の矢印を1つ送る
    func testSelectedMinusOneSendsOneNextKey() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        try await show(rig, link, menuJSON(Self.rowsABC, sel: -1))
        XCTAssertTrue(s.progressing, "下ろさない")
        XCTAssertEqual(attemptedInputs(link).count, 2, "違う行になった（何も選んでいない）と見て、次の矢印が1通")
    }

    /// 矢印の結果を見てから次を送る: 先頭を選んだままで行が足された一覧は、何も送らない（時計も始め直さない）
    func testAddedRowKeepsFirstSelectionSendsNothing() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown])
        try await tick(rig, .milliseconds(2900))
        // 末尾に行が足された（先頭は、まだ選んだまま）
        try await show(rig, link, menuJSON(Self.rowsABC + [Row(label: "n")], sel: 0))
        XCTAssertEqual(attemptedInputs(link).count, 1, "何も送らない")
        XCTAssertTrue(s.progressing)
        // 時計は始め直していないので、2.9秒の後の 0.2秒で諦める
        try await tick(rig, .milliseconds(200))
        try await rig.until { self.acceptedCount(link, "screen_open") == 2 }
        XCTAssertEqual(acceptedCount(link, "screen_close"), 1)
        XCTAssertFalse(s.progressing)
    }

    /// 番号だけが変わった（上に行が足されて、選んでいる行の番号が1つ増えた）一覧では、何も送らない
    func testRenumberedSelectionSendsNothing() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        try await show(rig, link, menuJSON([Row(label: "z")] + Self.rowsABC, sel: 1))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown], "選んでいる行 a は、新しい番号 1 のまま")
        XCTAssertTrue(s.progressing)
    }

    /// 先頭を選んだまま行が足された後、1つ下を選ぶ → ↓ がもう1通 → 目当ての行 → Enter が1通（↓ は全部で2通）
    func testAddedRowThenStepsThenEnter() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        let grown = Self.rowsABC + [Row(label: "n")]
        try await show(rig, link, menuJSON(grown, sel: 0))
        try await show(rig, link, menuJSON(grown, sel: 1))
        try await show(rig, link, menuJSON(grown, sel: 2))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown, Self.keyDown, Self.keyEnter], "↓ は全部で2通、Enter は1通")
    }

    /// 先頭 → 行を足した先頭 → 目当ての行 で、↓ と Enter が1通ずつ
    func testAddedRowThenTargetDirectlyEnters() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[1]))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown])
        let grown = Self.rowsABC + [Row(label: "n")]
        try await show(rig, link, menuJSON(grown, sel: 0))
        XCTAssertEqual(attemptedInputs(link).count, 1)
        try await show(rig, link, menuJSON(grown, sel: 1))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown, Self.keyEnter])
    }

    /// 同じ文字の行（1 と 2 が同じ「1」）: 2 の行を選ぶ。1 の行で Enter にならない
    func testSameLabelRowsUseTheRightIndex() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let rows = [Row(label: "0"), Row(label: "1"), Row(label: "1")]
        try await show(rig, link, menuJSON(rows, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown])
        try await show(rig, link, menuJSON(rows, sel: 1))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown, Self.keyDown])
        try await show(rig, link, menuJSON(rows, sel: 2))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown, Self.keyDown, Self.keyEnter], "2 の行で Enter")
    }

    /// 行が足されて、同じ文字の行が2つある一覧（並びが違う）が途中で届いたら、何も送らず、一覧を出して下ろす
    func testSameLabelRowsAfterGrowthStops() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let rows = [Row(label: "0"), Row(label: "1"), Row(label: "1")]
        try await show(rig, link, menuJSON(rows, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        try await show(rig, link, menuJSON([Row(label: "0"), Row(label: "1"), Row(label: "1"), Row(label: "x")], sel: 0))
        XCTAssertFalse(s.progressing)
        XCTAssertNotNil(s.menu)
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown])
    }

    /// 送った時に選んでいた行が、届いた一覧に無い（同じ文字の行も無い）→ 矢印も Enter も送らず、一覧を出す
    func testSentSelectionMissingFromNewListStops() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let rows = [Row(label: "0"), Row(label: "1")]
        try await show(rig, link, menuJSON(rows, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[1]))
        try await show(rig, link, menuJSON([Row(label: "1"), Row(label: "x")], sel: 0))
        XCTAssertFalse(s.progressing)
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown])
    }

    /// 区切りと無効の行は、矢印の数に数えない（PC の選び方で、1つの矢印は次の行へ）。無効な行は選べない
    func testSeparatorAndDisabledRowsAreSkipped() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        let rows = [Row(label: "a"), Row(label: "", sep: true), Row(label: "b"), Row(label: "c", dis: true), Row(label: "d")]
        try await show(rig, link, menuJSON(rows, sel: 0))
        let dis = try XCTUnwrap(s.menu?.items[3])
        s.chooseMenu(item: dis)
        XCTAssertEqual(attemptedInputs(link), [], "無効な行は、何も送らない")
        XCTAssertFalse(s.progressing)
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown], "区切りを挟んでも、矢印は1つ")
        try await show(rig, link, menuJSON(rows, sel: 2))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown, Self.keyEnter])
    }

    /// 行が1つも無い一覧（PC が別の物に替わった）→ 進めている最中を下ろし、その一覧を出す
    func testEmptyListDropsProgressAndShowsIt() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[3]))
        try await show(rig, link, menuJSON([], sel: -1))
        XCTAssertFalse(s.progressing)
        XCTAssertEqual(s.menu?.items.count, 0, "行が無い一覧を出す")
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown])
    }

    /// 進めている最中の時計は1つだけ。送った物で進むたびに始め直し、1つ前の時計は残らない
    func testOneProgressClockRestartedOnlyByOwnKeys() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        var timeouts = 0
        s.onProgressTimedOut = { timeouts += 1 }
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[3]))
        try await tick(rig, .seconds(2))
        // 2秒目で、選んでいる行が進んだ（自分の矢印で進む = 時計を始め直す）
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 1))
        XCTAssertEqual(attemptedInputs(link).count, 2)
        // 最初の時計（0秒）なら、ここで鳴っているはず。始め直した時計（2秒）からは 2.9秒
        try await tick(rig, .milliseconds(2900))
        XCTAssertEqual(timeouts, 0, "最初の時計は、始め直しで止まっている")
        try await tick(rig, .milliseconds(200))
        try await rig.until { timeouts == 1 }
        XCTAssertEqual(timeouts, 1, "始め直した時計から3秒で、1回だけ")
    }

    /// 時計の後の順を、知らせと送った物の1本の記録で見る（閉じる → 開き直す → 知らせ）
    func testGiveUpOrderInOneRecord() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 0))
        s.onProgressTimedOut = { rig.trace.withLock { $0.append("S:timedOut") } }
        s.onReset = { rig.trace.withLock { $0.append("S:reset") } }
        let before = rig.traceSnapshot().count
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[1]))
        try await tick(rig, .seconds(3))
        try await rig.until { rig.traceSnapshot().contains("S:timedOut") }
        let after = Array(rig.traceSnapshot().dropFirst(before))
        let closeAt = after.firstIndex { $0.hasPrefix("L0:send(") && $0.contains("screen_close") }
        let openAt = after.lastIndex { $0.hasPrefix("L0:send(") && $0.contains("screen_open") }
        let notifyAt = after.firstIndex(of: "S:timedOut")
        XCTAssertNotNil(closeAt)
        XCTAssertNotNil(openAt)
        XCTAssertNotNil(notifyAt)
        if let c = closeAt, let o = openAt, let n = notifyAt {
            XCTAssertTrue(c < o && o < n, "閉じる → 開き直す → 知らせ（\(after)）")
        }
    }

    // MARK: 進めている最中の途中で積めなかった時

    /// 途中の矢印が積めなかった: 1つ目だけ受け付け、2つ目の矢印は断られる → 合図で始め直さず、3秒で諦める（screen_close と screen_open が1通ずつ）
    func testRefusedMiddleArrowGivesUpAtThreeSecondsFromLastStart() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 0))
        var timeouts = 0
        s.onProgressTimedOut = { timeouts += 1 }
        link.setAcceptsOnly(next: 1)
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[3]))
        XCTAssertEqual(acceptedCount(link, "screen_input"), 1, "1つ目の矢印は受け付けた")
        try await tick(rig, .seconds(1))
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 1))
        XCTAssertEqual(attemptedInputs(link).count, 2, "2つ目の矢印を試みて断られた")
        XCTAssertEqual(acceptedCount(link, "screen_input"), 1)
        link.setAcceptsOnly(next: nil)
        try await tick(rig, .seconds(1))
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 2))
        XCTAssertEqual(attemptedInputs(link).count, 2, "断られた後の合図では、もう送らない")
        XCTAssertTrue(s.progressing, "まだ開き直さない")
        try await tick(rig, .seconds(1))
        XCTAssertEqual(timeouts, 0, "合図で始め直していないので、t=3 では鳴らない")
        try await tick(rig, .seconds(1))
        try await rig.until { timeouts == 1 }
        XCTAssertEqual(acceptedCount(link, "screen_close"), 1)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 2)
        XCTAssertFalse(s.progressing)
    }

    /// 最後の Enter が積めなかった: Enter を断られても、同じ一覧が来ても送り直さず、4秒目（目当てに着いた合図から3秒）で諦める
    func testRefusedFinalEnterDoesNotResendAndGivesUpLate() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        var timeouts = 0
        s.onProgressTimedOut = { timeouts += 1 }
        link.setAcceptsOnly(next: 1)
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[1]))
        try await tick(rig, .seconds(1))
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 1))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown, Self.keyEnter], "Enter を試みて断られた")
        XCTAssertEqual(acceptedInputs(link), [Self.keyDown])
        link.setAcceptsOnly(next: nil)
        try await tick(rig, .seconds(1))
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 1))
        try await tick(rig, .seconds(1))
        XCTAssertEqual(attemptedInputs(link).count, 2, "Enter は送り直さない")
        XCTAssertEqual(timeouts, 0)
        try await tick(rig, .seconds(1))
        try await rig.until { timeouts == 1 }
        XCTAssertEqual(acceptedCount(link, "screen_open"), 2)
        XCTAssertNil(s.menu, "menu を出し直さない")
    }

    /// 1歩の途中で断られた後に空の合図が来たら、3秒を待たず下ろす。開き直さない
    func testRefusedThenNoneDropsWithoutReopen() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 0))
        link.setAcceptsOnly(next: 1)
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[3]))
        try await tick(rig, .seconds(1))
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 1))
        link.setAcceptsOnly(next: nil)
        try await showNone(rig, link)
        XCTAssertFalse(s.progressing)
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1, "開き直さない")
        XCTAssertEqual(acceptedCount(link, "screen_close"), 0)
    }

    /// 1歩の途中で断られた後に、押した行の無い一覧が来たら、下ろして、その一覧を出す。開き直さない
    func testRefusedThenMissingRowDropsAndShowsList() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 0))
        link.setAcceptsOnly(next: 1)
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[3]))
        try await tick(rig, .seconds(1))
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 1))
        link.setAcceptsOnly(next: nil)
        try await show(rig, link, menuJSON([Row(label: "a"), Row(label: "x")], sel: 0))
        XCTAssertFalse(s.progressing)
        XCTAssertEqual(s.menu?.items.map(\.label), ["a", "x"])
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1, "開き直さない")
    }

    // MARK: 送り先が古くなった時

    /// 送り先が古くても、PC が別の物（空の合図）に替われば、Enter の前に下ろす（3秒を待たず、開き直さない）
    func testStaleTargetDroppedByNoneBeforeEnter() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[3]))
        s.setDisplayable(false)
        s.setDisplayable(true)
        s.viewSize(cols: 80, rows: 24)
        try await showNone(rig, link)
        XCTAssertFalse(s.progressing)
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown], "Enter は送らない")
        XCTAssertEqual(acceptedCount(link, "screen_open"), 1, "開き直さない")
    }

    /// 送り先が古くても、PC が別の物（ダイアログ）に替われば、下ろしてダイアログを出す
    func testStaleTargetDroppedByDialogShowsDialog() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[3]))
        s.setDisplayable(false)
        s.setDisplayable(true)
        s.viewSize(cols: 80, rows: 24)
        try await show(rig, link, dialogJSON(title: "別の問い"))
        XCTAssertFalse(s.progressing)
        XCTAssertEqual(s.dialog?.title, "別の問い")
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown])
    }

    /// 送り先が古くて、対応する行が無い一覧 → 矢印も Enter も 0通、進めている最中は下りて、その一覧が出る
    func testStaleTargetMissingRowShowsListWithoutKeys() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABCDE, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[3]))
        s.setDisplayable(false)
        s.setDisplayable(true)
        s.viewSize(cols: 80, rows: 24)
        try await flushSize(rig, link, 0)
        try await show(rig, link, menuJSON([Row(label: "a"), Row(label: "x")], sel: 0))
        XCTAssertFalse(s.progressing)
        XCTAssertEqual(s.menu?.items.map(\.label), ["a", "x"])
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown], "矢印も Enter も送らない")
    }

    // MARK: 手元の覚えを消す所

    /// 空の合図・行がもう無い一覧で、メニューの番号が消え、進めている最中も下りる（ア）
    func testNoneClearsMenuNumberAndProgress() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        XCTAssertNotNil(s.nativeShownID)
        try await showNone(rig, link)
        XCTAssertNil(s.menu)
        XCTAssertNil(s.nativeShownID)
        XCTAssertFalse(s.progressing)
    }

    /// 画面を閉じる・PC を替える・端末の付け替えでは、メニューの番号と進めている最中が消える（イ）
    func testScreenEndingActionsClearMenuAndProgress() async throws {
        let actions: [(String, (ScreenSession, Rig) -> Void)] = [
            ("sweep ①", { s, _ in s.sweep(.transportLost(source: "A")) }),
            ("sweep .all", { s, _ in s.sweep(.all) }),
            ("terminalReplaced", { s, _ in s.terminalReplaced() }),
        ]
        for (name, act) in actions {
            let (rig, s) = try await fixture()
            let link = rig.links.made[0]
            try await openScreen(rig, s, link)
            try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
            s.chooseMenu(item: try XCTUnwrap(s.menu?.items[2]))
            XCTAssertTrue(s.progressing, name)
            act(s, rig)
            XCTAssertFalse(s.progressing, "\(name): 進めている最中が下りる")
            XCTAssertNil(s.nativeShownID, "\(name): 番号が消える")
            XCTAssertNil(s.screenId, name)
        }
    }

    /// 画面の番号が消える（今の画面の screen_closed）と、メニューの番号と進めている最中が消える（イ）
    func testCurrentScreenClosedClearsMenu() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        XCTAssertNotNil(s.nativeShownID)
        _ = s.handle(message: screenClosed(5), source: "A", generation: 1)
        XCTAssertNil(s.nativeShownID)
        XCTAssertNil(s.menu)
        XCTAssertFalse(s.progressing)
    }

    /// PC を選び替えると、メニューの番号が消える（イ）。選び替えた先の PC のメニューは無い
    func testSelectOtherPCClearsMenu() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        let linkA = rig.links.made[0]
        try await openScreen(rig, s, linkA)
        try await show(rig, linkA, menuJSON(Self.rowsABC, sel: 0))
        XCTAssertNotNil(s.nativeShownID)
        s.select(source: "B")
        XCTAssertNil(s.nativeShownID)
        XCTAssertNil(s.menu)
        XCTAssertFalse(s.progressing)
    }

    /// 表示できなくなっても、今見ていない PC の片付けや、保存の印では、メニューも進めている最中も変わらない
    func testDisplayAndOtherPCEventsKeepMenuAndProgress() async throws {
        let (rig, s) = try await fixture(["A", "B"])
        let linkA = rig.links.made[0]
        try await openScreen(rig, s, linkA)
        try await show(rig, linkA, menuJSON(Self.rowsABCDE, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[3]))
        XCTAssertTrue(s.progressing)
        s.setDisplayable(false)
        XCTAssertTrue(s.progressing, "表示できない間も、進めている最中は変わらない")
        s.sweep(.machine(source: "B", reason: .operateExpired))
        XCTAssertTrue(s.progressing, "今見ていない PC の片付けでは変わらない")
        XCTAssertFalse(s.fileReplyUnclear(source: "B"), "数が 0 なので何もしない")
        XCTAssertTrue(s.progressing)
        XCTAssertEqual(acceptedCount(linkA, "screen_close"), 0, "表示できないだけでは閉じない")
    }

    /// Enter の後は、一覧が動いても（PC が作り直して選びが替わっても）何も送らない（合図まで待つ）
    func testNothingSentAfterEnterWhenListMoves() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[1]))
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 1))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown, Self.keyEnter])
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 2))
        XCTAssertEqual(attemptedInputs(link), [Self.keyDown, Self.keyEnter], "Enter の後は、選びが替わっても送らない")
        XCTAssertTrue(s.progressing)
    }

    /// 目当ての行が既に選ばれていれば、Enter だけを送る。その後に一覧の選びが動いても、何も送らない
    func testEnterOnSelectedRowThenMoveSendsNothing() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 1))
        s.chooseMenu(item: try XCTUnwrap(s.menu?.items[1]))
        XCTAssertEqual(attemptedInputs(link), [Self.keyEnter], "選んでいる行なので Enter だけ")
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 2))
        XCTAssertEqual(attemptedInputs(link), [Self.keyEnter], "矢印を送らない")
        XCTAssertTrue(s.progressing)
    }

    /// 描いた後に一覧が替わったら、古い行（同じ場所でも中身が違う）は選べない。何も送らず、進めている最中にもしない
    func testStaleItemFromOldListSendsNothing() async throws {
        let (rig, s) = try await fixture()
        let link = rig.links.made[0]
        try await openScreen(rig, s, link)
        try await show(rig, link, menuJSON(Self.rowsABC, sel: 0))
        let old = try XCTUnwrap(s.menu?.items[2])
        try await show(rig, link, menuJSON([Row(label: "a"), Row(label: "b"), Row(label: "x")], sel: 0))
        s.chooseMenu(item: old)
        XCTAssertEqual(attemptedInputs(link), [], "古い行では何も送らない")
        XCTAssertFalse(s.progressing)
    }
}
