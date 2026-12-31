import XCTest
import IkesuCore
import IkesuFeatures
import IkesuProtocol
import IkesuLink
@MainActor final class ScreenModelTests: XCTestCase {
    /// モデルは AppModel を弱く持つ。試験の間ずっと生かしておく
    private var kept: AppModel?
    /// 端末は弱く持たれるので、試験の間ずっと生かしておく
    private var stub: ScreenTerminalStub?
    func testSeams() async {
        let w = World(); let app = AppModel(w.deps())
        let s = ScreenModel(app: app); let k = ExtraKeysModel(app: app); let i = InputLineModel(app: app, keys: k)
        let n = NativeUiModel(app: app); let f = FileSendModel(app: app)
        _ = [k, f] as [any LockSweeping]; _ = n.shownID; _ = s.status?.inputEnabled
        let voice = VoiceModel(app: app)
        await voice.startForScreen(restoreToInputLine: { i.restore($0) })?.value
        s.reopenTapped(); s.screenSheetChanged(shown: false); s.panelLayoutChanged(shown: true, compactWidth: true)
        k.touchDown(ExtraKeys.fixedRow[0], y: 0); k.touchUp(); _ = k.handleLabel(visible: [])
        XCTAssertEqual(s.status?.button, .addMachine)
        _ = ScreenStatus.resolve(.init(machineName: nil, keyError: false, auth: .disconnected, lost: .none, isOpening: false, canInput: false, hasLastScreen: false, displayable: true, manualReopenRequired: false))
        _ = KeyFocusPolicy.forwardsCtrlTab(focus: .terminalInput)
    }

    private func sentInputs(_ link: FakeLink) -> [Data] {
        link.sent.compactMap { m -> Data? in
            guard m["type"]?.stringValue == "screen_input", let d = m["data"]?.stringValue else { return nil }
            return Data(base64Encoded: d)
        }
    }

    /// PC を1台（操作できる）と、画面を1つ開いた状態
    private func openedScreenModel() async throws -> (AppModel, World, FakeLink, ScreenModel) {
        let (app, w) = startedApp()
        let t = ScreenTerminalStub()
        stub = t
        app.attachTerminal(t)
        t.onSize?(80, 24)
        let link = try await addOperable(app, w, machineOf("a"))
        try await waitFor { link.sent.contains { $0["type"]?.stringValue == "screen_open" } }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
        try await waitFor { app.screen.screenId == 5 }
        kept = app
        return (app, w, link, ScreenModel(app: app))
    }

    func testNoPCShowsRow01AddButtonAndDisablesTheInput() {
        let app = AppModel(World().deps())
        kept = app
        let s = ScreenModel(app: app)
        XCTAssertEqual(s.status?.button, .addMachine, "PC が無い: 表の 1 の行")
        XCTAssertEqual(s.status?.text, "PC が登録されていません。PC を登録してください。")
        XCTAssertEqual(s.inputFieldEnabled, false, "PC が無い間は、入力欄を無効（手順が隠れないように）")
        XCTAssertEqual(s.machineName, "")
    }

    func testOperableScreenHasNoStatusAndSendHintPlaceholder() async throws {
        let (_, _, _, s) = try await openedScreenModel()
        XCTAssertNil(s.status, "操作できて画面がある時は、表の文を出さない")
        XCTAssertEqual(s.inputPlaceholder, "ここに打って Enter で送る（空で Enter は改行を送る）")
        XCTAssertTrue(s.inputFieldEnabled)
        XCTAssertTrue(s.screenOperable)
        XCTAssertEqual(s.machineName, "PC a", "操作できる間は閲覧のみの印を付けない")
    }

