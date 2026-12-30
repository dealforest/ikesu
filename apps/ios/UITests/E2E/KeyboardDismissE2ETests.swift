import XCTest

/// キーボードを閉じる決まり（設計 6.3）の通し試験。本物の PC と中継を使う（E1 だけが流す）。
/// (a) 端末のなぞりで、キーボードが閉じ、打った文字が残り、端末が広がり、残った文字が PC に届く。
/// (b) 判断の詳細のコメントの欄で、本文をなぞると閉じ、コメントの文字が残る。
/// (c) 設定の接続情報の欄で、一覧をなぞると閉じ、欄の文字が残る。
/// (d) 短く押しただけでは、閉じない。
/// (e) 上下に分けたペインで、下をなぞったホイールは下だけに届き、PC の行数も増える。
/// (f) はじき続けて読んでいる途中でも、画面がキーボードの分まで広がる。
/// 写真は、試験の途中で XCTAttachment（画面全体の静止画）として残る。試験の後、.build の結果から取り出す。
@MainActor
final class KeyboardDismissE2ETests: E2ECase {
    private var fixtures: Fixtures {
        Fixtures(bridge: bridge, directory: e2eDirectory)
    }

    /// 起こして登録し、送れる状態まで待つ
    private func startRegistered() throws -> XCUIApplication {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        waitForScreenReady(app)
        return app
    }