    /// 画面の番号が無い間（開く前・閉じた後）は、操作できない。外付けキーを取らない（currentTarget は変えない = ファイルを預かる用途）
    func testScreenOperableNeedsAScreenNumber() async throws {
        let (app, w) = startedApp()
        kept = app
        let link = try await addOperable(app, w, machineOf("a"))
        let s = ScreenModel(app: app)
        XCTAssertNil(app.screen.screenId, "前提: 開く前は、画面の番号が無い")
        XCTAssertNotNil(app.screen.currentTarget(), "対照: 送り先（currentTarget）は、今までどおり返す")
        XCTAssertFalse(s.screenOperable, "開く前は、操作できない")

        let t = ScreenTerminalStub()
        stub = t
        app.attachTerminal(t)
        t.onSize?(80, 24)
        try await waitFor { link.sent.contains { $0["type"]?.stringValue == "screen_open" } }
        link.emit(.message(jmsg("screen_opened", ["screen": .int(5)])))
        try await waitFor { app.screen.screenId == 5 }
        XCTAssertTrue(s.screenOperable, "開いたら操作できる")

        link.emit(.message(jmsg("screen_closed", ["screen": .int(5)])))
        try await waitFor { app.screen.screenId == nil }
        XCTAssertFalse(s.screenOperable, "閉じた後は、操作できない")
    }

    /// 読む画面が無い間（中央に文を出す行）は、操作できなくても名前だけ
    func testMachineNameHasNoMarkWhileThereIsNoScreenToRead() async throws {
        let (app, w) = startedApp()
        kept = app
        let link = try await addHandshaken(app, w, machineOf("a"))
        let s = ScreenModel(app: app)
        XCTAssertEqual(s.status?.place, .center, "前提: 鍵がかかっていて、画面が無い（表の 9 の行）")
        XCTAssertEqual(s.machineName, "PC a", "鍵がかかっていても、画面が無ければ印を付けない")
        XCTAssertFalse(s.screenOperable)

        link.finish(LinkClose(kind: .timeout))
        try await waitFor { app.connections.sources["a"]?.auth == .disconnected }
        XCTAssertEqual(s.status?.place, .center, "前提: 切れていて、画面が無い（表の 7 の行）")
        XCTAssertEqual(s.machineName, "PC a", "切れていても、画面が無ければ印を付けない")
    }

    /// 最後の画面を残して帯を出している間（表の 6・8 の行）だけ、名前に「（閲覧のみ）」が付く。8 の行のボタンは「操作再開」で、押すと認証が出る
    func testMachineNameIsMarkedAndTheBannerResumesWhileTheLastScreenIsReadOnly() async throws {
        let (app, w, link, s) = try await openedScreenModel()
        link.emit(.message(jmsg("screen_data", ["screen": .int(5), "data": .string(Data("$ ".utf8).base64EncodedString())])))
        try await waitFor { app.screen.hasLastScreen }
        XCTAssertEqual(s.machineName, "PC a", "操作できる間は、印を付けない")

        link.finish(LinkClose(kind: .timeout))
        try await waitFor { app.connections.sources["a"]?.auth == .disconnected }
        XCTAssertEqual(s.status?.text, "回線が切れました · 再接続中（閲覧のみ）")
        XCTAssertEqual(s.machineName, "PC a（閲覧のみ）", "切れて最後の画面を読んでいる間は、印を付ける")

        w.key.signing.setOutcome(.cancelled)
        app.connections.connectDisconnected()
        try await waitFor { w.links.made.count == 2 }
        w.links.made[1].emit(.ready(handshakeHash: Data(repeating: 2, count: 64)))
        try await waitFor { app.connections.sources["a"]?.auth == .headingsOnly }
        XCTAssertEqual(s.status?.button, .resume, "つなぎ直して鍵がかかっている間のボタンは「操作再開」")
        XCTAssertEqual(s.machineName, "PC a（閲覧のみ）", "つなぎ直しても、操作できるまでは印を付ける")
    }

    /// 状態の文のボタンが、行ごとの動きを1回だけ起こす
    func testStatusButtonsDoWhatTheirRowSays() async throws {
        let (app, w) = startedApp()
        kept = app
        let s = ScreenModel(app: app)
        s.statusTapped(.none)
        XCTAssertFalse(app.ui.showSettings, "ボタンの無い行は、何もしない")
        s.statusTapped(.openSettings)
        XCTAssertTrue(app.ui.showSettings, "「設定を開く」は、設定を開く")
        app.closeSettings()

        // 前の認証が出ている最中に押した印は、やめた時に下りる。何度押しても、終わった後の1回で認証が1つ出ることを見る
        w.key.signing.setOutcome(.cancelled)
        _ = try await addHandshaken(app, w, machineOf("a"))
        try await waitFor { w.key.signing.calls == 1 }   // つながった直後の自動の1回
        for (button, calls) in [(ScreenStatus.Button.unlock, 2), (.resume, 3)] {
            try await waitFor {
                if w.key.signing.calls < calls { s.statusTapped(button) }
                return w.key.signing.calls == calls
            }
        }
    }

    func testMachineChoicesMarkDisconnectedMachinesAfterLinkDrops() async throws {
        let (app, w) = startedApp()
        kept = app
        let link = try await addOperable(app, w, machineOf("a"))
        link.finish(LinkClose(kind: .timeout))
        try await waitFor { app.connections.sources["a"]?.auth == .disconnected }
        let s = ScreenModel(app: app)
        XCTAssertEqual(s.machineChoices.map { $0.label }, ["PC a（未接続）"], "切れた PC は未接続と出す")
    }

    /// 件数の合計は、ベルの数字と同じ（全部の PC がつながっている時）
    func testCountsOfAllConnectedMachinesSumToTheBellCount() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("a"))
        let c = try await addOperable(app, w, machineOf("c"))
        a.emit(.message(jmsg("snapshot", ["decisions": .array([
            .object(["id": .string("x1"), "title": .string("題"), "notify": .bool(true)]),
            .object(["id": .string("x2"), "title": .string("題"), "notify": .bool(true)]),
        ])])))
        c.emit(.message(jmsg("snapshot", ["decisions": .array([
            .object(["id": .string("y1"), "title": .string("題"), "notify": .bool(true)]),
        ])])))
        try await waitFor { app.store.items.count == 3 }
        let s = ScreenModel(app: app)
        kept = app
        let counts = s.machineChoices.compactMap { $0.count }
        XCTAssertEqual(counts.reduce(0, +), s.decisionCount, "PC ごとの数の合計 = ベルの数字")
        XCTAssertEqual(s.decisionCount, 3)
    }

    /// 件数（U10）: つながっている PC は、その PC の判断待ちの数。つながっていない PC は nil
    func testMachineChoicesCountDecisionsOfConnectedMachinesOnly() async throws {
        let (app, w) = startedApp()
        let a = try await addOperable(app, w, machineOf("a"))
        let c = try await addOperable(app, w, machineOf("c"))   // つながっている別の PC（件数が PC ごとに分かれることを見る）
        try app.addMachine(machineOf("b"))
        a.emit(.message(jmsg("snapshot", ["decisions": .array([
            .object(["id": .string("x1"), "title": .string("題"), "notify": .bool(true)]),
            .object(["id": .string("x2"), "title": .string("題"), "notify": .bool(true)]),
        ])])))
        c.emit(.message(jmsg("snapshot", ["decisions": .array([
            .object(["id": .string("y1"), "title": .string("題"), "notify": .bool(true)]),
        ])])))
        try await waitFor { app.store.items.count == 3 }
        let s = ScreenModel(app: app)
        kept = app
        XCTAssertEqual(s.machineChoices.map { $0.count }, [2, 1, nil], "a は2件、c は1件、未接続の b は nil")
    }

    func testMachineChoicesMarkDisconnectedMachines() async throws {
        let (app, w) = startedApp()
        _ = try await addOperable(app, w, machineOf("a"))
        try app.addMachine(machineOf("b"))
        let s = ScreenModel(app: app)
        kept = app
        XCTAssertEqual(s.machineChoices.map { $0.label }, ["PC a", "PC b（未接続）"])
        XCTAssertEqual(s.machineChoices.map { $0.name }, ["PC a", "PC b"], "名前には、（未接続）を付けない")
        app.selectMachine(id: "a")
        XCTAssertEqual(s.machineChoices.map { $0.isCurrent }, [true, false], "今見ている PC だけに印を付ける")
        app.selectMachine(id: "b")
        XCTAssertEqual(s.machineChoices.map { $0.isCurrent }, [false, true], "替えると、印も移る")
    }

    func testSpaceNameOnlyWhileScreenIdExists() async throws {
        let (_, _, _, s) = try await openedScreenModel()
        XCTAssertEqual(s.spaceName, "", "スペース名は、画面の番号があるときだけ")
    }

    func testDecisionCountStartsAtZero() {
        let app = AppModel(World().deps())
        kept = app
        XCTAssertEqual(ScreenModel(app: app).decisionCount, 0)
    }

    func testMenuTappedSendsF12() async throws {
        let (_, _, link, s) = try await openedScreenModel()
        s.menuTapped()
        XCTAssertEqual(sentInputs(link), [KeyBytes.code(.f(12), mods: [], cursorApp: false)!], "≡ は F12 を送る")
    }

    func testMenuTappedFailureShowsToast() {
        let app = AppModel(World().deps())
        kept = app
        ScreenModel(app: app).menuTapped()
        XCTAssertNotNil(app.ui.toast, "送れなかった時は知らせる")
    }

    /// 送れなかった時に認証を始めるのは、見ている PC に鍵がかかっている時だけ（切れている・画面が無い時に、鍵のかかった別の PC の認証を出さない）
    func testFailedMenuTapAuthenticatesOnlyTheLockedViewedPC() async throws {
        for reason in ["切れている", "画面が無い", "鍵"] {
            let (app, w, link, s) = try await openedScreenModel()
            if reason == "鍵" {
                app.connections.lock(source: "a", reason: .operateRequired)
            } else {
                _ = try await addHandshaken(app, w, machineOf("b"))
                if reason == "切れている" {
                    link.finish(LinkClose(kind: .other))
                    try await waitFor { app.connections.sources["a"]?.auth == .disconnected }
                } else {
                    link.emit(.message(jmsg("screen_closed", ["screen": .int(5)])))
                    try await waitFor { app.screen.screenId == nil }
                }
                XCTAssertEqual(app.connections.sources["b"]?.auth, .headingsOnly, "前提: B は認証を待っている")
            }
            let before = w.key.signing.calls
            s.menuTapped()
            await settle()
            XCTAssertNotNil(app.ui.toast, reason)
            XCTAssertEqual(w.key.signing.calls - before, reason == "鍵" ? 1 : 0, reason)
        }
    }

    func testPanelLayoutChangedSetsCompactWidth() {
        let app = AppModel(World().deps())
        kept = app
        let s = ScreenModel(app: app)
        s.panelLayoutChanged(shown: false, compactWidth: true)
        XCTAssertTrue(app.ui.compactWidth)
        s.panelLayoutChanged(shown: false, compactWidth: false)
        XCTAssertFalse(app.ui.compactWidth)
    }

    func testScreenSheetChangedSetsUIFlag() {
        let app = AppModel(World().deps())
        kept = app
        let s = ScreenModel(app: app)
        s.screenSheetChanged(shown: true)
        XCTAssertTrue(app.ui.screenSheet)
        s.screenSheetChanged(shown: false)
        XCTAssertFalse(app.ui.screenSheet)
    }

    func testReopenTappedAfterScreenClosedOpensAgain() async throws {
        let (_, _, link, s) = try await openedScreenModel()
        link.emit(.message(jmsg("screen_closed", ["screen": .int(5)])))
        try await waitFor { s.status?.button == .reopen }
        XCTAssertEqual(s.status?.text, "PC の画面が開いていません", "閉じられたら、開き直すボタンを出す")
        let before = link.sent.filter { $0["type"]?.stringValue == "screen_open" }.count
        s.reopenTapped()
        try await waitFor { link.sent.filter { $0["type"]?.stringValue == "screen_open" }.count > before }
        XCTAssertGreaterThan(link.sent.filter { $0["type"]?.stringValue == "screen_open" }.count, before)
    }

    private func uiSignal(_ json: String) -> JSONValue {
        let b = Data([0x1B]) + Data("]7767;ikesu-ui;".utf8) + Data(Data(json.utf8).base64EncodedString().utf8) + Data([0x07])
        return jmsg("screen_data", ["screen": .int(5), "data": .string(b.base64EncodedString())])
    }

    func testUnauthorizedCloseShowsRow04() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("a"))
        kept = app
        let s = ScreenModel(app: app)
        link.finish(LinkClose(kind: .unauthorized))
        try await waitFor { s.status?.text == "中継に入れませんでした" }
        XCTAssertEqual(s.status?.button, ScreenStatus.Button.none)
    }

    func testRevokedCloseShowsRow03WithDisabledInput() async throws {
        let (app, w) = startedApp()
        let link = try await addOperable(app, w, machineOf("a"))
        kept = app
        let s = ScreenModel(app: app)
        link.finish(LinkClose(kind: .revoked))
        try await waitFor { s.status?.text == "この端末は PC の登録から外されています。もう一度登録してください" }
        XCTAssertEqual(s.inputFieldEnabled, false)
    }

    func testSpaceNameIsEmptyWhileScreenIdIsGone() async throws {
        let (_, w, link, s) = try await openedScreenModel()
        link.emit(.message(uiSignal(#"{"kind":"panes","cols":80,"rows":24,"panes":[],"space":"work"}"#)))
        try await waitFor { s.spaceName == "work" }
        link.finish(LinkClose(kind: .timeout))
        await settle()
        _ = w
        XCTAssertEqual(s.spaceName, "", "画面の番号が無い間は、スペース名を出さない")
    }

    // MARK: スペースの一覧の間（帯は × と「<PC> のスペース」、下の段は「PC」「設定」）

    /// panes の合図を届けて、読み終わるまで待つ
    private func emitPanes(_ link: FakeLink, _ app: AppModel, _ json: String) async throws {
        let before = app.screen.panes
        link.emit(.message(uiSignal(json)))
        try await waitFor { app.screen.panes != before }
    }

    /// 幅の狭い画面で、ペインが空で spaces が立った時だけ、一覧の間とみなす。閉じると戻る
    func testSpacesShownOnlyWhileTheListCoversANarrowScreen() async throws {
        let (app, w, link, s) = try await openedScreenModel()
        app.ui.compactWidth = true
        try await resize(app, w, link, cols: 50)
        try await emitPanes(link, app, #"{"kind":"panes","cols":50,"rows":24,"panes":[{"id":1,"x":1,"y":3,"w":48,"h":20}],"spaces":false,"space":"work"}"#)
        XCTAssertFalse(s.spacesShown, "ペインが出ている間")
        XCTAssertEqual(s.barSpaceName, "", "PC がすぐ下の行に描くので、帯には出さない")
        XCTAssertEqual(s.spaceName, "work", "読み上げの用の名前は残る")
        try await emitPanes(link, app, #"{"kind":"panes","cols":50,"rows":24,"panes":[],"spaces":true,"space":"work"}"#)
        XCTAssertTrue(s.spacesShown, "一覧が開いた")
        XCTAssertEqual(s.plainMachineName, "PC a")
        app.ui.compactWidth = false
        XCTAssertFalse(s.spacesShown, "広い幅では替えない")
        app.ui.compactWidth = true
        try await emitPanes(link, app, #"{"kind":"panes","cols":50,"rows":24,"panes":[],"spaces":false,"space":"work"}"#)
        XCTAssertFalse(s.spacesShown, "メニュー・検索が重なっている間は、spaces が立たない")
        try await emitPanes(link, app, #"{"kind":"panes","cols":50,"rows":24,"panes":[],"spaces":true,"space":"work"}"#)
        link.finish(LinkClose(kind: .timeout))
        try await waitFor { !s.screenOperable }
        XCTAssertFalse(s.spacesShown, "操作できない間は、入力欄と状態の文を隠さない")
    }

    /// 端末の大きさが替わり、PC へ知らせた所まで進める
    private func resize(_ app: AppModel, _ w: World, _ link: FakeLink, cols: Int, rows: Int = 24) async throws {
        app.screen.viewSize(cols: cols, rows: rows)
        try await waitFor {
            w.clock.advance(by: .milliseconds(200))
            return link.sent.last { $0["type"]?.stringValue == "screen_resize" }?["cols"]?.intValue == Int64(cols)
        }
    }
    private func phoneLayout(_ cols: Int) -> String {
        #"{"kind":"panes","cols":\#(cols),"rows":24,"panes":[{"id":1,"x":1,"y":3,"w":\#(cols - 2),"h":20}],"spaces":false,"space":"work"}"#
    }
    /// 広い画面用（下に操作の1行）。list = 左に一覧が並ぶ
    private func wideLayout(_ cols: Int, list: Bool = false) -> String {
        let x = list ? 21 : 1
        return #"{"kind":"panes","cols":\#(cols),"rows":24,"panes":[{"id":1,"x":\#(x),"y":3,"w":\#(cols - 1 - x),"h":19}],"spaces":\#(list),"space":"work"}"#
    }
    private func covered(_ cols: Int, list: Bool) -> String {
        #"{"kind":"panes","cols":\#(cols),"rows":24,"panes":[],"spaces":\#(list),"space":"work"}"#
    }

    /// 左に一覧が並ぶ画面では、小窓や通知が重なってペインが空になっても、一覧の間とみなさない。
    /// 幅の境目は PC の設定で替わる（0 = いつも広い画面用）ので、60列でも「左に並ぶ一覧」の事がある。先に一覧が閉じていて、小窓の間に開いた時も同じ
    func testSpacesShownIgnoresTheSidebarOfAWideScreen() async throws {
        let (app, w, link, s) = try await openedScreenModel()
        app.ui.compactWidth = true
        try await resize(app, w, link, cols: 60)
        try await emitPanes(link, app, covered(60, list: true))
        XCTAssertFalse(s.spacesShown, "まだ形が分からない間は、入力欄を隠さない")
        XCTAssertEqual(s.barSpaceName, "work", "形が分からない間は、帯に名前を出す")
        try await emitPanes(link, app, wideLayout(60))
        try await emitPanes(link, app, covered(60, list: false))
        try await emitPanes(link, app, covered(60, list: true))
        XCTAssertFalse(s.spacesShown, "小窓が出ている間に、左の一覧を開いた")
        XCTAssertEqual(s.barSpaceName, "work", "広い画面用では、PC が名前を上に描かないので、帯に出す")
        try await emitPanes(link, app, wideLayout(60, list: true))
        try await emitPanes(link, app, covered(60, list: true))
        XCTAssertFalse(s.spacesShown, "左に並んでいる一覧に、通知が重なった")
    }

    /// 境目の幅を PC の設定で広げてある時（70列）も、スマホ用の形で届いていれば、一覧の間とみなす。大きさが替わる途中の、前の範囲のままの知らせでは決め直さない
    func testSpacesShownFollowsTheShapeNotAFixedWidth() async throws {
        let (app, w, link, s) = try await openedScreenModel()
        app.ui.compactWidth = true
        try await resize(app, w, link, cols: 70)
        try await emitPanes(link, app, phoneLayout(70))
        XCTAssertEqual(s.barSpaceName, "")
        try await emitPanes(link, app, phoneLayout(70).replacingOccurrences(of: #""rows":24"#, with: #""rows":30"#))
        try await emitPanes(link, app, covered(70, list: true))
        XCTAssertTrue(s.spacesShown, "70列でも、スマホ用の形で描いている")
        try await emitPanes(link, app, wideLayout(70))
        try await emitPanes(link, app, covered(70, list: true))
        XCTAssertFalse(s.spacesShown, "PC の設定が替わり、同じ幅が広い画面用になった")
    }

    /// 一覧の間に、設定で文字を小さくして幅が広がった時。PC は、範囲の無い間は知らせを省くことがあるので、送った大きさで見る。
    /// 既定の境目（64列）までは一覧の間のまま。広い画面用で描く幅まで広がったら、小窓が重なっていて何も届かなくても、入力欄を戻す
    func testSpacesShownFollowsTheSizeSentToThePC() async throws {
        let (app, w, link, s) = try await openedScreenModel()   // 80列で開いている
        app.ui.compactWidth = true
        try await emitPanes(link, app, wideLayout(80, list: true))
        try await resize(app, w, link, cols: 50)
        try await emitPanes(link, app, phoneLayout(50))
        try await emitPanes(link, app, covered(50, list: true))
        XCTAssertTrue(s.spacesShown)
        try await resize(app, w, link, cols: 58)
        XCTAssertTrue(s.spacesShown, "文字を1段小さくした: PC は何も知らせないが、一覧は開いたまま")
        try await resize(app, w, link, cols: 72)
        XCTAssertFalse(s.spacesShown, "境目を越えて広がった: 知らせが無くても、入力欄を戻す")
        try await resize(app, w, link, cols: 50)
        XCTAssertTrue(s.spacesShown, "元の幅に戻した")
    }

    /// 0台の画面のボタンは、「PC を追加」を開く
    func testAddMachineButtonOpensTheAddMachinePage() {
        let app = AppModel(World().deps())
        kept = app
        ScreenModel(app: app).statusTapped(.addMachine)
        XCTAssertTrue(app.ui.showMachines && app.ui.addingMachine)
        XCTAssertFalse(app.ui.showSettings)
    }

    func testMachinesWithoutSelectionIsNotRow01() throws {
        let (app, _) = startedApp()
        try app.addMachine(machineOf("b"))
        kept = app
        let s = ScreenModel(app: app)
        XCTAssertNotEqual(s.status?.button, .addMachine, "PC が登録されていれば、行 1 ではない")
    }

    func testKeyErrorShowsRow02WhenMachinesExist() throws {
        let (app, w) = startedApp()
        kept = app
        try app.addMachine(machineOf("a"))
        w.key.setFailures(publicSPKI: nil, reset: .failed)
        app.regenerateOperateKey()
        let s = ScreenModel(app: app)
        XCTAssertEqual(s.status?.text, "鍵を作れませんでした。設定で、もう一度作ってください。", "鍵の失敗は行 2")
    }

    func testDecisionCountCountsSnapshotItems() async throws {
        let (_, _, link, s) = try await openedScreenModel()
        link.emit(.message(jmsg("snapshot", ["decisions": .array([.object(["id": .string("d1"), "title": .string("t"), "notify": .bool(true)])])])))
        try await waitFor { s.decisionCount == 1 }
        XCTAssertEqual(s.decisionCount, 1)
    }

    func testNotDisplayableIsNotOperable() async throws {
        let (app, _, _, s) = try await openedScreenModel()
        XCTAssertTrue(s.screenOperable)
        app.screen.setDisplayable(false)
        XCTAssertFalse(s.screenOperable, "表示できない大きさでは、操作できない")
    }

    func testSpaceNameShownFromPanesWhileScreenOpen() async throws {
        let (_, _, link, s) = try await openedScreenModel()
        link.emit(.message(uiSignal(#"{"kind":"panes","cols":80,"rows":24,"panes":[],"space":"work"}"#)))
        try await waitFor { s.spaceName == "work" }
        XCTAssertEqual(s.spaceName, "work")
    }

    func testPanelOpenWideKeepsTerminalSizeSent() async throws {
        let (app, w, link, s) = try await openedScreenModel()
        s.panelLayoutChanged(shown: true, compactWidth: false)
        app.terminal?.onSize?(100, 30)
        try await waitFor { w.clock.waiting >= 1 }
        w.clock.advance(by: .seconds(1))
        try await waitFor { link.sent.contains { $0["type"]?.stringValue == "screen_resize" && $0["cols"]?.intValue == 100 } }
        XCTAssertTrue(link.sent.contains { $0["type"]?.stringValue == "screen_resize" && $0["cols"]?.intValue == 100 }, "パネルが広い間は、大きさを送る")
    }

    func testPanelOverCompactHidesTerminalSize() async throws {
        let (app, w, link, s) = try await openedScreenModel()
        s.panelLayoutChanged(shown: true, compactWidth: true)
        app.terminal?.onSize?(110, 40)
        await settle()
        w.clock.advance(by: .seconds(1))
        await settle()
        XCTAssertFalse(link.sent.contains { $0["type"]?.stringValue == "screen_resize" && $0["cols"]?.intValue == 110 }, "パネルが端末を隠している間は、大きさを送らない")
    }
}