    /// 写真（画面全体の静止画）を、試験の結果に残す
    private func photo(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// ⏎ を押す（押せるまで待つ）
    private func tapEnter(_ app: XCUIApplication) {
        let enter = element(app, "screen.enter")
        XCTAssertTrue(waitHittable(enter), "⏎ が押せない")
        enter.tap()
    }

    /// 1行ずつの中身（末尾の空行を除く）
    private func lines(_ text: String?) -> [String] {
        guard let text else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    /// PC で cat を始め、入力欄に文字を打てる状態にする（なぞりの後に打った文字を PC が受けるかを見るため）
    private func startCatOnPC(_ app: XCUIApplication, file: String) {
        let input = element(app, "screen.input")
        input.tap()
        input.typeText("cat > ~/\(file)")
        let enter = element(app, "screen.enter")
        enter.tap()
        enter.tap()
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", file) != nil }, "PC 側で cat が始まらない（\(file)）")
    }

    /// (a) 端末をなぞる → キーボードが閉じ、文字が残り、端末が広がり、Enter で文字が PC に届く
    func testTerminalDragClosesKeyboardKeepsTextAndSendsIt() throws {
        let app = try startRegistered()
        let file = "kb-a.txt"
        startCatOnPC(app, file: file)

        let input = element(app, "screen.input")
        input.tap()
        input.typeText("keep")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "キーボードが出ない")
        let terminal = element(app, "screen.terminal")
        let shownHeight = terminal.frame.height
        photo("kb-a-1-keyboard-shown")

        let start = terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -120)), withVelocity: .slow, thenHoldForDuration: 0.3)
        photo("kb-a-2-after-drag")

        XCTAssertTrue(waitGone(app.keyboards.firstMatch, timeout: 10), "なぞっても、キーボードが閉じない")
        XCTAssertEqual(input.value as? String, "keep", "閉じた後、打った文字が残っていない")
        XCTAssertTrue(waitUntil(within: 15) { terminal.frame.height > shownHeight },
                      "閉じた後も、端末の枠が広がらない: \(shownHeight) → \(terminal.frame.height)")
        photo("kb-a-3-after-resize")

        tapEnter(app)   // 文字だけを送る（改行は付かない）
        tapEnter(app)   // 欄が空の Enter が、改行を送る（S06 と同じ決まり）
        let arrived = waitUntil(within: 20) { self.lines(self.pcText("A", file)).contains("keep") }
        photo("kb-a-4-after-enter")
        XCTAssertTrue(arrived, "残した文字が PC に届かない: PC=\(self.pcText("A", file) ?? "無い") 入力欄=\((input.value as? String) ?? "nil")")
    }

    /// (d) 短く押しただけでは、キーボードを閉じない（2回押しは、ペインのメニューを出すので、ここでは使わない）
    func testShortPressKeepsKeyboard() throws {
        let app = try startRegistered()
        let input = element(app, "screen.input")
        input.tap()
        input.typeText("x")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "キーボードが出ない")
        let terminal = element(app, "screen.terminal")
        photo("kb-d-0-before-tap")
        terminal.tap()
        XCTAssertFalse(waitGone(app.keyboards.firstMatch, timeout: 3), "短く押しただけで、キーボードが閉じた")
        photo("kb-d-1-after-tap")
        XCTAssertEqual(input.value as? String, "x", "押した後、打った文字が残っていない")
    }

    /// (b) 判断の詳細のコメントの欄。本文をなぞると閉じ、コメントの文字が残る
    func testDecisionCommentScrollClosesKeyboardKeepsComment() throws {
        try fixtures.resetHost()
        try fixtures.setBiometry(.approve)
        let app = fixtures.launchFresh()
        try fixtures.registerA(app: app)
        try fixtures.ask("s5-1")
        let ask = Fixtures.asks["s5-1"]!
        XCTAssertTrue(try fixtures.waitForPending(title: ask.title, pc: "A", within: 30), "判断待ちが list A に出ない")
        XCTAssertTrue(element(app, "mark.screen.accepts").waitForExistence(timeout: 30), "画面が次の入力を受けられる状態にならない")
        XCTAssertTrue(openDecisionDetail(app, title: ask.title), "判断の詳細が出ない")
        XCTAssertTrue(waitHittable(bodyMarker(ask.marker, in: app), timeout: 30), "本文が出ない")
        let comment = element(app, "decisions.comment")
        let detailScroll = app.scrollViews.containing(.any, identifier: "decisions.comment").firstMatch
        XCTAssertTrue(scrollIntoView(comment, in: detailScroll, maxSwipes: 30, above: element(app, "mark.decisions.answerBar")), "コメントの欄が出ない")
        comment.tap()
        comment.typeText("kept")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "キーボードが出ない")
        photo("kb-b-1-comment-keyboard")

        // 本文の上（キーボードより上）から、上へなぞる
        let from = bodyMarker(ask.marker, in: app).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -160)), withVelocity: .slow, thenHoldForDuration: 0.3)
        photo("kb-b-2-after-scroll")

        XCTAssertTrue(waitGone(app.keyboards.firstMatch, timeout: 10), "本文をなぞっても、コメントのキーボードが閉じない")
        XCTAssertTrue(((comment.value as? String) ?? "").contains("kept"), "閉じた後、コメントの文字が残っていない: \(comment.value as? String ?? "nil")")
    }

    /// (c) 設定の接続情報の欄。一覧をなぞると閉じ、欄の文字が残る
    func testSettingsLinkFieldScrollClosesKeyboardKeepsText() throws {
        let app = try startRegistered()
        fixtures.openSettings(app)
        let link = element(app, "settings.linkInput")
        XCTAssertTrue(scrollIntoView(link, in: app), "接続情報の欄（settings.linkInput）が出ない")
        link.tap()
        link.typeText("abc")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "キーボードが出ない")
        photo("kb-c-1-settings-keyboard")

        // キーボードより上の所から、上へなぞる（キーボードの下の部品から始めると、一覧が動かない）
        let from = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -160)), withVelocity: .slow, thenHoldForDuration: 0.3)
        photo("kb-c-2-after-scroll")

        XCTAssertTrue(waitGone(app.keyboards.firstMatch, timeout: 10), "設定の一覧をなぞっても、キーボードが閉じない")
        XCTAssertTrue(((link.value as? String) ?? "").contains("abc"), "閉じた後、欄の文字が残っていない")
    }

    /// PC の命令をペインで打つ（pane-run。Enter で実行される）
    private func paneRun(_ id: String, _ command: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let r = try bridge.run(["pane-run", "A", id, command])
        XCTAssertEqual(r.rc, 0, "pane-run が失敗: \(r.err)", file: file, line: line)
    }

    /// ファイルに届いたホイールの数（ESC [ < の並び。無ければ 0）
    private func wheelCount(_ file: String) -> Int {
        (pcText("A", file) ?? "").components(separatedBy: "\u{1B}[<").count - 1
    }

    /// 下のペインの中を、指を1本で1回なぞって離す（離す操作は、この1回だけ）
    private func dragLowerPane(_ app: XCUIApplication, fromY: CGFloat, distance: CGFloat) {
        let terminal = element(app, "screen.terminal")
        let start = terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: fromY))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -distance)), withVelocity: .slow, thenHoldForDuration: 0.6)
    }

    /// 下のペインの PC 側の行数（stty size の1つ目。読めなければ nil）
    private func lowRows() -> Int? {
        guard let text = pcText("A", "size-low.txt") else { return nil }
        return text.split(whereSeparator: { $0.isWhitespace }).first.flatMap { Int($0) }
    }

    /// 行数が条件を満たす値を、読めた時点で返す（最大20秒。読んだ値をそのまま使い、もう一度読まない）
    private func waitLowRows(where ok: (Int) -> Bool) -> Int? {
        var found: Int?
        _ = waitUntil(within: 20) {
            guard let rows = self.lowRows(), ok(rows) else { return false }
            found = rows
            return true
        }
        return found
    }

    /// 上下に分け、両方のペインでホイールを数え、下のペインの行数を書き続ける
    private func startSplitCounters() throws {
        let split = try bridge.run(["pane-split", "A"])
        XCTAssertEqual(split.rc, 0, "pane-split が失敗: \(split.err)")
        let parts = split.out.split(separator: "\n").reduce(into: [String: String]()) { dict, row in
            let kv = row.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { dict[kv[0]] = kv[1] }
        }
        let upper = try XCTUnwrap(parts["upper"], "上のペインの番号が無い: \(split.out)")
        let lower = try XCTUnwrap(parts["lower"], "下のペインの番号が無い: \(split.out)")
        // ホイールを受けて、ファイルに書く（マウスの報告を開いて、cat が生の入力を受ける）
        try paneRun(upper, "stty -icanon -echo; printf '\\033[?1000h\\033[?1006h'; cat > ~/kb-up.txt")
        // 下のペインは、PC の行数（stty size）を0.2秒ごとに ~/size-low.txt へ書く（600回で止まる。cat の前に背景で動かす。cat の後では打てない）
        try paneRun(lower, "stty -icanon -echo; printf '\\033[?1000h\\033[?1006h'; (i=0; while [ $i -lt 600 ]; do stty size </dev/tty > ~/size-low.tmp && mv ~/size-low.tmp ~/size-low.txt; sleep 0.2; i=$((i+1)); done) & cat > ~/kb-low.txt")
        XCTAssertTrue(waitUntil(within: 20) { self.pcText("A", "kb-low.txt") != nil && self.pcText("A", "kb-up.txt") != nil },
                      "下と上のペインで cat が始まらない")
    }

    /// はじく（離した時に速さが残る。止めてから離す操作では、余韻が出ない）
    private func flickLowerPane(_ app: XCUIApplication) {
        let start = element(app, "screen.terminal").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        start.press(forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -200)), withVelocity: XCUIGestureVelocity(3000), thenHoldForDuration: 0)
    }

    /// (f) はじいて閉じ、そのまま続けてはじいて読み進める: 読んでいる途中で、PC の行数が、キーボードを出す前に戻る（指が止まるのを待たない）。ホイールは、広がった後も下のペインだけに届く
    func testFlickingOnFillsTheKeyboardAreaWhileStillScrolling() throws {
        let app = try startRegistered()
        try startSplitCounters()
        let before = try XCTUnwrap(waitLowRows { _ in true }, "PC の下のペインの行数が読めない")
        let input = element(app, "screen.input")
        input.tap()
        input.typeText("keep")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "キーボードが出ない")
        let shown = try XCTUnwrap(waitLowRows { $0 < before }, "キーボードが出た後も、PC の下のペインの行数が減らない")
        photo("kb-f-0-before-flick")

        var trace: [String] = []
        var grownAt: Int?
        var wheelsWhenGrown = 0
        let began = Date()
        for n in 1...8 {
            flickLowerPane(app)
            let rows = lowRows() ?? 0
            trace.append(String(format: "%d回目 %.1f秒 %d行", n, Date().timeIntervalSince(began), rows))
            if n <= 3 { photo("kb-f-\(n)-flicking") }
            if rows == before, grownAt == nil {
                grownAt = n
                wheelsWhenGrown = wheelCount("kb-low.txt")
            }
        }
        print("KBFLICK before=\(before) shown=\(shown) " + trace.joined(separator: " / "))
        XCTAssertLessThanOrEqual(grownAt ?? 99, 3, "はじき続けている間、画面がキーボードの分だけ空いたまま: \(trace)")
        photo("kb-f-9-after")
        XCTAssertTrue(waitUntil(within: 20) { self.wheelCount("kb-low.txt") > wheelsWhenGrown }, "広がった後のホイールが、下のペインに届かない")
        XCTAssertEqual(wheelCount("kb-up.txt"), 0, "上のペインに、下をなぞった分のホイールが入った")
    }

    /// (e) 上下に分けたペイン: キーボードが出ている時に、下のペインをなぞると、ホイールは下のペインだけに届く。閉じて大きさが変わった後の、2回目のなぞりも同じ
    func testSplitPaneWheelGoesToTheLowerPaneOnly() throws {
        let app = try startRegistered()
        try startSplitCounters()

        // キーボードを出す前の、PC の下のペインの行数
        let rowsBeforeKeyboard = try XCTUnwrap(waitLowRows { _ in true }, "PC の下のペインの行数が読めない")
        let input = element(app, "screen.input")
        input.tap()
        input.typeText("keep")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "キーボードが出ない")
        let terminal = element(app, "screen.terminal")
        let shownHeight = terminal.frame.height
        // キーボードが出て、端末が縮んだ後の行数（縮んだ値が PC に届くまで待ってから読む。決まった時間では待たない）
        let rowsShown = try XCTUnwrap(waitLowRows { $0 < rowsBeforeKeyboard }, "キーボードが出た後も、PC の下のペインの行数が減らない")
        photo("kb-e-0-before-drag")

        // 1回目: 1回だけなぞって離す。その後は何もせず、PC の下のペインの行数が増えるのを待つ（離した後の大きさの送りが、操作を重ねずに届くこと）
        dragLowerPane(app, fromY: 0.8, distance: 200)
        XCTAssertTrue(waitUntil(within: 20) { self.wheelCount("kb-low.txt") > 0 }, "下のペインに、ホイールが届かない")
        XCTAssertEqual(wheelCount("kb-up.txt"), 0, "上のペインに、下をなぞった分のホイールが入った")
        XCTAssertTrue(waitGone(app.keyboards.firstMatch, timeout: 10), "なぞっても、キーボードが閉じない")
        XCTAssertTrue(waitUntil(within: 15) { terminal.frame.height > shownHeight }, "閉じた後も、端末が広がらない")
        let rowsGrown = try XCTUnwrap(waitLowRows { $0 > rowsShown }, "閉じて広がった後も、PC の下のペインの行数が増えない（大きさが届いていない）")
        photo("kb-e-1-after-first-drag")

        // 2回目: キーボードを出し直し（行数が縮むまで待つ）、2回続けてなぞる。途中で PC の並びが変わっても、ホイールは下のペインだけに届き、行数が増える
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "2回目のキーボードが出ない")
        let rowsShownAgain = try XCTUnwrap(waitLowRows { $0 < rowsGrown }, "2回目のキーボードの後も、PC の下のペインの行数が縮まない")
        let lowBeforeSecond = wheelCount("kb-low.txt")
        dragLowerPane(app, fromY: 0.8, distance: 200)
        dragLowerPane(app, fromY: 0.8, distance: 200)
        XCTAssertTrue(waitUntil(within: 20) { self.wheelCount("kb-low.txt") > lowBeforeSecond }, "2回続けたなぞりが、下のペインに届かない")
        XCTAssertEqual(wheelCount("kb-up.txt"), 0, "2回続けたなぞりが、上のペインに入った")
        XCTAssertTrue(waitUntil(within: 20) { (self.lowRows() ?? 0) > rowsShownAgain }, "2回続けたなぞりの後、PC の下のペインの行数が増えない")
        photo("kb-e-2-after-second-drag")
    }
}
